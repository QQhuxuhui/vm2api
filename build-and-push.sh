#!/bin/bash
# =============================================================================
# vm2api：构建并推送镜像到阿里云 ACR
#
#   镜像线  registry.cn-shanghai.aliyuncs.com/hxh_ai/vm2api:vN（+ latest）
#   版本号  .docker-version 记录已发布的最新版本，每次运行 +1，推送成功后才写回
#   架构    linux/amd64（Dockerfile 里的 Go helper 和 payload 二进制都是 amd64）
#
# 构建期需要访问 GitHub Release（payload 二进制）、Go 模块、npm，
# 默认沿用本机的 HTTPS_PROXY/HTTP_PROXY 作为构建代理（--network=host）。
#
# 用法：
#   ./build-and-push.sh                    交互式（确认 + 是否用缓存）
#   ./build-and-push.sh -y                 免交互，使用缓存
#   ./build-and-push.sh -y --no-cache      免交互，不用缓存
#   ./build-and-push.sh --build-only       只构建，不登录/推送，不改版本号
#   BUILD_HTTP_PROXY=http://127.0.0.1:7890 ./build-and-push.sh   指定构建代理
#   BUILD_HTTP_PROXY=none ./build-and-push.sh                     不使用代理
# =============================================================================
set -e

REGISTRY="registry.cn-shanghai.aliyuncs.com"
NAMESPACE="hxh_ai"
IMAGE_NAME="vm2api"
VERSION_FILE=".docker-version"
PLATFORM="linux/amd64"
PUSH_RETRIES=3   # ACR 认证偶发 TLS 握手超时，推送失败自动重试

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

ASSUME_YES=false
USE_CACHE=true
BUILD_ONLY=false
for arg in "$@"; do
    case "$arg" in
        -y|--yes) ASSUME_YES=true ;;
        --no-cache) USE_CACHE=false ;;
        --build-only) BUILD_ONLY=true ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *) echo -e "${RED}未知参数: $arg${NC}"; exit 1 ;;
    esac
done

cd "$(dirname "$0")"

# 构建代理：显式 BUILD_HTTP_PROXY > 本机 HTTPS_PROXY/HTTP_PROXY；设为 none 关闭
PROXY="${BUILD_HTTP_PROXY:-${HTTPS_PROXY:-${https_proxy:-${HTTP_PROXY:-${http_proxy:-}}}}}"
[ "$PROXY" = "none" ] && PROXY=""

if [ ! -f "$VERSION_FILE" ]; then
    echo "0" > "$VERSION_FILE"
    echo -e "${YELLOW}创建版本文件: $VERSION_FILE${NC}"
fi
CURRENT_VERSION=$(cat "$VERSION_FILE")
NEW_VERSION=$((CURRENT_VERSION + 1))
FULL_IMAGE="${REGISTRY}/${NAMESPACE}/${IMAGE_NAME}"
BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")
COMMIT_HASH=$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")
APP_VERSION=$(cat VERSION 2>/dev/null || echo "unknown")

