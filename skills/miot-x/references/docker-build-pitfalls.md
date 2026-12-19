# Docker 容器化 miot-x — 项目专属配方

> **通用 Docker build 坑已合并到 `helix-dev-deploy` / `references/docker-build-pitfalls.md`**
> （uv sync/venv/prefix、setcap + non-root exit 126、`.dist-info` 不能删、alpine vs slim `.so` 包名、
> Alpine 源 hang、compose 改 ports 要 `down` 再 `up`、`--no-build`、helix 上 docker 要 `sudo`、
> 完整可工作 Alpine Dockerfile、镜像体积实测）。
> 本文件只留 **miot-x 专属**内容：HomeKit 容器配方、compose 配置、依赖补丁、验证命令。

## TL;DR（miot-x 容器化的 5 条硬规则）

1. **别写 setcap**：`serve --http-port 8300` 是 >1024 端口，non-root 不需要任何 capability；OAuth :443 回调 token 已永久有效，也不需要。写了反而撞 exit 126（见 helix 坑 7-9）。
2. **base image 选 slim**：`python:3.11-slim` 多阶段 ~330 MB，含 `av` 依赖的 Alpine ~638 MB 反而更大。
3. **HomeKit 模式必须**：`MIOT_ARGS` 带 `--homekit` + `ports: 51828:51828` + `pyproject.toml` 列 `pyqrcode`/`base36`/`pypng`。
4. **零外溢**：`volumes: ./.miot-cache:/data/.miot-cache` + `MIOT_CACHE_DIR=/data/.miot-cache` + `HOME=/data`。
5. **改 `ports:` 后必须 `docker compose down` 再 `up -d --no-build`**（`restart` 不够）。

## 容器内 HomeKit 跑通的完整配方（2026-06-28 实测）

**结论**：容器里跑 `--homekit` **完全可行**，29 个配件都能加载，iPhone 可配对（前提：iOS 26 强制 `X-HM://` QR 配对 —— pyproject 必须列 `pyqrcode` + `base36` + `pypng`，否则 iPhone 拿到 PIN 也不配对）。

**关键三要素**（缺一不可）：

```yaml
# docker-compose.yml
services:
  miot:
    environment:
      - MIOT_ARGS=serve --http-port 8300 --http-host 0.0.0.0 --homekit
      # ↑ 别忘了 --homekit！否则只起 HTTP MCP，HomeKit 进程不会跑
    ports:
      - "8300:8300"     # HTTP MCP（helix:8300 / localhost:8300）
      - "51828:51828"   # HomeKit HAP 协议（必须，iPhone 配对走这个端口）
      # ↑ 容器内 :51828 默认绑容器 eth0，宿主需要映射才能被 iPhone 直连
    networks:
      - nginxNet        # HTTP MCP 通过 nginxNet 反代
      # HomeKit 不依赖 nginxNet — 走 ports 直接 LAN 访问
```

**为什么 mDNS 在容器里能广播出去**（之前以为不行）：

- pyhap 自带 zeroconf（用 asyncio），**不依赖系统 avahi**
- zeroconf 监听所有 interfaces（包括 docker bridge），广播到 LAN 时 iPhone 能收到
- 容器绑在 `192.168.1.102:51828`（宿主 LAN IP）通过端口映射暴露，**iPhone 直接连这个 IP 就行**
- 多接口（docker0/br-*/nginxNet）重复广播不影响 iPhone — iPhone 按 advertised address 选最近

**注意**：本机上的 `--homekit` 配对**不要 `--network host`**，那样会丢 nginxNet。用默认 bridge + 端口映射就够。

**HomeKit state 文件**：`homekit.state` 写到 `MIOT_CACHE_DIR`（已通过 bridge.py 修改支持），容器重启后配对记录保留 — iPhone 不用重复配。

## 容器里跑 `--homekit` 之前：补 pyqrcode + base36 到 pyproject

容器 rebuild 装 `pyqrcode`/`base36`/`pypng` 需要 alpine apk 在 helix 拉源（hang 风险）。**改源码一次性解决**：

```toml
# pyproject.toml [project.dependencies]
"qrcode>=8.0",
"pyqrcode>=1.2.1",   # HAP-python QR code (iOS 26 强制)
"base36>=0.1.1",     # X-HM:// payload 编码
"pypng>=0.20220715", # QR PNG 输出
```

rebuild 后启动日志会输出 `扫码 URI: X-HM://0023OA632R6F5` + ASCII QR，iPhone 扫码即可配对。

## docker compose 接 nginxNet 模式（miot-x 完整示例）

**dr 的标准模式**（参考 `wechat-route/docker-compose.yml`）：

```yaml
services:
  miot:
    build:
      context: .
      dockerfile: Dockerfile
    image: miot-x:local
    container_name: miot
    restart: on-failure:10
    user: "1000:1000"
    networks:
      - nginxNet
    ports:
      - "8300:8300"
      - "51828:51828"
    volumes:
      - ./.miot-cache:/data/.miot-cache  # 项目内子目录，零外溢
    environment:
      - MIOT_CACHE_DIR=/data/.miot-cache
      - HOME=/data
      - PYTHONUNBUFFERED=1
      - MIOT_ARGS=serve --http-port 8300 --http-host 0.0.0.0 --homekit
    cap_drop:
      - ALL
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8300/api/status', timeout=5).read()"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 15s
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

networks:
  nginxNet:
    external: true
```

**关键点**：

- `networks: nginxNet`（service-level）+ 底部 `nginxNet: external: true`
- `cap_drop: ALL` 是好习惯，**不要加 `cap_add: NET_BIND_SERVICE`**（>1024 端口不需要）
- `volumes` 用 `./.miot-cache`（项目内），**不要用 `./miot-data`**（多一层）
- `MIOT_CACHE_DIR=/data/.miot-cache` 配合 bind mount，零 home 外溢
- **HomeKit 模式**：`ports` 加 `:51828:51828`，`MIOT_ARGS` 加 `--homekit`

## 验证容器

```bash
sudo docker ps -a --filter name=miot
# 期望: STATUS = Up X minutes (healthy)

sudo docker logs miot --tail 30
# 期望: "🚀 miot-x Web 服务启动" + 设备加载日志

curl -s http://127.0.0.1:8300/api/status
# 期望: {"connected":true,"device_count":N}

# HomeKit 模式：
curl -s http://127.0.0.1:8300/api/homekit/status | python3 -c "
import sys, json; d = json.load(sys.stdin)
print(f'enabled={d[\"enabled\"]}  paired={d[\"paired\"]}  accessories={len(d[\"accessories\"])}')"
# 期望：enabled=True paired=False accessories=29（配对前）
```

**容器内 curl 走 nginx 反代**：nginx 在 nginxNet 里有自己的容器，配置 `proxy_pass http://miot:8300`（容器名解析到 nginxNet IP）。

## 权限历史（结论：不需要特权）

早期记录里为 OAuth :443 回调尝试过 `setcap cap_net_bind_service`（失败于 exit 126）、`capsh --addamb`（seccomp 阻止）、`setpriv --bounding-set`（Alpine BusyBox 不支持）。**最终结论**：token 永久有效 + 端口 >1024 → **全部省掉**，容器保持 `cap_drop: ALL` 最干净。细节与各方案失败原因见 `helix-dev-deploy` / `references/docker-build-pitfalls.md` 坑 7-9 + 「setpriv 结论」章节。
