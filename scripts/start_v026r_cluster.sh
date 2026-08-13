#!/bin/bash
# =============================================================
# 环境E 双机 vLLM 集群编排启动脚本 (nccl-fix 2026-08-06, SRE 雷克斯)
# 加固版 v2.0 (2026-08-08, 甄宇航 + Cody 审查):
#  - 幂等性: 端口/残留检查 + 自动清理残留容器与孤儿进程
#  - 失败诊断: trap EXIT 自动抓关键错误 (HFValidationError/nvcc/ibv_modify_qp/Gloo/OOM)
#  - 双阶段健康: /health 引擎就绪 -> /v1/models 服务就绪
#  - 挂载预检: 关键挂载源 (nvcc_wrapper/models) 存在性检查
# 用法: bash ~/start_v026r_cluster.sh   (在 head 机 dgxspark01 上运行)
# DOCS: file:///opt/aicad-prod/docs/scripts/REFERENCE.md | file:///opt/aicad-prod/docs/rollback-anchors-2026-08-12.md
# =============================================================
set -uo pipefail

HEAD_HOST="dgxspark01"   # 本机
WORKER_HOST="dgxspark02"     # head->worker SSH 别名 (10.100.136.2, 见 head ~/.ssh/config)
MASTER_IP="10.100.136.1"
MASTER_PORT=25000
API_PORT=8001
API_KEY="${VLLM_API_KEY:?VLLM_API_KEY is not set}"
MAX_WAIT_S=600   # 10 分钟
HEAD_LOG="$HOME/start_head_v026r_cluster.log"
PROD=/opt/aicad-prod

# 关键错误模式 (快速定位根因)
# [2026-08-11 补全] 追加 ncclSystemError / DistStoreError / NV_ERR_NO_MEMORY / Broken pipe (见任务5)
ERR_PATTERNS="HFValidationError|nvcc_wrapper|ibv_modify_qp|GLOO|Gloo|connectFullMesh|collective_rpc|NCCL error|OutOfMemory|CUDA out of memory|No such file|not a directory|Engine core initialization failed|ncclSystemError|DistStoreError|NV_ERR_NO_MEMORY|Broken pipe"

ts() { date '+%H:%M:%S'; }
log() { echo "[$(ts)] $*"; }

diagnose() {
  log "[诊断] 关键错误扫描 (head 日志 $HEAD_LOG):"
  grep -E "$ERR_PATTERNS" "$HEAD_LOG" 2>/dev/null | tail -6 || echo "  (无已知错误模式)"
  log "[诊断] head 容器最近日志:"
  docker logs --tail 15 vllm-envE-node 2>&1 | tail -10 || true
  log "[诊断] worker 侧最近日志:"
  ssh -o BatchMode=yes -o ConnectTimeout=8 "$WORKER_HOST" 'docker logs --tail 15 vllm-envE-worker 2>&1 | tail -10' 2>/dev/null || true
}

# ---- 守卫: 必须在本机(head)执行 ----
[ "$(hostname)" = "dgxspark01" ] || [ "$(hostname)" = "spark-05cd" ] || {
  echo "ERROR: 本脚本仅可在 head(dgxspark01) 上运行" >&2
  exit 1
}

# ---- 前置检查: 幂等 (端口/残留/挂载源) ----
log "[pre] 前置检查: 端口占用 / 残留容器 / 挂载源"
if ss -tln 2>/dev/null | grep -q ":$MASTER_PORT"; then
  log "[warn] :${MASTER_PORT} 已被占用, 检查是否为残留 TCPStore"
  ss -tlnp 2>/dev/null | grep ":$MASTER_PORT" | head -2
fi
# [2026-08-10 B6] 8001 占用检查已移至容器清理之后 (防 unless-stopped 先拉起 vLLM 误判中止)
if ! [ -f "$PROD/envs/nvcc_wrapper.py" ]; then
  log "[error] 挂载源缺失: $PROD/envs/nvcc_wrapper.py (需从对端拷贝, 见 Runbook)" >&2
  exit 1
