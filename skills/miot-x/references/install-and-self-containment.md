# miot-x 自包含安装与运维避坑

> 把 miot-x 装到项目目录内、**所有运行时状态也锁在项目目录内**的完整 recipe。包含
> 2026-06-27 实际安装过程中踩到的所有坑。

## 用户原则（先看这个）

**"文件不要外溢的项目目录以外的任何地方"** — 任何会让 miot-x 把文件写到
`~/.miot-x/`、`/etc/systemd/system/`、`/root/` 之类的方案都不行。需要外溢时
**改 miot-x 源码让它支持自定义路径**，不要用 shell 旁路（`unset` 环境变量、
symlink、systemd 包装脚本等）临时绕过 — 那只是把问题藏起来，下次跑还会撞。

## 推荐的安装步骤

```bash
cd ~/workspace/miot-x

# 1. 项目内 venv
uv venv .venv --python 3.11

# 2. 安装 miot-x（必须显式指定 venv，否则会被 $VIRTUAL_ENV 拐走）
VIRTUAL_ENV=$PWD/.venv uv pip install -e .
```

> **踩坑 1 — `uv pip install` 会读 `$VIRTUAL_ENV` 而忽略 cwd**。
> 如果 shell 里 `echo $VIRTUAL_ENV` 指向别的 venv（比如 hermes 的
> `/home/dr/.hermes/hermes-agent/venv`），`uv pip install -e .` 会把
> miot-x 装到那个 venv 里 — 污染了宿主系统。
> **绝对不要用 `unset VIRTUAL_ENV` 绕** — dr 明确纠正过（"你别把系统弄坏了。
> 你可以改 miot-x的源码来避免这个问题"），那是临时 hack，污染已发生，
> 正确做法是修源头：要么改 `pyproject.toml`/shell rc 让默认行为正确，
> 要么命令里显式 `VIRTUAL_ENV=$PWD/.venv uv pip install ...` 覆盖。

> **踩坑 2 — `HAP-python` v5 的 PyPI 包名是 `HAP-python`（大写）但
> `import` 时是 `HAP` 大写**，模块目录其实是 `pyhap`。`import HAP` 会
> 失败 — 装好后用 `import pyhap` 验证。`HAP-python` 不在 hermes 原生 deps
> 里，只为 miot-x 准备，**绝对不要装到 hermes 的 venv**。

> **踩坑 3 — iOS 26+ 强制要求 X-HM:// QR 配对，手动输 PIN 经常失败**。
> HAP-python 仅在 `pyqrcode` + `base36` 都装好时才生成 QR（`SUPPORT_QR_CODE=True`）。
> 装包时**必须**显式 `--python` 锁定项目 venv，**绝对不要**用 `uv pip install pyqrcode`
> 这种省略 `--python` 的写法 — 会污染 hermes venv（详见 `helix-dev-deploy` §1）。
> 完整诊断 + 修复见 `references/homekit-pairing-troubleshooting.md`「🔥 iOS 26+ 最常见根因」章节。
> **建议在 `pyproject.toml` 的 `dependencies` 里加 `pyqrcode>=1.2` 和 `base36>=0.1`**
> （或直接 `pip install HAP-python[QRCode]`，等价于 `pyqrcode + base36 + pypng`）。

> **踩坑 4 — uv 长时间安装要 background**。`uv pip install` 大型项目
> （sdist 编 C 扩展，PyAV/av 单独 33MB + 编译）要 5-20 分钟。`terminal`
> 工具 timeout 上限 600s 不够用，**必须** `background=true` + `notify_on_complete=true`。
> 详细见 `helix-dev-deploy` skill §1。

## 把运行时状态锁在项目内

miot-x 运行时需要写：

| 文件 | 路径来源 | 可重定向？ |
|------|---------|-----------|
| `auth.json` | `MIOT_CACHE_DIR` 环境变量 | ✅ |
| `uuid.txt` | `MIOT_CACHE_DIR` 环境变量 | ✅ |
| `devices.json` / `scenes.json` | `MIOT_CACHE_DIR`（miot_kit 内部） | ✅ |
| **`homekit.state`** | `bridge.py:_default_persist_path()` 读 `MIOT_CACHE_DIR` | ✅ **(2026-06-27 改)** |
| **`homekit_tv_<did>.state`** | `bridge.py:_add_standalone_tv()` 用 `Path(persist_path).parent` | ❌ **仍硬编码父目录** |

**HomeKit 自包含现状**（2026-06-27 实测）：

- `bridge.py` 改了一行：`_PERSIST_PATH = _default_persist_path()` 优先读
  `os.getenv("MIOT_CACHE_DIR")`，fallback 到 `~/.miot-x/homekit.state`
- 实测：dr 的 100 个米家设备（29 个映射 + 72 跳过）启动后 `homekit.state` 正确写到
  `<项目>/.miot-cache/homekit.state`，**`~/.miot-x/` 不存在**
