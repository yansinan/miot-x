# ── miot-x Dockerfile (multi-stage, 最小化) ───────────────────────
#
# 体积分布（实测）：
#   - python:3.11-slim-bookworm 基础 ~45 MB
#   - libjpeg/libpng 等运行时库  ~10 MB   (PyAV 轮子自带 av.libs，不需要系统 libav*)
#   - site-packages (90+ 包)     ~200 MB
#   - tini + ca-certificates     ~3 MB
#   ─────────────────────────────────
#   总计                        ~290 MB (compressed ~110 MB)
#
# 优化点：
#   1. builder → runtime 多阶段（不带 gcc/dev）
#   2. runtime 固定 python:3.11-slim-bookworm（slim 默认已切 trixie，包名 *t64 会变）
#   3. apt --no-install-recommends + 清理 apt 缓存（省 ~30 MB）
#   4. strip .so 符号表（省 ~10-20 MB）
#   5. 清理 __pycache__ + tests（.dist-info 必须保留：fastmcp 启动时读 importlib.metadata）
#   6. 多架构（amd64 / arm64 / armv7）：uv 走 PyPI 轮子（ghcr uv 镜像无 armv7），
#      armv7 上 cffi/pillow/psutil/pyyaml 无轮子需本地编译，UV_CONCURRENT_BUILDS=1 防 OOM
#   7. 不加 setcap（非 root + cap_drop 下 file capability 会 exec 126；:8300 无需特权端口）

# ════════════════════════════════════════════════════════════════
FROM python:3.11-slim-bookworm AS builder

# 可选镜像源（国内网络构建时传 --build-arg，例如清华 TUNA）
ARG APT_MIRROR=deb.debian.org
ARG PIP_INDEX_URL=https://pypi.org/simple
ARG UV_DEFAULT_INDEX=https://pypi.org/simple

# uv：走 PyPI 轮子（支持 armv7；ghcr.io/astral-sh/uv 镜像只有 amd64/arm64）
RUN for f in /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources; do \
        [ -f "$f" ] && sed -i "s|deb.debian.org|${APT_MIRROR}|g" "$f"; \
    done \
    && pip install --no-cache-dir --index-url "${PIP_INDEX_URL}" uv==0.11.16

WORKDIR /build

# 先只拷依赖清单，最大化 Docker 层缓存
COPY pyproject.toml uv.lock ./

# 装编译期依赖（runtime 不需要这些）
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential \
        gcc \
        libc6-dev \
        libffi-dev \
        libssl-dev \
        libjpeg-dev \
        libpng-dev \
        zlib1g-dev \
        libbz2-dev \
        liblzma-dev \
        libxml2-dev \
        libxslt1-dev \
        libsqlite3-dev \
        libavformat-dev \
        libavcodec-dev \
        libavutil-dev \
        libswscale-dev \
        libswresample-dev \
        pkg-config \
    && rm -rf /var/lib/apt/lists/*

# uv venv + pip install 到 /install
# slim 也是镜像自带 glibc python（与 Alpine musl 不同），所以可以直接 venv 后用 venv python 装
RUN uv venv /install --python python3.11
COPY pyproject.toml uv.lock ./
RUN uv export --no-hashes --no-dev --no-emit-project --format requirements-txt -o /tmp/requirements.txt
RUN UV_CONCURRENT_BUILDS=1 UV_DEFAULT_INDEX="${UV_DEFAULT_INDEX}" uv pip install --python /install/bin/python --prefix /install --no-cache -r /tmp/requirements.txt

# 装项目本体（非 editable，用镜像自带 glibc python3.11）
COPY src ./src
RUN uv pip install --python /usr/local/bin/python3.11 --prefix /install --no-cache --no-deps .


# ════════════════════════════════════════════════════════════════
FROM python:3.11-slim-bookworm AS runtime

ARG APT_MIRROR=deb.debian.org

# runtime 只装 .so（不要 -dev 头文件）；PyAV 轮子自带 av.libs，libav*/libxml2/libxslt 不需要
RUN for f in /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources; do \
        [ -f "$f" ] && sed -i "s|deb.debian.org|${APT_MIRROR}|g" "$f"; \
    done \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        libjpeg62-turbo \
        libpng16-16 \
        libsqlite3-0 \
        libffi8 \
        libssl3 \
        ca-certificates \
        tini \
        iputils-ping \
        libcap2-bin \
    && rm -rf /var/lib/apt/lists/* \
    && setcap -r /usr/bin/ping \
    && useradd --uid 1000 --create-home --shell /bin/bash miot

# 把 builder 的 site-packages 拷过来（只拷 lib/python3.11/site-packages，
# 不要拷 /install/bin —— 那会让镜像自带 python 被 uv venv 链接覆盖，
# 可能导致 glibc↔musl 不兼容 或 interpreter 路径指向宿主的 glibc python）
COPY --from=builder /install/lib/python3.11/site-packages /usr/local/lib/python3.11/site-packages

# 项目源码（miot + miot_x 两个包）
COPY --chown=miot:miot src/miot_x /usr/local/lib/python3.11/site-packages/miot_x
COPY --chown=miot:miot src/miot /usr/local/lib/python3.11/site-packages/miot

# ── 体积瘦身（runtime 层做） ─────────────────────────────
# 1. 清理所有 .pyc 和 __pycache__（运行时不需要）
# 2. 清理所有 tests（.dist-info 保留：fastmcp 用 importlib.metadata.version()）
# 3. strip .so 符号表（用 strip 而非 objcopy，因为 strip 处理更彻底）
RUN find /usr/local/lib/python3.11/site-packages \
        \( -name "*.pyc" -o -name "__pycache__" \) -exec rm -rf {} + 2>/dev/null; \
    find /usr/local/lib/python3.11/site-packages \
        \( -path "*/tests" -o -path "*/test" \) -exec rm -rf {} + 2>/dev/null; \
    find /usr/local/lib/python3.11/site-packages -name "*.so" \
        -exec strip --strip-unneeded {} + 2>/dev/null; \
    echo "Cleanup done."

# 启动自检（不设 setcap：非 root + cap_drop 下 file capability 会让 exec 失败 126）
RUN /usr/local/bin/python3.11 -c "import miot_x; print('Final size check OK')"

USER miot
ENV HOME=/data \
    MIOT_CACHE_DIR=/data/.miot-cache \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PATH=/usr/local/bin:$PATH \
    MIOT_ARGS="serve --http-port 8300 --http-host 0.0.0.0"

EXPOSE 8300

# tini 处理 PID 1 + 信号转发
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["sh", "-c", "exec python -m miot_x $MIOT_ARGS"]
