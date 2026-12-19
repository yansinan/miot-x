# miot-x 在 ARM 板上的运行可行性

通用判定方法（轮子矩阵 + 原生库 + 板子架构）见 `helix-dev-deploy` 的 `references/arm-portability.md`。以下是 miot-x 的实测结论。

## aarch64：可以直接跑

README 声明 ARM64 可用，与实测一致。101 个锁定依赖在 aarch64 上全部有 cp311 轮子（`av`、`pillow`、`psutil`、`cffi`、`pyyaml`、`pydantic-core` 都是），只有 `pyqrcode` 是纯 python sdist（无影响）。镜像本身是 amd64 本地构建的，需要在目标板上 `docker compose up -d --build` 重新构建。

## armv7（BPI Zero H2+ / Pi Zero 2 W 32-bit）：能跑，无摄像头

- 缺 cp311 armv7 轮子、需要源码编译的包：`cffi`、`pillow`、`psutil`、`pyyaml`。`av` 有 `manylinux_2_31_armv7l` 轮子（Debian 12 glibc 2.36 满足）。
- Dockerfile 的 builder 已经装了 `build-essential`、libjpeg/libpng/zlib/libffi 头文件 → 大部分能编过去；无 libyaml-dev 时 PyYAML 自动退化纯 python。512MB 板上编译 Pillow 要留意内存，会很慢。
- **摄像头硬伤**：`src/miot/libs/linux/` 只有 `x86_64` 和 `arm64` 两个 `libmiot_camera_lite.so`。`src/miot/camera.py::_load_dynamic_lib()` 的 arm32 分支找的是 `libs/linux/arm/libmiot_camera_lite.so`，仓库里没有 → 抛 `FileNotFoundError`。
- 影响面有限：`MIoTCamera` 在 `src/miot/client.py` 的 `_camera_client` 处 lazy 创建，只在摄像头对象创建时才加载；设备控制、场景、HomeKit、MCP 均正常，只有摄像头/截图/推流不可用。

## armv6（Pi Zero / Zero WH 原版）：基本不行

BCM2835 ARM11，连 Debian armhf（要求 armv7）都跑不了，`python:3.11-slim` 镜像直接不可用。

## 资源预算

现役容器实测：92MiB RSS、8 PID、0.5% CPU。512MB 板子紧但够；推荐 arm64 板（BPI-M4 Zero H618 / Pi Zero 2 W 装 64-bit 系统）。

## 实测：BPI-M2-Zero（H2+ armv7 452MB，Armbian trixie）docker compose 跑通

板子 `bpi0.local` = 192.168.1.77（Banana Pi BPI-M2-Zero）。登录：helix → x1tablet 跳板 `ssh dr@x1tablet 'ssh root@192.168.1.77 ...'`（x1tablet 上已配 root 公钥；`fa` 用户密码登录不通）。

所需改动（**已合并进仓库 Dockerfile**，多架构通用，板子上不用再手改）：

1. `FROM python:3.11-slim` → `python:3.11-slim-bookworm`（`python:3.11-slim` 已切 Debian 13 trixie，`libssl3`/`libpng16-16` 改名 `*t64` 导致 apt 失败）
2. `COPY --from=ghcr.io/astral-sh/uv:0.11.16` → `RUN pip install --no-cache-dir uv==0.11.16`（ghcr uv 镜像只有 amd64/arm64，没有 armv7；PyPI 有 armv7 轮子）
3. `uv pip install` 前加 `UV_CONCURRENT_BUILDS=1`（452MB 板子防 OOM，有 2.2G swap）
4. 删 runtime 里多余的 apt 库：`libavformat60/libavcodec60/libavutil58/libswscale7/libswresample4/libxml2/libxslt1.1`（PyAV 轮子自带 `av.libs`；xml 库无 .so 链接）
5. **删掉 `setcap` 那行**（否则 runtime 以非 root + cap_drop ALL 启动直接 exec 126 Operation not permitted；token 永久有效无需 :443 回调）
6. **瘦身脚本里去掉 `-name "*.dist-info"`**（删了 fastmcp `importlib.metadata.version()` 启动即 `PackageNotFoundError`）

结果：`miot-x:local` 292MB，容器 healthy；`/api/status` 返回 `connected:true, device_count:99`；复制 helix 的 `.miot-cache`（auth.json/homekit.state）后**无需重新扫码**；HomeKit 桥 29 配件起来（电视独立配件未测）；内存 61MiB、启动约 1 分钟、CPU 13%；摄像头按预期报 `library not found .../libs/linux/arm/libmiot_camera_lite.so` 但不致命（non-fatal warning）。

## SDK v2（Miloco 2.0）在 armv7 上的摄像头回归 + 修复（2026-12-19）

- 上游 SDK v2 把摄像头客户端初始化放进 `MIoTClient._init_locked`，且不再吞异常：armv7 缺 `libs/linux/arm/libmiot_camera_lite.so` → `FileNotFoundError` 直接让整个 MIoT 连接失败（offline、device_count=0、HomeKit 跳过）。旧版只是 non-fatal warning。
- 修复（`src/miot/client.py`）：`MIoTCamera(...)` 与 `init_async()` 包 `try/except (FileNotFoundError, OSError)`，失败时 `self._camera_client = None` 并 warning；`update_access_token_async` 两处与 `get_cameras_async` 的 `camera_map` 访问加 `if self._camera_client` 保护。
- 新依赖 `paho-mqtt==2.2.0`（MIPS LAN 实时回调）。BPI0 网络极慢时可在宿主机下载纯 py wheel 做离线派生镜像：`FROM miot-x:local; USER root; COPY *.whl /tmp/; RUN pip install --no-index --no-deps /tmp/*.whl; USER miot`（注意基础镜像默认 USER miot，pip 会因 /data 不可写失败）。
- 新代码 LAN 探测调用系统 `ping`，slim 镜像无 `iputils-ping` → 日志刷 `[Errno 2] No such file or directory: 'ping'`（非致命）。完整修复：runtime 装 `iputils-ping` + `libcap2-bin`，构建期 `setcap -r /usr/bin/ping` 去掉 file cap（cap_drop ALL 下 exec 126），compose 加 `sysctls: net.ipv4.ping_group_range: "0 2147483647"` 放行非特权 ICMP（不用加 NET_RAW）。
- 国内网络构建：Dockerfile 支持 `--build-arg APT_MIRROR=mirrors.tuna.tsinghua.edu.cn PIP_INDEX_URL=https://pypi.tuna.tsinghua.edu.cn/simple UV_DEFAULT_INDEX=...`（deb.debian.org / pypi.org 在部分网络超时；清华源可达 ~3MB/s，完整重建约 10 分钟）。

## 代码更新方式：源码 bind mount（无需重建镜像）

`docker-compose.yml` 把 `./src/miot`、`./src/miot_x` 只读挂载到容器 site-packages 同名目录，镜像只提供依赖。
更新流程：`git pull && docker compose restart`。只有依赖（uv.lock）变化时才需要重建镜像。

Alpine 版在 armv7 不可行：`cryptography`、`rpds-py`、`watchfiles` 无 musl armv7 轮子需 Rust 编译，而 Alpine armv7 仓库里没有 rust 包。

后续注意：板上清过 docker build cache 后，升级新版代码要整轮重编（apt 下载 + 编译在 WiFi 下约 40 分钟）；`compose.yml` 里 `restart: on-failure` 不会在板子重启后自动拉起容器。