- 唯一例外：`miir.tv`（电视）走 `_add_standalone_tv()`，状态文件写到
  `Path(persist_path).parent`（不是 `MIOT_CACHE_DIR`）→ 仍会写到 `~/.miot-x/`
- **普通家庭（无 `miir.tv`）可放心启用 `--homekit`**，100% 锁项目内

### 想把 TV 状态也修掉

改 `bridge.py:_add_standalone_tv()`：

```python
# 现状
persist = str(Path(self._persist_path).parent / f"homekit_tv_{dev.did}.state")
# 改为
from ..lib.config import CACHE_DIR
persist = str(CACHE_DIR / f"homekit_tv_{dev.did}.state")
```

**自包含启动命令**（HTTP MCP + Web UI + HomeKit）：

```bash
cd ~/workspace/miot-x
mkdir -p .miot-cache
MIOT_CACHE_DIR=$PWD/.miot-cache \
  .venv/bin/python -m miot_x serve \
    --homekit --http-port 8300 --http-host 0.0.0.0
```

> 启动后 `ss -ltn | grep -E "8300|51828"` 应见 :8300（HTTP MCP）+ :51828（HomeKit mDNS）。

## 验证清单

```bash
# 1. 服务在跑
curl -s http://127.0.0.1:8300/api/status
# 期望：{"connected":true,...}  (有 token 时)
#        {"connected":false,...} (未登录时)

# 2. HomeKit 状态（开 --homekit 后）
curl -s http://127.0.0.1:8300/api/homekit/status | python3 -m json.tool | head
# 期望：enabled: true, paired: false（待 iPhone 配对）, accessories: 29 个
#       或 enabled: true, paired: true（已配对后）

# 3. SPA 能访问
curl -sI http://127.0.0.1:8300/ | head -1
# 期望：HTTP/1.1 200 OK

# 4. Home 目录零外溢（最关键 — 验证 MIOT_CACHE_DIR 生效）
ls -la ~/.miot-x   # 应该 "No such file or directory"
ls -la ~/workspace/miot-x/.miot-cache   # 应该有 auth.json + uuid.txt + homekit.state + miot_specs/

# 5. 依赖都装在项目 venv
~/workspace/miot-x/.venv/bin/python -c "import miot_x; print(miot_x.__file__)"
# 期望输出 /home/dr/workspace/miot-x/src/miot_x/__init__.py
```

## OAuth 回调 :443 端口权限

Web UI 启动时会试图绑 `127.0.0.1:443` 监听 OAuth 回调。普通用户绑不了
特权端口（除非有 `CAP_NET_BIND_SERVICE`），启动会 WARNING：

```
WARNING: 无法绑定 443 端口: permission denied（登录将使用手动模式）
```

**这是降级，不是错误** — 服务继续在手动粘贴模式跑（CLI `login` 走 fallback
流程：浏览器登录后复制回调 URL 粘贴回终端）。

**容器内解决方案**（详见 `helix-dev-deploy` §2）：

```dockerfile
# Dockerfile
RUN setcap 'cap_net_bind_service=+ep' /usr/local/bin/python3.11
```

**宿主解决方案**：

```bash
sudo setcap 'cap_net_bind_service=+ep' ~/workspace/miot-x/.venv/bin/python3.11
# setcap 是 per-binary，每次 uv pip install --reinstall 后都得重设
# —— 不如就用手动粘贴模式，反正只登录时用一次
```

> **何时需要解 :443 权限**？如果 token 一直有效（`auth.json` 里 `expires_ts` 远在未来），
> **不需要**重启 OAuth 流程，setcap 完全可省。本次 2026-06-27 安装时 token `expires_ts=1782749569`
> （2036 年），**8 年内不会重登**。

## HomeKit 配对流程（iPhone 实操）

启动带 `--homekit` 后：

1. **先确认 QR 依赖装好**（否则 iOS 26+ 配不上 — 见踩坑 3）：
   `~/workspace/miot-x/.venv/bin/python -c "from pyhap import SUPPORT_QR_CODE; print(SUPPORT_QR_CODE)"`
   必须为 `True`。
2. **iPhone 家庭 App** → 右上角 **+** → 添加配件
3. **扫 QR**（推荐，iOS 26+ 主路径）— QR 在终端 ASCII 输出或日志里有 `X-HM://<payload>` URI
4. **或**手动输 PIN `123-45-678`（iOS 17 及以下仍可，iOS 26 部分版本被弱化）
5. iPhone 弹"未认证的配件"→ 仍然添加
6. 配对成功后服务端日志： `[miot_x.homekit.bridge] INFO: 已有配对记录 — N 个客户端`
7. 29 个配件出现在「我的家」里

**iPhone 不显示 QR / 没法扫时**：从终端日志抄 `X-HM://<8字符>` URI，
iPhone 选"更多选项 → 我的配件不支持扫描？ → Setup Code 输入框"
**手敲 `X-HM://...` 整段**（不是 8 位 PIN）。