if [ -n "$(git status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    echo -e "${YELLOW}提示：工作区有未提交的改动，镜像内容与 commit ${COMMIT_HASH} 不完全一致${NC}"
fi

echo ""
echo "================================"
echo "Docker 镜像构建与推送（vm2api）"
echo "================================"
echo "分支:     ${BRANCH}"
echo "Commit:   ${COMMIT_HASH}"
echo "应用版本: ${APP_VERSION}"
echo "镜像仓库: ${FULL_IMAGE}"
echo "镜像版本: v${CURRENT_VERSION} → v${NEW_VERSION}"
echo "平台:     ${PLATFORM}"
echo "构建代理: ${PROXY:-不使用}"
echo "缓存:     $([ "$USE_CACHE" = true ] && echo 使用 || echo 不使用)"
echo "模式:     $([ "$BUILD_ONLY" = true ] && echo 仅构建 || echo 构建并推送)"
echo "================================"
echo ""

if [ "$ASSUME_YES" = false ]; then
    read -p "是否继续? (y/n): " -n 1 -r; echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then echo -e "${RED}操作已取消${NC}"; exit 1; fi
    read -p "是否使用 Docker 缓存加速构建? (y/n, 默认 y): " -n 1 -r; echo
    if [[ $REPLY =~ ^[Nn]$ ]]; then USE_CACHE=false; fi
fi

# ---- [1/3] 构建 ----------------------------------------------------------
echo -e "${GREEN}[1/3] 正在构建镜像...${NC}"
BUILD_ARGS=(
    --platform "${PLATFORM}"
    --label "org.opencontainers.image.revision=${COMMIT_HASH}"
    --label "org.opencontainers.image.version=${APP_VERSION}"
    -t "${FULL_IMAGE}:v${NEW_VERSION}"
    -t "${FULL_IMAGE}:latest"
)
DOCKER_NET_ARGS=()
if [ -n "$PROXY" ]; then
    NOPROXY_LIST="localhost,127.0.0.1,.aliyuncs.com,goproxy.cn"
    BUILD_ARGS+=(
        --build-arg "HTTP_PROXY=${PROXY}"
        --build-arg "HTTPS_PROXY=${PROXY}"
        --build-arg "http_proxy=${PROXY}"
        --build-arg "https_proxy=${PROXY}"
        --build-arg "NO_PROXY=${NOPROXY_LIST}"
        --build-arg "no_proxy=${NOPROXY_LIST}"
        # payload 阶段用 Node 原生 fetch 下载 GitHub Release，需显式开启环境代理
        --build-arg "NODE_USE_ENV_PROXY=1"
    )
    # 代理在宿主机 127.0.0.1 上，构建容器需共享宿主网络才能访问
    DOCKER_NET_ARGS=(--network=host)
else
    # 无代理时 Go 模块走国内镜像
    BUILD_ARGS+=(
        --build-arg "GOPROXY=https://goproxy.cn,direct"
        --build-arg "GOSUMDB=sum.golang.google.cn"
    )
fi
[ -n "$VM2API_PAYLOAD_BASE_URL" ] && BUILD_ARGS+=(--build-arg "VM2API_PAYLOAD_BASE_URL=${VM2API_PAYLOAD_BASE_URL}")
[ "$USE_CACHE" = false ] && BUILD_ARGS+=(--no-cache --pull)

DOCKER_BUILDKIT=1 docker build "${DOCKER_NET_ARGS[@]}" "${BUILD_ARGS[@]}" .
echo -e "${GREEN}✓ 镜像构建成功${NC}"

if [ "$BUILD_ONLY" = true ]; then
    echo ""
    echo "仅构建模式，未推送，版本号未变更。本地镜像:"
    echo "  - ${FULL_IMAGE}:v${NEW_VERSION}"
    echo "  - ${FULL_IMAGE}:latest"
    exit 0
fi

# ---- [2/3] 登录（已有登录态则跳过）---------------------------------------
echo ""
echo -e "${GREEN}[2/3] 检查阿里云镜像仓库登录态...${NC}"
if grep -q "\"${REGISTRY}\"" "${HOME}/.docker/config.json" 2>/dev/null; then
    echo "已有 ${REGISTRY} 的登录凭据，跳过 docker login"
else
    docker login "${REGISTRY}"
fi

# ---- [3/3] 推送（带重试）+ 校验 -----------------------------------------
echo ""
echo -e "${GREEN}[3/3] 正在推送镜像...${NC}"
push_with_retry() {
    local ref="$1" n=1
    until docker push "$ref"; do
        if [ "$n" -ge "$PUSH_RETRIES" ]; then
            echo -e "${RED}推送 ${ref} 失败（已重试 ${PUSH_RETRIES} 次）${NC}"; return 1
        fi
        n=$((n + 1)); echo -e "${YELLOW}推送失败，第 ${n}/${PUSH_RETRIES} 次重试...${NC}"; sleep 5
    done
}
push_with_retry "${FULL_IMAGE}:v${NEW_VERSION}"
push_with_retry "${FULL_IMAGE}:latest"
docker manifest inspect "${FULL_IMAGE}:v${NEW_VERSION}" >/dev/null 2>&1 \
    && echo -e "${GREEN}✓ 仓库中已能查到 v${NEW_VERSION} 的 manifest${NC}" \
    || { echo -e "${RED}仓库中查不到 v${NEW_VERSION}，请检查推送${NC}"; exit 1; }

echo "$NEW_VERSION" > "$VERSION_FILE"

echo ""
echo "================================"
echo -e "${GREEN}✓ 完成！${NC}"
echo "================================"
echo "镜像版本已更新: v${CURRENT_VERSION} → v${NEW_VERSION}（记得提交 ${VERSION_FILE}）"
echo ""
echo "已推送的镜像:"
echo "  - ${FULL_IMAGE}:v${NEW_VERSION}"
echo "  - ${FULL_IMAGE}:latest"
echo ""
echo "服务器上使用（沿用项目自带 docker-compose.yml）:"
echo "  VM2API_IMAGE=${FULL_IMAGE} VM2API_IMAGE_TAG=v${NEW_VERSION} docker compose pull"
echo "  VM2API_IMAGE=${FULL_IMAGE} VM2API_IMAGE_TAG=v${NEW_VERSION} docker compose up -d"
echo "================================"
