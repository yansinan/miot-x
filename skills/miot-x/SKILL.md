---
name: miot-x
description: "小米米家智能家居控制 — 通过本地 miot-x HTTP MCP server（http://127.0.0.1:8300/mcp/）控制灯、空调、窗帘、扫地机、电视、传感器、场景等。当用户提到控制家里设备、查看设备状态、执行智能场景，或用 Siri/Apple Home 控制米家设备时触发。同一进程提供 Web UI + MCP + HomeKit 桥接。安装/部署相关问题（如 uv venv、docker compose、容器化）走 `helix-dev-deploy`。"
---

# miot-x — 小米米家智能家居控制

通过本地 `miot-x` HTTP MCP server 控制小米米家设备。server 长驻后台，token 自动刷新，连接复用，无需每次重连。

**触发场景**：开/关灯、调亮度色温、调空调温度、开关窗帘、控制扫地机、执行场景、查看设备状态、米家设备接入 Apple 家庭 App。

**不要触发**：纯 Home Assistant / Matter / Zigbee 协调器话题（不属于本项目）；纯小爱音箱对话（用小米官方客户端）。

## 服务拓扑

miot-x 是**单进程**统一服务（`python -m miot_x serve`），同时提供：

| 接入 | 地址 | 用途 |
|------|------|------|
| **HTTP MCP** | `http://127.0.0.1:8300/mcp/` | **Hermes / Claude Code 主用**，streamable-http |
| **Web UI** | `http://127.0.0.1:8300/` | 浏览器管理：登录、设备列表、配对 |
| **HomeKit Bridge** | mDNS 端口 `51828` | iPhone 家庭 App 配对（PIN `123-45-678`） |
| **小智 WebSocket** | 由 `MCP_ENDPOINT` 环境变量决定 | 小智平台远程控制（断线指数退避重连，最大 10 分钟） |

一体化启动：
```bash
python -m miot_x serve --xiaozhi --homekit --http-port 8300 --http-host 0.0.0.0
```

> ⚠️ 项目根目录的 `mcp_pipe.py` 已**废弃**，功能已合并进 `--xiaozhi` 参数。

**容器内启动 HomeKit**（2026-06-28 实测可行）：用 default bridge + nginxNet + `ports: 51828:51828` 即可。详见 `references/docker-build-pitfalls.md`「容器内 HomeKit 跑通配方」章节。**不要用 `network_mode: host`**（那会丢 nginxNet）。

## MCP 工具（HTTP server 提供）

| 工具 | 关键参数 | 用途 |
|------|----------|------|
| `list_devices` | `room`, `refresh` | 设备列表（已按所选家庭过滤） |
| `get_device` | `device_name` | 设备详情 + SPEC 定义（siid/piid/aiid） |
| `device_on` | `device_name` | 通用开关（IR 设备自动改用 action） |
| `device_off` | `device_name` | 同上 |
| `device_toggle` | `device_name` | 先读后写；IR 设备直接发开机 |
| `get_prop` | `device_name`, `siid`, `piid` | 读属性 |
| `set_prop` | `device_name`, `siid`, `piid`, `value` | 写属性 |
| `device_action` | `device_name`, `siid`, `aiid`, `in_list` | 执行动作 |
| `list_scenes` | `refresh` | 场景列表 |
| `execute_scene` | `scene_name` | 执行场景（模糊匹配） |
| `get_service_status` | — | 连接状态、已加载设备数 |

**所有 `device_name` / `scene_name` 参数支持模糊匹配**（大小写不敏感，先 name 后 model）。

## 控制流程

### 简单开关

```
用户: 把客厅灯打开
→ device_on(device_name="客厅灯")

用户: 关掉卧室空调
→ device_off(device_name="卧室空调")
```

### 属性调节（亮度 / 色温 / 温度）

需要先查 SPEC 找到 siid/piid：

```
用户: 卧室灯亮度调到 50%
→ get_device(device_name="卧室灯")            # 查 SPEC
→ set_prop(device_name="卧室灯", siid=2, piid=2, value=50)
```

### 场景

```
用户: 执行睡眠模式
→ execute_scene(scene_name="睡眠")
```

### 批量控制

先 `list_devices()` 筛选，再逐个调用；**多设备操作前必须先列出来让用户确认**。

## MIoT SPEC 概念

