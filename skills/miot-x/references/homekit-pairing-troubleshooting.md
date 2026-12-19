# HomeKit 配对失败排查（iPhone "配件不可连接"）

> 2026-06-27 实测：dr 反馈 iPhone 家庭 App 手动输入 PIN 后显示"配件不可连接，
> 无法添加配件"，但服务端日志无任何 pair-setup 请求到达。完整诊断流程见下。
>
> **2026-06-27 第二次更新：iOS 26 Simplified Pairing 根因**。
> dr 反馈 iOS 26 同样症状（已建新 Home、退 Tailscale、确认同网段），
> **真根因不是网络/版本/Home 冲突，而是 HAP-python 没生成 X-HM:// QR**。
> iOS 26 "Simplified Pairing" 强制要求扫 `X-HM://<payload>` 二维码，
> 手动输 PIN 路径在 iOS 26 上已被 Apple 弱化甚至移除。
> HAP-python 仅在 `pyqrcode` + `base36` 都装好时才生成 QR（`SUPPORT_QR_CODE=True`），
> 缺一个就退回只显示 8 位 PIN，iPhone 拿到 PIN 也不会发起 pair-setup TCP 请求。
> 修复见下文「🔥 iOS 26+ 最常见根因：HAP-python QR 依赖缺失」章节。
>
> **2026-06-28 第三次更新：容器里跑 HomeKit 实测可行**。
> dr 反馈"MIOT_ARGS 没启动 HomeKit 也没映射 homeKit 端口" — 真问题是
> compose 漏了 `--homekit` 和 ports `:51828`，**不是 docker 网络限制**。
> 之前的"容器内 HomeKit 永远配对不到"是基于猜测的错误结论，
> 实测用 `MIOT_ARGS=... --homekit` + `ports: ["51828:51828"]` + `networks: nginxNet`
> 完全可以 iPhone 配对（详见下方「容器内 HomeKit 跑通配方」章节）。

## 🔥 iOS 26+ 最常见根因：HAP-python QR 依赖缺失（先看这个！）

**症状**：iOS 26+ iPhone 手动输入 PIN 后显示"配件不可连接，无法添加配件"，
服务端日志**完全无任何 pair-setup 请求到达**（`tcpdump port 51828` 0 包），
mDNS 广播正常（`avahi-browse _hap._tcp` 可见），iPhone 解析 hostname 成功。

**真根因**（2026-06-27 实测）：iOS 26 "Simplified Pairing" 强制要求扫
`X-HM://<payload>` 二维码，**手动输 8 位 PIN 路径在 iOS 26 已被 Apple
弱化**（隐藏菜单还存在但常被 UI 引导到扫 QR）。HAP-python 仅在
`pyqrcode` + `base36` 都装好时生成 `X-HM://` URI + QR 码：

```python
# pyhap/__init__.py
SUPPORT_QR_CODE = False
try:
    import base36  # noqa
    import pyqrcode  # noqa
    SUPPORT_QR_CODE = True
except ImportError:
    pass
```

`pyproject.toml` 没列这俩包（dr 装的默认是 1.x 的 `qrcode`，不是 `pyqrcode`），
所以 `SUPPORT_QR_CODE=False`，启动日志永远有：

```
[miot_x.homekit.bridge] INFO: 配对码: 123-45-678（安装 pyqrcode 可显示二维码）
To use the QR Code feature, use 'pip install HAP-python[QRCode]'
```

**诊断 + 修复**（5 步）：

```bash
# 1. 确认 SUPPORT_QR_CODE 当前值（在项目 venv 跑）
~/workspace/miot-x/.venv/bin/python -c "
from pyhap import SUPPORT_QR_CODE
print('SUPPORT_QR_CODE:', SUPPORT_QR_CODE)"
# 期望 True（否则跳到第 2 步）

# 2. 装齐 QR 依赖（必须显式 --python 锁定项目 venv，避免污染 hermes）
cd ~/workspace/miot-x
unset VIRTUAL_ENV
uv pip install --python $PWD/.venv/bin/python pyqrcode pypng base36

# 3. 重启 miot-x，停掉旧进程再起
pkill -f "miot_x serve"   # 或用 process tool kill
MIOT_CACHE_DIR=$PWD/.miot-cache .venv/bin/python -m miot_x serve \
  --homekit --http-port 8300 --http-host 0.0.0.0 &

# 4. 确认日志现在输出 X-HM:// URI
grep "X-HM://" /tmp/miot-homekit.log
# 期望：扫码 URI: X-HM://0023OA632R6F5

# 5. 同时给 homekit/bridge.py:251 加一个硬编码兜底，
#    或者给 pyproject.toml 加 deps（推荐后者，省事）：
#    [project.dependencies]
#    + "pyqrcode>=1.2", "base36>=0.1"
```

