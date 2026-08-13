#!/bin/bash
# =============================================================
# SCRIPT: start_tp4_cluster.sh
# VERSION: v1.5-r11
# USAGE: bash start_tp4_cluster.sh [--help]
# ROLE: TP4 四机编排 (head-first, 幂等) — 在 dgxspark01 运行
# HOST: dgxspark01
# DOCS: file:///opt/aicad-prod/docs/scripts/REFERENCE.md
# DOCS: file:///opt/aicad-prod/docs/ops/maintenance-plans.md
# DOCS: file:///opt/aicad-prod/docs/runbook-tp4-v1.5-2026-08-12.md
# EXITCODES: 0=成功 1=业务失败 2=用法错误 130=被signal
# CHANGE: 改脚本须 check_vllm_script.sh 通过 + .bak-<tag> 留档 + 更新 REFERENCE.md
# =============================================================
# R11 KEY_PARAMS: seqs=6 | util=0.65 | capture=1..64(max64) | PSR: NCCL=8-9 EngineCore=15-19
# rank 映射: 01=0(186) 02=1(187) 04=2(189) 03=3(188) | MASTER_PORT=25999(管理网)
# =============================================================
set -uo pipefail

# -h/--help (无位置参数)
if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  cat <<'EOF'
start_tp4_cluster.sh — TP4 四机编排 (head-first, 幂等, dgxspark01)
  R11 关键参数: seqs=6 | util=0.65 | capture=1..64(max64) | PSR: NCCL=8-9 EngineCore=15-19
  用法: bash start_tp4_cluster.sh [--help]
参考: /opt/aicad-prod/docs/scripts/REFERENCE.md（脚本↔文档索引）| /opt/aicad-prod/docs/README.md（入口）
EOF
  exit 0
fi

HEAD_HOST="dgxspark01"
MASTER_ADDR="192.168.5.186"
MASTER_PORT=25999
API_PORT=8001
API_KEY="${VLLM_API_KEY:?VLLM_API_KEY is not set}"
MAX_WAIT_S=600
HEAD_LOG="$HOME/start_tp4_cluster.log"
PROD=/opt/aicad-prod

# rank->host 映射 (环序)
declare -A RANK_HOST=(
  [1]="dgxspark02:192.168.5.187"
  [2]="dgxspark04:192.168.5.189"
  [3]="dgxspark03:192.168.5.188"
)

ERR_PATTERNS="HFValidationError|nvcc_wrapper|ibv_modify_qp|GLOO|Gloo|connectFullMesh|collective_rpc|NCCL error|OutOfMemory|CUDA out of memory|No such file|not a directory|Engine core initialization failed|ncclSystemError|DistStoreError|NV_ERR_NO_MEMORY|Broken pipe"

ts() { date '+%H:%M:%S'; }
log() { echo "[$(ts)] $*"; }

diagnose() {
  log "[诊断] 关键错误扫描 (head 日志 $HEAD_LOG):"
  grep -E "$ERR_PATTERNS" "$HEAD_LOG" 2>/dev/null | tail -6 || echo "  (无已知错误模式)"
  for r in 0 1 2 3; do
    log "[诊断] rank${r} 容器最近日志:"
    docker logs --tail 8 "vllm-tp4-rank${r}" 2>&1 | tail -6 || true
  done
}

# ---- 守卫: 必须在本机(head)执行 ----
[ "$(hostname)" = "dgxspark01" ] || [ "$(hostname)" = "spark-05cd" ] || {
  echo "ERROR: 本脚本仅可在 head(dgxspark01) 上运行" >&2
  exit 1
}

# ---- 前置: 挂载源 ----
if ! [ -f "$PROD/envs/nvcc_wrapper.py" ]; then
  log "[error] 挂载源缺失: $PROD/envs/nvcc_wrapper.py" >&2
  exit 1
fi
if ! [ -e "$PROD/models/deepseek-v4-flash-0731/config.json" ]; then
  log "[error] 模型挂载源缺失: $PROD/models/deepseek-v4-flash-0731" >&2
  exit 1
fi
log "[ok] 挂载源就绪"

# ---- GPU-gate: nvidia-smi 就绪 (≤180s) ----
log "[pre] GPU 就绪探测 (nvidia-smi, 最多 180s)..."
GPU_OK=0
for ((i=0; i<36; i++)); do
  if nvidia-smi -L >/dev/null 2>&1; then GPU_OK=1; break; fi
  sleep 5
done
if [ "$GPU_OK" -ne 1 ]; then
  log "[error] 180s 内 nvidia-smi 不可用 — GPU 驱动未就绪, 中止" >&2
  exit 1
fi
log "[ok] GPU 就绪 (第 $((i+1)) 次探测)"

# ---- 前置自检: 4 个脚本 ----
log "[pre] 脚本自检: head + 3 worker"
if ! HOME=/home/liuxiaoya "$PROD/scripts/check_vllm_script.sh" "$PROD/scripts/start_tp4_head.sh"; then
  log "[error] head 脚本自检失败" >&2; exit 1