小米 IoT 用三层 ID 描述设备能力：

- **Service (siid)**：功能模块。`siid=2` 通常是设备主功能
- **Property (piid)**：属性。`piid=1` 通常是主开关（bool）
- **Action (aiid)**：动作，如"开始清扫"、"回充"

常见映射（不确定先 `get_device` 查 SPEC）：

| 操作 | siid | piid | 备注 |
|------|------|------|------|
| 通用开关 | 2 | 1 | bool |
| 灯亮度 | 2 | 2 | 0-100 |
| 灯色温 | 2 | 3 或 4 | 因厂商而异 |
| 空调目标温度 | 2 | 4 | 通常 16-30 |
| 窗帘位置 | 2 | 2 | 0-100 |

**特例**：模型以 `miir.` 开头的设备是**红外虚拟设备**（如 `miir.tv`），不能用 `set_prop` 开关，必须用 `device_action(siid=2, aiid=5)` 开机 / `aiid=6` 关机。`device_on/off/toggle` 已自动处理，但属性读写仍然走标准 siid/piid。

## 设备 ↔ HomeKit 映射（关键约束）

miot-x 把米家设备自动映射成 HomeKit 配件，AID 按 `order_time` 排序**稳定分配**（重启不重排）。详见 `src/miot_x/homekit/mappers.py`。

| 米家 model 前缀 | HomeKit 服务 | 备注 |
|----------------|-------------|------|
| `yeelink` / `philips` / `xiaomi.light` / `shhf.light` / `pmfbj.light` | Lightbulb | 亮度 + 色温 |
| `lumi.switch` / `ptx.switch` / `lumi.plug` | Switch | |
| `lumi.ctrl` | Switch | **多通道**：每个通道独立配件（按 mihome sub_devices 命名） |
| `chuangmi.plug` / `cuco.plug` / `zimi.plug` | Outlet | |
| `dmaker.fan` / `zhimi.fan` | Fan | On/Off + Speed |
| `zhimi.airpurifier` / `dmaker.airpurifier` | AirPurifier | |
| `lumi.acpartner` | HeaterCooler | On/Off + 目标温度 + 模式 |
| `lumi.curtain` / `dmaker.curtain` | WindowCovering | Position |
| `xiaomi.sensor_ht` / `lumi.sensor_ht` / `miaomiaoce.sensor_ht` | TemperatureSensor + HumiditySensor | **只读，30s 轮询** |
| `lumi.sensor_motion` / `xiaomi.sensor_motion` | MotionSensor | 只读，30s 轮询 |
| `lumi.sensor_magnet` / `xiaomi.sensor_magnet` | ContactSensor | 只读，30s 轮询 |
| `lumi.lock` / `aqara.lock` / `loock.lock` | LockMechanism | |
| `rockrobo.vacuum` | Switch | Start/Stop |
| `xiaomi.wifispeaker` | Switch | HomeKit 无 Speaker 服务，改用开关 |
| `madv.cateye` | ContactSensor | StatelessProgrammableSwitch 初始化 bug |
| **`miir.tv`** | **Television** | **必须独立发布**（Apple 要求 non-bridged），独立 PIN `876-54-321`，独立端口（bridge port +1 起） |

**改 HomeKit 映射** = 编辑 `src/miot_x/homekit/mappers.py` 的 `_MODEL_MAP` 字典。注意：

- `_MODEL_MAP` 查找是**最长前缀匹配** — 更具体的规则自动优先
- 加新设备类型：在表里新增 `DeviceMapping(...)`，`service_name` 必须是 HAP-python loader 支持的标准服务名
- 多通道用 `channels=[(display_name, siid, piid), ...]`，每通道成为独立配件
- 调试映射问题：临时加 `_LOGGER.debug("跳过未映射设备: %s (%s)", dev.name, dev.model)`（已在 `bridge.py:161`）

## 项目结构（src/miot_x/）

