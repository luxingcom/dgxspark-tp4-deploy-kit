#!/bin/bash
# =============================================================
# SCRIPT: monitor_tp4_worker.sh
# VERSION: v1.5-r11
# ROLE: worker(rank1/2/3) systemd 自愈 monitor (02/03/04, systemd ExecStart, 无 -h)
# HOST: dgxspark02/03/04
# DOCS: file:///opt/aicad-prod/docs/scripts/REFERENCE.md
# DOCS: file:///opt/aicad-prod/docs/ops/self-recovery.md
# EXITCODES: 恒非零退出触发 systemd Restart (自愈循环)
# CHANGE: 改脚本须 bash -n + .bak-<tag> 留档 + 更新 REFERENCE.md
# =============================================================
# TP4 worker systemd 自愈 monitor (NODE_RANK/VLLM_HOST_IP 由 systemd Environment 提供)
# head-first 门禁: 等待 head TCPStore 192.168.5.186:25999 (≤120s) 再启动
# 运行中故障自愈: head API 健康 且 TP4 集群已成形(rank 全连 TCPStore) 但本 rank 容器缺失
#                 => 触发 head 全链路重建 (防冷启动互杀: 未成形时不动 head)
# D2 退避: start_tp4_worker.sh 返回 2(模型/NFS 未就绪) => 60s×n 指数退避重试, 不秒退烧 StartLimit
set -uo pipefail
export HOME=/home/liuxiaoya
NAME="vllm-tp4-rank${NODE_RANK}"
MASTER_ADDR="192.168.5.186"
MASTER_PORT="25999"
if docker ps --format '{{.Names}}' | grep -qx "$NAME"; then
  docker wait "$NAME" || true
  exit 1
fi
# 运行中故障检测: 仅当 head /health=200 且 head 侧 TCPStore 已满 3 worker 连接(集群成形) 才杀 head
HCODE=$(curl -s -m 3 -o /dev/null -w '%{http_code}' http://192.168.5.186:8001/health 2>/dev/null || true)
FORMED=$(ssh -o BatchMode=yes -o ConnectTimeout=5 dgxspark01 \
  "ss -tn state established 2>/dev/null | grep -c ':${MASTER_PORT} '" 2>/dev/null || echo 0)
if [ "$HCODE" = "200" ] && [ "${FORMED:-0}" -ge 3 ]; then
  echo "[i] head 健康且集群成形, 但 ${NAME} 缺失 => 触发 head 全链路重建"
  ssh -o BatchMode=yes -o ConnectTimeout=5 dgxspark01 "docker rm -f vllm-tp4-rank0" >/dev/null 2>&1 || true
  sleep 25
fi
# head TCPStore 门禁 (≤120s)
for i in $(seq 1 24); do
  if (exec 3<>/dev/tcp/${MASTER_ADDR}/${MASTER_PORT}) 2>/dev/null; then exec 3>&- 2>&-; break; fi
  if [ "$i" -eq 24 ]; then echo "[fail] head TCPStore 不可达(120s), 放弃"; exit 1; fi
  sleep 5
done
# 启动 (内含 D1 模型就绪门禁); 门禁超时(exit 2) => 指数退避重试, 避免秒退耗尽 StartLimitBurst
for attempt in $(seq 1 10); do
  NODE_RANK="$NODE_RANK" VLLM_HOST_IP="$VLLM_HOST_IP" NCCL_IB_HCA="${NCCL_IB_HCA:-}" NO_WAIT=1 \
    bash /opt/aicad-prod/scripts/start_tp4_worker.sh
  RC=$?
  if [ "$RC" -ne 2 ]; then exit "$RC"; fi
  BACKOFF=$(( 60 * attempt ))
  echo "[i] 模型/NFS 未就绪, ${BACKOFF}s 后重试 (第 ${attempt}/10 次)"
  sleep "$BACKOFF"
done
echo "[fail] 模型就绪重试耗尽(10 次), 退出" >&2
exit 1
