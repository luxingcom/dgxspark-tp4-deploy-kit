#!/bin/bash
# =============================================================================
# setup-registry.sh — 私有 Docker registry（镜像仓库）建仓脚本
# 用途：在 registry 节点（本例为 worker 节点之一）启动 registry:2 私有仓库，
#       供四机 docker pull / tag 切换使用，避免每次从 ghcr.io 拉取大镜像。
# 用法：bash setup-registry.sh          # 默认数据卷 /data/registry，端口 5000
# 前置：四机 /etc/docker/daemon.json 的 insecure-registries 需加入
#       "<REGISTRY_IP>:5000"（见本包 configs/docker/daemon.json 示例）
# =============================================================================
set -euo pipefail

REGISTRY_IP="${REGISTRY_IP:-192.168.5.187}"
REGISTRY_PORT="${REGISTRY_PORT:-5000}"
DATA_DIR="${REGISTRY_DATA_DIR:-/data/registry}"
IMAGE="${REGISTRY_IMAGE:-registry:2}"

echo "== 建仓: ${IMAGE}  ->  ${REGISTRY_IP}:${REGISTRY_PORT}  (数据卷 ${DATA_DIR})"

mkdir -p "${DATA_DIR}"

docker rm -f registry 2>/dev/null || true

docker run -d --name registry \
  --restart unless-stopped \
  -p "${REGISTRY_PORT}:5000" \
  -v "${DATA_DIR}:/var/lib/registry" \
  "${IMAGE}"

sleep 2
echo "== catalog 自检 =="
curl -s -m5 "http://${REGISTRY_IP}:${REGISTRY_PORT}/v2/_catalog" || echo "(仓库为空或尚未推送镜像)"
echo
echo "== 完成。四机拉取示例：docker pull ${REGISTRY_IP}:${REGISTRY_PORT}/<repo>:<tag>"