```
lib/
  config.py      # 缓存目录 ~/.miot-x/、家庭 ID 持久化、SUDO_USER 处理
  auth.py        # OAuth2: gen_oauth_url / exchange_code / save / load / clear
  proxy.py       # MiotProxy: init/deinit、token 自动刷新、设备/场景控制、共享单例
mcp/
  server.py      # FastMCP 工具注册 + HTTP/stdio 启动
  xiaozhi.py     # 小智 WebSocket 桥接（指数退避重连）
homekit/
  bridge.py      # MiotHomeKitBridge: 生命周期、AID 稳定分配、配对状态
  mappers.py     # 设备类型 → DeviceMapping 配置
  accessory.py   # MiotAccessory: 单个设备的 HAP 包装
web/
  app.py         # Starlette 统一应用工厂（lifespan 启动 HomeKit + 小智 + OAuth :443 回调）
  routes/        # REST API: auth / homes / devices / scenes
  static/        # SPA 前端 (index.html + app.js + style.css)
cli/
  commands.py    # `python -m miot_x <subcommand>` CLI（每次 init/deinit，无长连接）
__main__.py      # 入口：参数解析 → serve/login/test/homes/CLI
```

## 持久化状态（`~/.miot-x/` / `$MIOT_CACHE_DIR/`）

| 文件 | 内容 | 受 `MIOT_CACHE_DIR` 控制？ |
|------|------|--------------------------|
| `auth.json` | access_token + refresh_token + expires_ts + home_ids | ✅ |
| `uuid.txt` | OAuth device uuid（保证 device_id 一致，跨登录不变） | ✅ |
| `homekit.state` | HAP 配对状态（paired_clients、keys） | ✅ **(2026-06-27 改 — 走 `homekit/bridge.py:_default_persist_path()`)** |
| `homekit_tv_<did>.state` | 独立 TV 配件配对状态 | ❌ **仍硬编码父目录**（`homekit/bridge.py:_add_standalone_tv()` 写到 `Path(persist_path).parent`，不读 `MIOT_CACHE_DIR`）|
| `devices.json` / `scenes.json` | miot_kit SDK 内部缓存 | ✅ |

**HomeKit 自包含现状（2026-06-27 实测）**：

- 改 `bridge.py:_PERSIST_PATH = _default_persist_path()`，优先 `os.getenv("MIOT_CACHE_DIR")`，fallback 到 `~/.miot-x/homekit.state`
- 实测：`MIOT_CACHE_DIR=<项目>/.miot-cache .venv/bin/python -m miot_x serve --homekit ...` → `homekit.state` 正确写到项目内，**无 home 外溢**，29 个配件正常加载（dr 的米家生态）
- 唯一例外：`miir.tv` 独立 TV 配件配对状态仍写到 `~/.miot-x/`，因为 `_add_standalone_tv()` 走 `Path(persist_path).parent` 而不是 `MIOT_CACHE_DIR`
- **普通家庭（无 `miir.tv`）可放心启用 `--homekit`**，100% 锁项目内

> `sudo` 运行时 `config.py:_get_default_cache_dir()` 自动用 `SUDO_USER` 的 home 目录，避免写到 `/root/.miot-x`。最近 commit `fb6beb5` 修复了这点。

## 仓库与远端

- `origin` = `yansinan/miot-x`（fork，有写权限，往这里推）；`upstream` = `pkgplus/miot-x`（上游，yansinan 无写权限，直接推会 403）。
- 上游有新提交时：`git fetch origin && git rebase origin/main` → `uv lock` 重生成锁文件（`uv.lock` 已提交且 Dockerfile 要 COPY 它；上游改依赖后旧锁会让 `uv lock --check` 失败）→ `git add uv.lock && git commit --amend --no-edit` → `git push`。
- `Dockerfile` 现为多架构通用版（amd64/arm64/armv7），不要为某块板子单独改；板子上直接同步仓库构建即可。

## 安装与自包含部署（用户硬约束：不要外溢）

**用户原则**：把 miot-x 装到项目目录内、状态也锁在项目目录内是硬要求。**不要用 shell 旁路**（`unset` 环境变量、symlink、临时包装脚本）绕过 — 那是把问题藏起来，下次还会撞。需要外溢时**改 miot-x 源码**让它支持自定义路径。

完整 recipe（`uv venv` + `MIOT_CACHE_DIR` + docker compose 接入 nginxNet）见：