fi
for r in 1 2 3; do
  host="${RANK_HOST[$r]%%:*}"
  if ! ssh -o BatchMode=yes -o ConnectTimeout=5 "$host" "HOME=/home/liuxiaoya $PROD/scripts/check_vllm_script.sh $PROD/scripts/start_tp4_worker.sh"; then
    log "[error] rank${r}($host) 脚本自检失败" >&2; exit 1
  fi
done
log "[ok] 4 脚本自检通过"

# ---- 清理残留容器 (幂等) ----
docker rm -f vllm-tp4-rank0 >/dev/null 2>&1 || true
for r in 1 2 3; do
  host="${RANK_HOST[$r]%%:*}"
  ssh -o BatchMode=yes -o ConnectTimeout=5 "$host" "docker rm -f vllm-tp4-rank${r} >/dev/null 2>&1 || true"
done
log "[ok] 四机容器已清理"

# ---- 8001 释放验证 (head) ----
if ss -tln 2>/dev/null | grep -q ":$API_PORT"; then
  log "[error] :${API_PORT} 仍被占用, 中止" >&2
  ss -tlnp 2>/dev/null | grep ":$API_PORT" | head -2
  exit 1
fi

trap 'if [ $? -ne 0 ]; then log "[FAIL] 编排中止, 执行诊断:"; diagnose; fi' EXIT

# ---- 1. 启动 head(rank0) ----
log "[step 1/4] 启动 head 容器 (rank0)..."
nohup bash "$PROD/scripts/start_tp4_head.sh" > "$HEAD_LOG" 2>&1 &
HEAD_PID=$!
log "[i] head 启动脚本后台 PID=$HEAD_PID, 日志: $HEAD_LOG"

# ---- 2. 轮询 head TCPStore :25999 ----
log "[step 2/4] 轮询 head TCPStore :${MASTER_PORT} 就绪 (最多 ${MAX_WAIT_S}s)..."
HEAD_READY=0
CONSEC=0
for ((i=0; i<MAX_WAIT_S/5; i++)); do
  if ss -tln 2>/dev/null | grep -q ":$MASTER_PORT"; then
    CONSEC=$((CONSEC+1))
    if [ "$CONSEC" -ge 2 ]; then HEAD_READY=1; log "[ok] TCPStore :${MASTER_PORT} 就绪 (连续 2 次)"; break; fi
  else
    CONSEC=0
  fi
  sleep 5
done
if [ "$HEAD_READY" -ne 1 ]; then
  log "[error] head TCPStore 未就绪, 中止" >&2
  diagnose
  exit 1
fi

# ---- 3. 启动 3 个 worker (rank1=02, rank2=04, rank3=03) ----
# 方案A: per-rank 邻接口 HCA (各 rank 只暴露与两 RING 邻居直连的口)
declare -A RANK_HCA=(
  [1]="rocep1s0f1,rocep1s0f0"   # 02: 136->01, 10.20.0.9->04
  [2]="rocep1s0f1,rocep1s0f0"   # 04: 138->03, 10.20.0.10->02
  [3]="rocep1s0f1,rocep1s0f0"   # 03: 138->04, 140->01
)
for r in 1 2 3; do
  host="${RANK_HOST[$r]%%:*}"
  ip="${RANK_HOST[$r]##*:}"
  log "[step 3/4] 启动 rank${r} worker (${host}, ${ip}, HCA=${RANK_HCA[$r]})..."
  ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" \
    "NODE_RANK=${r} VLLM_HOST_IP=${ip} NCCL_IB_HCA=${RANK_HCA[$r]} nohup bash $PROD/scripts/start_tp4_worker.sh > $HOME/start_tp4_rank${r}.log 2>&1 &"
  log "[i] rank${r} 启动命令已下发 (${host})"
done

# ---- 4. worker 存活与对端门禁 (120s) ----
log "[step 4/4] 等待 worker 容器出现 (对端门禁 120s)..."
for r in 1 2 3; do
  host="${RANK_HOST[$r]%%:*}"
  OK=0
  for ((w=0; w<24; w++)); do
    if ssh -o BatchMode=yes -o ConnectTimeout=5 "$host" "docker ps --format '{{.Names}}' | grep -q '^vllm-tp4-rank${r}$'"; then
      OK=1; log "[ok] rank${r}(${host}) 容器已起 (第 $((w+1)) 次, ${w}*5s)"
      break
    fi
    sleep 5
  done
  if [ "$OK" -ne 1 ]; then
    log "[error] rank${r}(${host}) 容器未在 120s 内出现, 中止" >&2
    diagnose
    exit 1
  fi
done

log "[ok] 四机 TP4 容器均已启动. head 日志: $HEAD_LOG"
log "[i] 等待全部就绪: 轮询 head 'Application startup complete' (最长 15min)"
for i in $(seq 1 180); do
  if docker logs vllm-tp4-rank0 2>&1 | grep -q "Application startup complete"; then
    log "[ok] TP4 READY (${i}0s)"
    exit 0
  fi
  sleep 10
done
log "[warn] 未就绪, 观察 docker logs vllm-tp4-rank0" >&2
exit 1