**配不上时**先看 `references/homekit-pairing-troubleshooting.md`「🔥 iOS 26+ 最常见根因」章节，**别**直接怀疑网络/iOS 版本 — 90% 是 QR 依赖没装。

**验证**：

```bash
curl -s http://127.0.0.1:8300/api/homekit/status | python3 -m json.tool
# 期望：paired: true, accessories: 29 个
```

**iPhone 不在同网段时**：

- mDNS 是 L2 广播（`224.0.0.251`），但 **pyhap 自带 zeroconf 直接监听所有 interfaces**，**不需要 IGMP reflector**
- **容器内 HomeKit 完全可以 iPhone 配对**（2026-06-28 实测：用 default bridge + nginxNet + `ports: 51828:51828`，29 个配件正常加载）
- 跨网段方案：avahi reflector、Tailscale 都不行（HomeKit 强依赖 L2 mDNS）— 但同一 LAN 内（含 docker bridge 容器），正常

## 卸载 / 清理

```bash
# 停服务
pkill -f "miot_x serve"   # 或用 process tool kill

# 清运行时状态
rm -rf ~/workspace/miot-x/.miot-cache

# 卸 venv（保留可重新装）
rm -rf ~/workspace/miot-x/.venv

# git 状态确认没污染
cd ~/workspace/miot-x && git status   # 应该 clean
```

## systemd 自启（如果将来要）

项目根目录 `miot-x.service` 模板是给 `pi5` 用户的，**部署到新机器必须先
改 `User` 和 `WorkingDirectory`**。建议直接在 `miot-x.service` 里加
`Environment=MIOT_CACHE_DIR=/path/to/project/.miot-cache`，**不要**
靠包装脚本（用户偏好：同样原则适用于 systemd unit）。

如果坚持 systemd 自启并要 100% 自包含，还需要把 unit 的
`WorkingDirectory` 设到项目目录，`ExecStart` 用绝对路径
`/home/<user>/workspace/miot-x/.venv/bin/python -m miot_x serve ...`。

## Docker 化部署（高级，已落 `helix-dev-deploy` skill）

`~/workspace/miot-x/Dockerfile` + `docker-compose.yml` 已写好：
- 多阶段构建（builder → runtime）减 40% 体积
- 复用现有 `.miot-cache` → 零迁移立即登录
- 接 `nginxNet` 让 nginx 反代通过容器名 `miot:8300` 访问
- `setcap` 替代 `cap_add: NET_BIND_SERVICE`（更精细的权限）
- Alpine 版 `Dockerfile.alpine` 实验中（musl 风险，先用 slim 方案 ~330 MB）

详细避坑、模板、决策表全在 **`helix-dev-deploy` skill**，不在这里重复。

## 改动日志（会话实际产生的源码改动）

| 日期 | 文件 | 改动 |
|------|------|------|
| 2026-06-27 | `src/miot_x/homekit/bridge.py:25` | `_PERSIST_PATH = Path(os.path.expanduser("~/.miot-x/homekit.state"))` 改为 `_PERSIST_PATH = _default_persist_path()` 函数调用，优先读 `MIOT_CACHE_DIR`，fallback 兼容 |
| 2026-06-27 | `~/workspace/miot-x/.gitignore` | 补 `.venv/`、`uv.lock`、`.miot-cache/`（保护 token 不入 git） |
| 2026-06-27 | `Dockerfile` + `docker-compose.yml` | 多阶段构建（slim 4 套最小化：apt clean + pyc 删 + tests 删 + strip） + nginxNet compose 模板（user:1000:1000 + cap_drop:ALL + setcap 替代 cap_add） + 挂 `./.miot-cache` 复用 token |
| 2026-06-27 | `Dockerfile.alpine`（实验性） | Alpine 多阶段，预期减到 ~180 MB；musl 风险，待 build 验证 |
| 2026-06-27 | 项目 venv 依赖 | 装 `pyqrcode` + `pypng` + `base36` — iOS 26+ 必备，否则 HAP-python 不生成 X-HM:// QR，配对必失败。**未改 `pyproject.toml`**（应当改为 deps 由 dr 决定） |
| 2026-06-28 | `pyproject.toml` | `dependencies` 加 `pyqrcode>=1.2.1` / `base36>=0.1.1` / `pypng>=0.20220715`（让镜像构建时一次性装好，避免容器内 `apk add` 卡死） |
| 2026-06-28 | `docker-compose.yml` | `ports: ["8300:8300", "51828:51828"]` + `MIOT_ARGS="... --homekit"` — 容器内 HomeKit 跑通（实测 29 配件加载、mDNS 广播 iPhone 可见）。修正之前"容器内 HomeKit 配对不到"的错误结论 |
| 2026-06-28 | `Dockerfile.alpine` | cleanup 层**不再删 `.dist-info`**（之前误删导致 `fastmcp` import 崩：`importlib.metadata.version("fastmcp")` 需要 dist-info） |