> 📄 `references/install-and-self-containment.md`
> 📄 `references/docker-build-pitfalls.md` — miot-x 专属容器配方（HomeKit 容器跑通、nginxNet compose、pyqrcode 依赖、验证命令）。**通用 Docker build 坑**（uv sync/venv/prefix、setcap+非 root exit 126、`.dist-info`、镜像大小）统一在 `helix-dev-deploy` / `references/docker-build-pitfalls.md`
> 📄 `references/arm-portability.md` — ARM 板可行性：aarch64 全部有轮子可直接 rebuild；armv7 缺 cffi/pillow/psutil/pyyaml 轮子需源码编译且**摄像头不可用**（`libs/linux/` 只有 x86_64 和 arm64 的 `.so`）；原版 Pi Zero 是 armv6 跑不了；BPI-M2-Zero 实测跑通（6 处 Dockerfile 适配，无摄像头）。**SDK v2 起摄像头库缺失会升级为致命错误（整个 MIoT 连接失败、device_count=0），需在 `src/miot/client.py` 用 try/except 降级（写法见该文件）**；compose 已把 `./src/miot`/`./src/miot_x` bind mount 到 site-packages，代码更新只需 `git pull && docker compose restart`，只有依赖变化（uv.lock）才重建镜像。

## 关键约束速览**（详细避坑走 `helix-dev-deploy` skill）：

1. **`MIOT_CACHE_DIR` 覆盖 4/5 文件** — `auth.json` / `uuid.txt` / `homekit.state` / `devices.json` 都受控；**唯一例外**是 `miir.tv` 独立 TV 配件状态（`bridge.py:_add_standalone_tv()` 写 `Path(persist_path).parent`，不读 env）。普通家庭可放心开 `--homekit`。
2. **OAuth :443 降级** — 普通用户绑不了特权端口，自动降级到手动粘贴模式（不影响功能）。容器里 `setcap` 对非 root 进程无效（exit 126），要 :443 只能 root 跑；token 永久有效时直接跳过。
3. **systemd 模板里 `User=pi5` / `WorkingDirectory=/home/pi5/src/miot-skill` 是写死的** — 部署前必改。
4. **Docker 容器内 `setcap` + 非 root exec 不会生效**（exit 126 "Operation not permitted"）— non-root 进程拿不到 file capability。**但非 root 可以 bind >1024 端口**（:8300 不需要 cap）。OAuth :443 回调 token 已永久有效时，**不需要 setcap**。如果非要 :443，要么 `USER root`，要么 `CMD` 用 `setpriv --bounding-set +net_bind_service -- python ...`。**Alpine BusyBox 的 setpriv 不能用**（不支持 `--reuid`/`--bounding-set`）。详见 `helix-dev-deploy` / `references/docker-build-pitfalls.md` 坑 7-10。
5. **uv `VIRTUAL_ENV` 污染陷阱**：helix shell 里 `VIRTUAL_ENV` 常指向 hermes venv，**裸 `uv pip install`（不给 `--python`）会装进 hermes venv**。永远显式给目标：`uv pip install --python $PWD/.venv/bin/python ...`（`--python` 会完全忽略 `VIRTUAL_ENV`，实测）。`uv sync`/`uv run` 在项目内只用项目 `.venv`，只警告不污染。完整行为表见 `helix-dev-deploy` §1；`uv sync` 不支持 `--prefix`、Alpine musl 镜像不能用 `uv venv`（路径硬编码 host glibc）— 见 `helix-dev-deploy` / `references/docker-build-pitfalls.md` 坑 1-2。

### ⚠️ HomeKit 配对必装：pyqrcode + base36（**应加到 pyproject.toml**）

iOS 26+ 强制要求 `X-HM://` QR 配对，手动输 PIN 路径被弱化。HAP-python 的 `SUPPORT_QR_CODE` 由 `pyqrcode + base36` 同时装好才为 True，否则**只显示 8 位 PIN + 不生成 QR**，iPhone 拿不到 X-HM:// 就直接拒绝配对（"配件不可连接"）。

**现状**：`pyproject.toml` 没列这俩包。手动装：
```bash
unset VIRTUAL_ENV && uv pip install --python $PWD/.venv/bin/python pyqrcode pypng base36
```

**应当改**：`pyproject.toml` 的 `dependencies` 加：
```toml
"pyqrcode>=1.2", "base36>=0.1", "pypng>=0.20220715"
```

**容器内必装**（dr 2026-06-28 反馈"没启动 HomeKit 也没映射 homeKit 端口"教训）：
1. 镜像构建时一次性装好（alpine `apk add` 在 helix 卡死风险）
2. `docker-compose.yml` 必须 `ports: ["8300:8300", "51828:51828"]` + `MIOT_ARGS="... --homekit"`
3. 改完 `ports` 必须 `compose down && compose up -d`（仅 `up` 报"address already in use"）