fi
if ! [ -e "$PROD/models/deepseek-v4-flash-0731/config.json" ]; then
  log "[error] 模型挂载源缺失: $PROD/models/deepseek-v4-flash-0731 (软链失效?)" >&2
  exit 1
fi
log "[ok] 挂载源就绪"

# [2026-08-10 GPU-gate] boot 初期 GPU 驱动可能未就绪 (实测 head 首次启动 ncclSystemError), 先探测再编排
log "[pre] GPU 就绪探测 (nvidia-smi, 最多 180s)..."
GPU_OK=0
for ((i=0; i<36; i++)); do
  if nvidia-smi -L >/dev/null 2>&1; then GPU_OK=1; break; fi
  sleep 5
done
if [ "$GPU_OK" -ne 1 ]; then
  log "[error] 180s 内 nvidia-smi 不可用 — GPU 驱动未就绪, 中止 (请检查 nvidia-persistenced)" >&2
  exit 1
fi
log "[ok] GPU 就绪 (nvidia-smi -L 通过, 第 $((i+1)) 次探测)"

# [2026-08-11 GPU-gate 增强] NVRM 慢性问题: GB10 统一内存下 NV_ERR_NO_MEMORY(0x51) 偶发,
#   -L 探测通过后仍有启动即崩溃风险 => 追加两重健康门禁 (各最多 300s):
#   a) dmesg 最近 60s 内出现 NV_ERR_NO_MEMORY => 视为 NVRM 未自愈, 等待重试
#   b) nvidia-smi 可用显存 < 32GiB => 视为显存未释放/分配异常, 等待重试
#  注: liuxiaoya 下 dmesg 可能受限 (dmesg_restrict), 受限时该子项跳过不阻塞
log "[pre] GPU 健康增强 (dmesg NO_MEMORY + 显存>=32GiB, 各最多 300s)..."
recent_nomemory() {
  # 返回 0 = 最近 60s 内 dmesg 有 NV_ERR_NO_MEMORY; 1 = 无 或 dmesg 受限不可用
  local dout now ts ep
  dout=$(dmesg -T 2>/dev/null | grep -i "NV_ERR_NO_MEMORY" | tail -5) || return 1
  [ -n "$dout" ] || return 1
  now=$(date +%s)
  while IFS= read -r line; do
    ts=$(printf '%s' "$line" | sed -n 's/^\[\([^]]*\)\].*/\1/p')
    [ -n "$ts" ] || continue
    ep=$(date -d "$ts" +%s 2>/dev/null)
    [ -n "$ep" ] && [ $((now - ep)) -le 60 ] && return 0
  done <<< "$dout"
  return 1
}
GPU_HEALTH_OK=0
DMESG_UNAVAIL_WARNED=0
MEM_N_A_WARNED=0
for ((g=0; g<60; g++)); do
  HEALTH_FAIL=""
  if dmesg -T >/dev/null 2>&1; then
    if recent_nomemory; then
      HEALTH_FAIL="dmesg 60s 内出现 NV_ERR_NO_MEMORY"
    fi
  elif [ "$DMESG_UNAVAIL_WARNED" -eq 0 ]; then
    DMESG_UNAVAIL_WARNED=1
    log "[warn] dmesg 不可用(可能受限), NO_MEMORY 子项跳过, 仅按显存门禁判定"
  fi
  # 实测: GB10 统一内存 nvidia-smi memory.free 返回 [N/A] (驱动不支持该查询)
  # => 数值可读时强制 >=32GiB; N/A/空/非数值 时子项跳过不阻塞 (避免正常启动被误拦)
  FREE_MIB=$(nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' ')
  case "$FREE_MIB" in
    ''|*[!0-9]*)
      if [ "$MEM_N_A_WARNED" -eq 0 ]; then
        MEM_N_A_WARNED=1
        log "[warn] nvidia-smi memory.free 不可用(返回 '$FREE_MIB'), 显存门禁子项跳过, 仅按 dmesg NO_MEMORY 判定"
      fi
      ;;
    *)
      if [ "$FREE_MIB" -lt 32768 ]; then
        [ -n "$HEALTH_FAIL" ] && HEALTH_FAIL="${HEALTH_FAIL}; "
        HEALTH_FAIL="${HEALTH_FAIL}可用显存 ${FREE_MIB}MiB < 32GiB"
      fi
      ;;
  esac
  if [ -z "$HEALTH_FAIL" ]; then
    GPU_HEALTH_OK=1
    log "[ok] GPU 健康门禁通过 (可用显存 ${FREE_MIB}MiB, 无近期 NV_ERR_NO_MEMORY, 第 $((g+1)) 次)"
    break
  fi
  log "[warn] GPU 健康未就绪 (第 $((g+1)) 次): ${HEALTH_FAIL} — 等待 5s 重试"
  sleep 5