**如果暂时不想改源码**（只想立即配对）：从日志抄 `X-HM://<8字符>` URI，
iPhone「家庭」App → + 添加配件 → 「更多选项」→ 选"我的配件不支持扫描？"
→ 看到 "Setup Code" 输入框时**手敲 `X-HM://` URI**（不是 8 位 PIN）。
iPhone 内部会按 URI 解析出 setup payload，配对仍可走通。

**uv pip install 污染 hermes venv 陷阱**：见 `helix-dev-deploy` §1。
错误示范 `uv pip install pyqrcode`（会装到 hermes venv 里污染），
正确 `unset VIRTUAL_ENV && uv pip install --python $PWD/.venv/bin/python pyqrcode ...`。

**容器内 iOS 26 配对 — 额外检查**：

- 容器镜像必须含 `pyqrcode + base36 + pypng`（`pyproject.toml` 依赖列表里加，不要在容器里 `apk add` — helix 上 alpine apk 仓库慢会卡）
- `docker-compose.yml` 必须 `ports: ["51828:51828"]` + `MIOT_ARGS=... --homekit`，缺一个 HomeKit 不跑
- 改完 `ports` 必须 `compose down && compose up -d`，不然新端口被旧容器占着

## 服务端先确认三件事

**1. HAP 端口真在监听且 IP 可达**：

```bash
ss -ltnpe | grep 51828
# 期望：LISTEN ... 192.168.x.x:51828 ... users:(("python",pid=...,fd=...))
# 关键：绑的是 LAN 物理 IP（如 192.168.1.102），不是 0.0.0.0

# 本机自测 TCP 通
curl -sv --connect-timeout 3 http://192.168.1.102:51828 2>&1 | head -5
# 期望：Connected to 192.168.1.102 (192.168.1.102) port 51828
# 注：HTTP 200/404 都行，证明 TCP 通
```

**2. mDNS 广播被 avahi 看到**：

```bash
sudo avahi-browse -rt _hap._tcp
# 期望：能看到 + wlp3s0 IPv4 miot-x Bridge ... _hap._tcp local
#       txt = [..., "md=miot-x Bridge", "sf=1", "ff=0", "pv=1.1", ...]
# 关键字段：
#   - md  = model 名称（iPhone 用这个显示配件名）
#   - sf  = 状态标志（0=未配对, 1=已配对）
#   - ff  = feature flags
#   - pv  = 协议版本（1.0/1.1）
#   - s#  = 状态码（0=未配对, 1=已配对）
```

**3. 服务端配对状态**：

```bash
curl -s http://127.0.0.1:8300/api/homekit/status | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(f'enabled={d[\"enabled\"]}  paired={d[\"paired\"]}  accessories={len(d[\"accessories\"])}')"
# 期望：enabled=True  paired=False  accessories=29（配对前）
#       enabled=True  paired=True   accessories=29（配对后）
```

如果以上三步都对（端口在、avahi 看到、API 状态正常），**问题大概率在 iPhone 侧**。

## iPhone 侧的"配件不可连接"分类诊断

iOS 18+ 对 HomeKit 非认证 bridge 的报错分几种，**对应的根因完全不同**：

