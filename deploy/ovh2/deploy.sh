#!/bin/bash
# 部署 / 升级 / 回滚 ovh2 上的 vm2api
#   ./deploy.sh            部署 ../../.docker-version 记录的最新镜像版本
#   ./deploy.sh v3         部署（或回滚到）指定版本
# 只同步 docker-compose.yml，不覆盖服务器上的 .env / data / vms。
set -euo pipefail
cd "$(dirname "$0")"
HOST="${DEPLOY_HOST:-ovh2}"
DIR="/opt/vm2api"
TAG="${1:-v$(cat ../../.docker-version)}"
[[ "$TAG" =~ ^v[0-9]+$ ]] || { echo "版本号格式应为 vN: $TAG"; exit 1; }

echo ">> ${HOST}:${DIR} 部署 vm2api:${TAG}"
scp -q docker-compose.yml "${HOST}:${DIR}/docker-compose.yml.new"
ssh "$HOST" bash -s -- "$DIR" "$TAG" <<'REMOTE'
set -euo pipefail
DIR="$1"; TAG="$2"
cd "$DIR"
mkdir -p backups
TS=$(date +%Y%m%d_%H%M%S)
[ -f docker-compose.yml ] && cp docker-compose.yml "backups/docker-compose.yml.$TS"
cp .env "backups/env.$TS" && chmod 600 "backups/env.$TS"
mv docker-compose.yml.new docker-compose.yml
sed -i "s/^VM2API_IMAGE_TAG=.*/VM2API_IMAGE_TAG=${TAG}/" .env
docker compose pull
docker compose up -d
echo ">> 等待健康检查..."
for i in $(seq 1 30); do
  st=$(docker inspect -f '{{.State.Health.Status}}' vm2api 2>/dev/null || echo none)
  [ "$st" = healthy ] && break
  sleep 5
done
docker compose ps
curl -fsS --noproxy '*' http://127.0.0.1:8787/health; echo
[ "$st" = healthy ] || { echo "!! 未在 150s 内变为 healthy（当前 $st），查看: docker logs --tail 200 vm2api"; exit 1; }
echo ">> 完成：vm2api:${TAG}（旧配置备份在 $DIR/backups/*.$TS）"
REMOTE