done
if [ "$GPU_HEALTH_OK" -ne 1 ]; then
  log "[error] 300s 内 GPU 健康未就绪 — 疑似 NVRM NV_ERR_NO_MEMORY 或显存不足, 中止 (重启后同配置可恢复)" >&2
  exit 1
fi

# ---- 2026-08-10 加固: 双脚本前置自检 (防续行断裂/参数缺失, 详见 check_vllm_script.sh) ----
log "[pre] 脚本自检: head + worker"
if ! HOME=/home/liuxiaoya "$PROD/scripts/check_vllm_script.sh" "$PROD/scripts/start_head_v026r.sh"; then
  log "[error] head 脚本自检失败, 终止编排" >&2
  exit 1
fi
if ! ssh -o BatchMode=yes -o ConnectTimeout=5 "$WORKER_HOST" "HOME=/home/liuxiaoya $PROD/scripts/check_vllm_script.sh $PROD/scripts/start_worker_v026r.sh"; then
  log "[error] worker 脚本自检失败, 终止编排" >&2
  exit 1
fi
log "[ok] 双脚本自检通过"


# ---- 清理残留容器 (幂等: 原脚本仅报错, 现在自动清理) ----
if docker ps --format "{{.Names}}" | grep -q "^vllm-envE-node$"; then
  log "[warn] head 容器仍在运行, 自动停止并移除 (幂等清理)"
  docker rm -f vllm-envE-node >/dev/null 2>&1
fi
if ssh -o BatchMode=yes -o ConnectTimeout=5 "$WORKER_HOST" 'docker ps --format "{{.Names}}" | grep -q "^vllm-envE-worker$"'; then
  log "[warn] worker 容器仍在运行, 自动停止并移除 (幂等清理)"
  ssh -o BatchMode=yes "$WORKER_HOST" 'docker rm -f vllm-envE-worker >/dev/null 2>&1'
fi
log "[ok] 双机容器已清理, 可以开始"
# [2026-08-10 B6] 清理后验证 8001 确实释放 (容器已 rm, 若仍占用=进程残留/外部服务, 中止)
if ss -tln 2>/dev/null | grep -q ":$API_PORT"; then
  log "[error] :${API_PORT} 清理容器后仍被占用 — 疑似 vLLM 进程残留或外部服务, 中止 (请人工确认)" >&2
  ss -tlnp 2>/dev/null | grep ":$API_PORT" | head -2
  exit 1
fi

# ---- trap: 失败时自动诊断 ----
trap 'if [ $? -ne 0 ]; then log "[FAIL] 编排中止, 执行诊断:"; diagnose; fi' EXIT

# 1. 启动 head(rank0) 容器 (后台)
log "[step 1/4] 启动 head 容器 (rank0)..."
nohup bash "$PROD/scripts/start_head_v026r.sh" > "$HEAD_LOG" 2>&1 &
HEAD_PID=$!
log "[i] head 启动脚本后台 PID=$HEAD_PID, 日志: $HEAD_LOG"