| iPhone 显示 | 真实根因 | 验证方法 |
|------------|---------|---------|
| **"配件不可连接"** | iOS 26+ 没扫 X-HM:// QR（**最常见！先看上面**） / iPhone 不在同一 L2 mDNS 网段 / 已有其他 Home 配置冲突 / iOS 18 早期 bug | 见上方「🔥 iOS 26+ 最常见根因」章节 + 下方三步走 |
| "配件正在响应，但无法连接" | 服务端拒绝了 PIN（HAP-python 配对状态错乱） | 删 `MIOT_CACHE_DIR/homekit.state` 重启 |
| "配件未响应" | 网络层 TCP 不通（防火墙 / 路由 / 不同网段） | iPhone 上 Safari 试 `http://192.168.1.102:51828` |
| "未认证的配件" | 正常！HAP-python 非 Apple MFi 认证的预期警告 | 仍可强制添加 |
| 找不到配件（+ 按钮无响应） | mDNS query 没收到，**L2 multicast 跨网段** | 见 `helix-dev-deploy` §docker mDNS |

## "配件不可连接"三步走（最常见的真问题）

### 第一步：检查 iPhone 已有 Home 配置

iOS 会拒绝把非认证 bridge 加到已配对米家中枢的 Home：

- 「家庭」App → 右上角 `...` → 选"家庭设置"或"管理家庭成员"
- 看是否已绑定 **Mi Smart Home Hub-XXXX**（米家中枢）
- **解决方案**：新建一个空 Home（家庭设置 → 添加家庭 → 自定义名称），在这个新 Home 里配对 miot-x bridge

### 第二步：检查 iOS 版本

iOS 18.0/18.1 早期对非认证 HAP bridge 配对有 bug（Apple 自家 bug，影响所有非 Apple 原厂桥接）：

- 设置 → 通用 → 软件更新
- **建议 iOS 18.2+** 再试，18.0/18.1 升级到 18.2 通常直接解决
- 实在不能升 → 用另一台 iPhone/iPad（iOS 17.x）试配

### 第三步：清服务端配对状态重试

`MIOT_CACHE_DIR` 下的 `homekit.state` 损坏时 HAP-python 会接受 PIN 但无法完成加密握手：

```bash
# 1. 停服务
pkill -f "miot_x serve"

# 2. 清配对状态（不删 auth.json — 那是 token）
rm -f ~/workspace/miot-x/.miot-cache/homekit.state

# 3. 重启
cd ~/workspace/miot-x
MIOT_CACHE_DIR=$PWD/.miot-cache \
  .venv/bin/python -m miot_x serve --homekit --http-port 8300 --http-host 0.0.0.0

# 4. iPhone 端也要重启家庭 App + 滑掉后台再开
```

## 服务端看不到任何配对请求的根因

如果上面三步后 iPhone 仍显示"配件不可连接"，**且** 服务端日志完全
没有 pair-setup 请求（`grep -i "pair\|setup" /tmp/miot-homekit.log` 无输出），
那说明 iPhone 在 pair-setup 之前就被 Apple HomeKit framework 内部拒了，
根本没发起 HAP 请求。

**最常见的根因**（按概率）：

1. **iPhone 已有 Home 配置冲突**（第一步）
2. **iOS 18 早期版本 bug**（第二步）
3. **iPhone 和 HAP server 不在 L2 multicast 域**（即便 IP 路由通）：
   - mDNS 是 `224.0.0.251` multicast，路由器 IGMP snooping 默认不转发
   - iPhone 用 WiFi，HAP server 用有线，**路由器必须**配置 IGMP 转发 / mDNS reflector
   - 验证：`sudo tcpdump -i wlp3s0 -n 'port 5353'` 在 helix 端看 iPhone
     发出的 query 是否真到了 helix 所在的网段
4. **系统 avahi 抢答**：pyhap 自带 zeroconf + 系统 avahi 同时在跑，
   可能都响应 `_hap._tcp` → iPhone 收到冲突响应
   - 验证：`sudo avahi-browse -rt _hap._tcp | grep -A 5 "miot-x"`
     vs `sudo tcpdump -i any -n 'port 5353'` 看是否同时多个源响应
   - 临时修：停系统 avahi `sudo systemctl stop avahi-daemon` 再试

## HAP-python `setup_id` 不持久化（重启容器后 QR 失效）

**现象**：容器 `compose down + up` 后 iPhone 之前扫的 `X-HM://` URI 失效。

**根因**：HAP-python 的 `setup_id`（4 字符 base36）是 **in-memory state**，
**不**写进 `homekit.state`。每次 driver start 都重新生成。
`homekit.state` 只持久化 mac / config_version / paired_clients / keys。

