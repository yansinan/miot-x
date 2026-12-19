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

## 实测：BPI-M2-Zero（H2+ armv7 452MB，Armbian trixie）docker compose 跑通（2026-12-19）

板子 `bpi0` 192.168.1.77，经 x1tablet 跳板 `ssh root@192.168.1.77`（x1tablet 已配公钥）。

真跑成功的改动（都只改板子上的 Dockerfile，helix 仓库未动）：

1. `FROM python:3.11-slim` → `python:3.11-slim-bookworm`（`python:3.11-slim` 已切 Debian 13 trixie，`libssl3`/`libpng16-16` 改名 `*t64` 导致 apt 失败）
2. `COPY --from=ghcr.io/astral-sh/uv:0.11.16` → `RUN pip install --no-cache-dir uv==0.11.16`（ghcr uv 镜像只有 amd64/arm64，没有 armv7；PyPI 有 armv7 轮子）
3. `uv pip install` 前加 `UV_CONCURRENT_BUILDS=1`（452MB 板子防 OOM，有 2.2G swap）
4. 删 runtime 里多余的 apt 库：`libavformat60/libavcodec60/libavutil58/libswscale7/libswresample4/libxml2/libxslt1.1`（PyAV 轮子自带 `av.libs`；xml 库无 .so 链接）
5. **删掉 `setcap` 那行**（否则 runtime 以非 root + cap_drop ALL 启动直接 exec 126 Operation not permitted；token 永久有效无需 :443 回调）
6. **瘦身脚本里去掉 `-name "*.dist-info"`**（删了 fastmcp `importlib.metadata.version()` 启动即 `PackageNotFoundError`）

结果：`miot-x:local` 292MB，容器 healthy；`/api/status` 返回 `connected:true, device_count:99`；复制 helix 的 `.miot-cache`（auth.json/homekit.state）后**无需重新扫码**；HomeKit 桥 29 配件起来（电视独立配件未测）；内存 61MiB、启动约 1 分钟、CPU 13%；摄像头按预期报 `library not found .../libs/linux/arm/libmiot_camera_lite.so` 但不致命（non-fatal warning）。

Alpine 版在 armv7 **不可行**：`cryptography`、`rpds-py`、`watchfiles` 无 musl armv7 轮子需 Rust 编译，而 Alpine armv7 仓库里没有 rust 包。