# 2. 轮询 head 的 25000 (TCPStore) 就绪 (连续 2 次通过)
log "[step 2/4] 轮询 head TCPStore :${MASTER_PORT} 就绪 (最多 ${MAX_WAIT_S}s)..."
HEAD_READY=0
for ((i=0; i<MAX_WAIT_S/5; i++)); do
  if nc -z "$MASTER_IP" $MASTER_PORT 2>/dev/null || \
     ss -tln 2>/dev/null | grep -q ":$MASTER_PORT"; then
    sleep 2
    if nc -z "$MASTER_IP" $MASTER_PORT 2>/dev/null || \
       ss -tln 2>/dev/null | grep -q ":$MASTER_PORT"; then
      HEAD_READY=1
      log "[ok] head TCPStore :${MASTER_PORT} 就绪 (第 $((i+1)) 次检查, 连续2次确认)"
      break
    fi
  fi
  sleep 5
done
if [ "$HEAD_READY" -ne 1 ]; then
  log "[error] head TCPStore :${MASTER_PORT} 10 分钟内未就绪, 中止。诊断信息见上" >&2
  exit 1
fi

# [2026-08-11 对端可达性门禁] boot 初期 02 网卡可能未 up (实测 No route to host),
#  在启动 worker 前先探测对端, 每 10s 重试最多 120s, 仍失败报错退出
log "[pre] 对端 dgxspark02 可达性探测 (ssh BatchMode / nc :22, 最多 120s)..."
PEER_OK=0
for ((p=0; p<12; p++)); do
  if ssh -o BatchMode=yes -o ConnectTimeout=5 "$WORKER_HOST" true 2>/dev/null || \
     nc -z 10.100.136.2 22 2>/dev/null; then
    PEER_OK=1
    log "[ok] 对端 dgxspark02 可达 (第 $((p+1)) 次探测)"
    break
  fi
  sleep 10
done
if [ "$PEER_OK" -ne 1 ]; then
  log "[error] 120s 内 dgxspark02 不可达 (ssh/nc :22 均失败) — 疑似网卡未 up 或 No route to host, 中止" >&2
  exit 1
fi

# 3. 启动 worker(rank1) 容器 (head 的 TCPStore 已就绪, worker 可正常 join)
log "[step 3/4] 启动 worker 容器 (rank1)..."
if ssh -o BatchMode=yes "$WORKER_HOST" 'bash /opt/aicad-prod/scripts/start_worker_v026r.sh'; then
  log "[ok] worker 启动脚本执行成功"
else
  log "[error] worker 启动脚本失败" >&2
  exit 1
fi

# 4. 轮询 head API 就绪 (双阶段: /health 引擎 up -> /v1/models 服务就绪)
log "[step 4/4] 轮询 head API :${API_PORT} 就绪 (最多 ${MAX_WAIT_S}s)..."
API_READY=0
for ((i=0; i<MAX_WAIT_S/5; i++)); do
  HC=$(curl -s -m 5 -o /dev/null -w "%{http_code}" "http://${MASTER_IP}:${API_PORT}/health" 2>/dev/null)
  if [ "$HC" = "200" ]; then
    MODELS=$(curl -s -m 5 "http://${MASTER_IP}:${API_PORT}/v1/models" -H "Authorization: Bearer ${API_KEY}" 2>/dev/null | grep -c "deepseek" || true)
    if [ "$MODELS" -ge 1 ]; then
      API_READY=1
      log "[ok] head API :${API_PORT} 就绪 (/health 200 + /v1/models 含模型, 第 $((i+1)) 次检查)"
      break
    fi
  fi
  sleep 5
done
if [ "$API_READY" -ne 1 ]; then
  log "[error] head API :${API_PORT} 10 分钟内未就绪, 中止。诊断信息见上" >&2
  exit 1
fi

log "=============================================="
log "[ok] 集群全部就绪: head(rank0)+worker(rank1) UP, API :${API_PORT} 200"
log "     8001: http://127.0.0.1:${API_PORT}/v1/models (internal key)"
log "     8003/4000: 由 worker 机 litellm-proxy 提供, 不受本脚本影响"
log "=============================================="
trap - EXIT
exit 0