**验证**：
```bash
# 容器里直接调 generate_setup_id — 返回的是新生成的，不是 bridge 实际在用的
sudo docker exec miot python -c "from pyhap.util import generate_setup_id; print(generate_setup_id())"
# 输出：XMT8  (不是当前 bridge 的 setup_id！)
```

**拿当前 bridge 真实 setup_id**：
- **推荐**：查启动日志
  ```bash
  sudo docker logs miot 2>&1 | grep -i "X-HM://"
  # 期望：扫码 URI: X-HM://0023OA632R6F5
  ```
- **未配对的 iPhone** 必须在重启后**重新扫新 QR**（老的 `X-HM://` URI 已废）
- **已配对的 iPhone 不受影响**（paired_clients 里有 key，重启后自动验证）

**容器里验 `SUPPORT_QR_CODE`**（确保 pyqrcode 真的在镜像里）：
```bash
sudo docker exec miot python -c "from pyhap import SUPPORT_QR_CODE; print(SUPPORT_QR_CODE)"
# 必须 True
```

如果 False：**改 `pyproject.toml` 加依赖 + `sudo docker build + compose down && up`**，**不要** `docker exec apk add py-pip && pip install pyqrcode`（apk 仓库在 helix 卡死）。

## 容器内 HomeKit 跑通配方（2026-06-28 实测修正之前的错误结论）

**重要**：之前以为 docker bridge 网络不转发 mDNS multicast、容器里 HomeKit 永远配对不到 — **错了**。实测可以用 default bridge + nginxNet + 端口映射，配对 29 个配件全部正常加载。

**三要素**（缺一不可）：

```yaml
# docker-compose.yml
services:
  miot:
    environment:
      - MIOT_ARGS=serve --http-port 8300 --http-host 0.0.0.0 --homekit
      # ↑ --homekit 必加，否则只起 HTTP MCP
    ports:
      - "8300:8300"      # HTTP MCP
      - "51828:51828"    # HomeKit HAP（必加，iPhone 走这个）
    networks:
      - nginxNet          # HTTP MCP 走 nginxNet 反代
      # HomeKit 不依赖 nginxNet — 直接靠 ports 暴露到 LAN
    volumes:
      - ./.miot-cache:/data/.miot-cache   # 复用现有 homekit.state
```

**为什么 mDNS 在容器里能广播出去**：

- pyhap 自带 zeroconf（asyncio），**不依赖系统 avahi**
- zeroconf 监听所有 interfaces（包括 docker bridge），广播到 LAN iPhone 能收到
- iPhone 直接连 `192.168.1.102:51828`（宿主 LAN IP，端口映射转发）就行
- 多接口重复广播（docker0/br-*/nginxNet）不影响 iPhone — 按 advertised address 选最近

**容器配对前的 iPhone 操作**：

1. iPhone 在同一 LAN，能 mDNS 解析 `miot-x-Bridge-XXXXXX.local`
2. 「家庭」App → + 添加配件 → 扫服务端日志里 `X-HM://<payload>` 的 QR（或点"更多选项"手敲 URI）
3. PIN `123-45-678` 备用（手动输路径在 iOS 26 已被弱化）

**配对成功后的服务端日志**：

```
[miot_x.homekit.bridge] INFO: 已有配对记录 — N 个客户端
[pyhap.accessory_driver] DEBUG: Adding client <client_uuid>
```

`/api/homekit/status` 返回 `paired: true` + `pin: null`（PIN 不再暴露）。

**重新配对**：删 `homekit.state` 重启 + iPhone 端"移除配件" + 重新添加。

## 验收清单

配对成功后：

```bash
# 1. API paired=true
curl -s http://127.0.0.1:8300/api/homekit/status | python3 -c "
import sys, json; d=json.load(sys.stdin)
assert d['enabled'] and d['paired'], f'not paired: {d}'
print('OK')"

# 2. iPhone 家庭 App 看到 29 个配件（按房间分组，自动按 sub_devices 命名）

# 3. 控制一个灯试试（Apple Home → 灯 → 点击开）→ 米家端状态同步

# 4. 控制一个传感器（人体、温度），看 HomeKit 端 30s 轮询是否更新
```