**快速验证**（启动后日志）：
```bash
~/workspace/miot-x/.venv/bin/python -c "from pyhap import SUPPORT_QR_CODE; print(SUPPORT_QR_CODE)"
# 必须 True
grep "X-HM://" /tmp/miot-homekit.log
# 期望：扫码 URI: X-HM://<8字符>
```

完整诊断 + 配对失败排查见 `references/homekit-pairing-troubleshooting.md`。

## 常见运维

### HomeKit 配对疑难（iPhone "配件不可连接"）

服务端日志无任何 pair-setup 请求、端口在监听、avahi 看到 bridge —— 问题在 iPhone 侧。iOS 18 早期 bug、已有米家 Home 配置冲突、容器 mDNS 跨网段失败，每个根因都有具体修法：

> 📄 `references/homekit-pairing-troubleshooting.md`

### 检查服务状态

```bash
curl -s http://127.0.0.1:8300/api/status | jq
curl -s http://127.0.0.1:8300/api/homekit/status | jq
```

### 重新登录 / 切换家庭

```bash
python -m miot_x login   # 扫码登录
python -m miot_x homes   # 切换家庭（多选或全部）
python -m miot_x test    # 测试连接
```

> Web UI 模式下 OAuth 回调走本地 `:443` HTTPS（自签证书），浏览器会自动捕获。如 :443 被占则降级到手动粘贴模式。

### systemd 自启

项目根目录的 `miot-x.service` 是模板（`User=pi5`、`WorkingDirectory=/home/pi5/src/miot-skill`）。部署到新机器时**先改 `User` 和 `WorkingDirectory`** 再 `sudo cp` 到 `/etc/systemd/system/`。

### 端口冲突

- HTTP MCP 默认 `8300`，可通过 `--http-port` 改
- HomeKit 固定 `51828`（改需要同步改 iPhone 配对记录）
- 独立 TV 配件端口 = `51828 + N`（每个 TV 一个）

## 添加新 MCP 工具

1. 编辑 `src/miot_x/mcp/server.py`，加 `@mcp.tool() async def <name>(...)` 函数
2. 重启服务即可
3. 同步在 `skills/miot-x/SKILL.md` 工具表里登记（如果本 skill 在项目仓库里也复制了一份）

## 添加新 CLI 子命令

1. `src/miot_x/cli/commands.py` 加 `async def cmd_<name>(args)` + `parser` 里注册
2. `src/miot_x/__main__.py:CLI_COMMANDS` 集合里加上名字（否则路由不到 cli 分支）

## 内置 miot_kit SDK（`src/miot/`）

来自 `XiaoMi/xiaomi-miloco` v0.1.15，本项目带一个 bugfix：`client.py:324` 把 `for did in self._device_buffer.keys():` 改成 `list(...)` 防止 `RuntimeError: dictionary changed size during iteration`。该 fix 已提交上游 PR #262。

不要把 `src/miot/` 当成可独立发布的包 —— 它故意没有 setup.py，仅作为 miot-x 的 bundled dependency。

## 交互原则

1. **模糊匹配有歧义时先确认** — "灯"匹配多个时先列候选
2. **简洁反馈** — "已打开客厅灯"，不暴露 siid/piid/did
3. **批量操作前确认** — 涉及多设备先展示列表
4. **错误透传** — 工具返回 `error` 字段时，用自然语言告知并给替代方案
5. **连接失败诊断** — 先 `get_service_status()`，未连接时提示用户跑 `python -m miot_x login`
6. **中文回复**，简洁直接

## 验收要点

修改 miot-x 代码后必须自测：

1. `python -m miot_x test` 应输出 `✅ 连接成功: N 设备, M 场景`
2. 修改 MCP 工具后，curl `/mcp/` 流式调用一次确认 JSON-RPC 正常
3. 修改 HomeKit 映射后，删除 `<项目>/.miot-cache/homekit.state` 重启服务，重新配对验证新增配件出现（注意：不是 `~/.miot-x/`，已走 `MIOT_CACHE_DIR`）
4. 修改 CLI 命令后，跑 `python -m miot_x <cmd>` 看 JSON 输出格式正常