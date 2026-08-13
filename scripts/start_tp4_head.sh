#!/bin/bash
# =============================================================
# SCRIPT: start_tp4_head.sh
# VERSION: v1.5-r11
# USAGE: bash start_tp4_head.sh [--help]  (systemd 由 monitor_tp4_head.sh 调用)
# ROLE: head(rank0) 启动 — dgxspark01 (192.168.5.186)
# HOST: dgxspark01
# DOCS: file:///opt/aicad-prod/docs/scripts/REFERENCE.md
# DOCS: file:///opt/aicad-prod/docs/ops/server-maintenance-handbook.md
# DOCS: file:///opt/aicad-prod/docs/runbook-tp4-v1.5-2026-08-12.md
# EXITCODES: 0=成功 1=业务失败 2=用法错误 130=被signal
# CHANGE: 改脚本须 check_vllm_script.sh 通过 + .bak-<tag> 留档 + 更新 REFERENCE.md
# =============================================================
# R11 KEY_PARAMS: --max-num-seqs 6 | --gpu-memory-utilization 0.65 |
#                 --max-cudagraph-capture-size 64 (capture-sizes 1..64 含 36) |
#                 PSR: NCCL=8-9 (isolcpus) | EngineCore=15-19 (shim v8)
# TP4 环网: 01=rank0(186) 02=rank1(187) 04=rank2(189) 03=rank3(188)
# 控制面: MASTER_ADDR/VLLM_HOST_IP=192.168.5.186 MASTER_PORT=25999
# 容器: vllm-tp4-rank0 --restart no
# =============================================================
set -euo pipefail

# -h/--help (无位置参数, 不干扰 systemd/monitor 调用)
if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  cat <<'EOF'
start_tp4_head.sh — TP4 head(rank0) 启动 (dgxspark01)
  R11 关键参数: seqs=6 | util=0.65 | capture=1..64(max64) | PSR: NCCL=8-9 EngineCore=15-19
  用法: systemd(monitor_tp4_head.sh) 调用, 或手动 bash start_tp4_head.sh [--help]
参考: /opt/aicad-prod/docs/scripts/REFERENCE.md（脚本↔文档索引）| /opt/aicad-prod/docs/README.md（入口）
EOF
  exit 0
fi

[ "$(hostname)" = "dgxspark01" ] && [ "${NODE_RANK:-0}" = "0" ] || {
  echo "ERROR: 本脚本仅可在 dgxspark01(NODE_RANK=0) 运行" >&2
  exit 1
}

IMG="192.168.5.187:5000/anemll/dspark-vllm-gx10:0.2.1-v026.0"
NAME="vllm-tp4-rank0"
NEW_SERVED_NAME="deepseek-v4-flash-0731"
PORT="8001"
MASTER_ADDR="192.168.5.186"
MASTER_PORT="25999"
NODE_RANK=0

# ---- 回滚锚点 ----
docker inspect "$NAME" > "/opt/aicad-prod/backup/rollback_tp4-rank0.json" 2>/dev/null || true

SERVE_CMD="vllm serve\
  --model /models\
  --served-model-name deepseek-v4-flash-0731\
  --kv-cache-dtype nvfp4_ds_mla\
  --max-model-len 400000\
  --max-num-seqs 6\
  --max-num-batched-tokens 4096\
  --long-prefill-token-threshold 1024\
  --scheduling-policy priority\
  --gpu-memory-utilization 0.65\
  --enable-auto-tool-choice\
  --tool-call-parser deepseek_v4\
  --reasoning-parser deepseek_v4\
  --speculative-config '{\"method\":\"dspark\",\"num_speculative_tokens\":5,\"draft_sample_method\":\"probabilistic\",\"num_speculative_tokens_per_batch_size\":[[1,1,5],[2,4,4],[5,6,3]]}'\
  --moe-backend flashinfer_b12x\
  --distributed-executor-backend mp\
  --distributed-timeout-seconds 300\
  --port 8001\
  --api-key \"${VLLM_API_KEY:?VLLM_API_KEY is not set}\"\
  --enable-flashinfer-autotune\
  --max-cudagraph-capture-size 64\
  --cudagraph-capture-sizes 1 2 4 8 16 24 32 36 40 48 56 64\
  --enable-prefix-caching\
  --enable-prompt-tokens-details\
  --generation-config vllm\
  --tensor-parallel-size 4 --nnodes 4 --node-rank 0\
  --master-addr ${MASTER_ADDR} --master-port ${MASTER_PORT}"
echo "[i] serve 命令: $SERVE_CMD"

ENV_ARGS=(
  -e 'CUDA_DEVICE_ORDER=PCI_BUS_ID'
  -e 'CUDA_VISIBLE_DEVICES=0'
  -e 'DG_JIT_NVCC_COMPILER=/tmp/env-e-build/nvcc_wrapper.py'
  -e 'DG_JIT_USE_NVRTC=0'
  -e 'DSPARK_SLOT_CLAMP=1'
  -e 'FLASHINFER_DISABLE_VERSION_CHECK=1'
  -e 'GLOO_SOCKET_IFNAME=enP7s7'
  -e 'HEADLESS='
  -e 'HF_HOME=/cache/huggingface'
  -e 'HF_HUB_OFFLINE=1'
  -e 'LANG=C.UTF-8'
  -e 'LC_ALL=C.UTF-8'
  -e 'LD_LIBRARY_PATH=/usr/local/lib/python3.12/dist-packages/nvidia/nccl/lib:/usr/lib/aarch64-linux-gnu'
  -e 'LD_PRELOAD=/opt/libncclpin.so /opt/nccl-ringonly/libnccl.so.2'
  -e "MASTER_ADDR=${MASTER_ADDR}"
  -e "MASTER_PORT=${MASTER_PORT}"
  -e 'NCCL_ALGO=RING'
  -e 'NCCL_CROSS_NIC=1'
  -e 'NCCL_DEBUG=INFO'
  -e 'NCCL_DEBUG_FILE=/var/log/vllm/nccl-%h.log'
  -e 'NCCL_IB_GID_INDEX=2'
  -e 'NCCL_IB_HCA=rocep1s0f0,rocep1s0f1,roceP2p1s0f0,roceP2p1s0f1'   # 4 twin 口全暴露
  -e 'NCCL_IB_TIMEOUT=1000'
  -e 'NCCL_IB_RETRY_CNT=7'
  -e 'NCCL_IB_TOS=46'
  -e 'NCCL_IGNORE_CPU_AFFINITY=1'
  -e 'NCCL_MIN_NCHANNELS=2'
  -e 'NCCL_SET_THREAD_NAME=1'
  -e 'NCCL_NET=IB'
  -e 'NCCL_IB_SUBNET_AWARE_ROUTING=1'
  -e 'NCCL_NET_PLUGIN=none'
  -e 'NCCL_IB_MERGE_NICS=0'
  -e 'NCCL_IB_PEER_HCA=1=rocep1s0f1,roceP2p1s0f1;3=rocep1s0f0,roceP2p1s0f0'
  -e 'NCCL_SOCKET_IFNAME=enP7s7'
  -e "NODE_RANK=${NODE_RANK}"
  -e 'NVIDIA_VISIBLE_DEVICES=all'
  -e 'PATH=/opt/venv/bin:/usr/local/nvidia/bin:/usr/local/cuda/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
  -e 'PIP_DISABLE_PIP_VERSION_CHECK=1'
  -e "PORT=${PORT}"
  -e 'PYTHONDONTWRITEBYTECODE=1'
  -e 'PYTHONUNBUFFERED=1'
  -e 'PYTORCH_CUDA_ALLOC_CONF=expandable_segments:True'
  -e 'SERVED_MODEL_NAME=deepseek-v4-flash-0731'
  -e 'TILELANG_CLEANUP_TEMP_FILES=1'
  -e 'TORCH_CUDA_ARCH_LIST=12.1a'
  -e 'VLLM_ALLOW_LONG_MAX_MODEL_LEN=1'
  -e 'VLLM_DISABLE_PYNCCL=1'
  -e 'VLLM_ENGINE_READY_TIMEOUT_S=600'
  -e "VLLM_HOST_IP=${MASTER_ADDR}"
  -e "VLLM_DP_MASTER_IP=${MASTER_ADDR}"
  -e 'VLLM_USE_B12X_MOE=1'
  -e 'VLLM_USE_BREAKABLE_CUDAGRAPH=1'
  -e 'VLLM_PREFIX_CACHE_RETENTION_INTERVAL=4096'
  -e 'VLLM_USE_FLASHINFER_SAMPLER=1'
  -e 'VLLM_DSPARK_LOCAL_ARGMAX=1'
  -e 'VLLM_TRITON_MLA_SPARSE=1'
)

if ! /opt/aicad-prod/scripts/check_vllm_script.sh "$0"; then
  echo "[i] 前置自检失败, 终止启动 (修复后重试)" >&2
  exit 1
fi
docker rm -f "$NAME" 2>/dev/null || true
mkdir -p ~/vllm-logs /tmp/vllm-envc-cache

BINDS=(
  -v /opt/aicad-prod/models/deepseek-v4-flash-0731:/models:ro
  -v /opt/aicad-prod/envs/nvcc_wrapper.py:/tmp/env-e-build/nvcc_wrapper.py:ro
  -v /opt/aicad-prod/envs/vllm-envc-cache:/cache/huggingface
  -v "$HOME/vllm-cache:/root/.cache/vllm:rw"
  -v "$HOME/tilelang-cache:/root/.tilelang/cache:rw"
  -v "$HOME/patch-v026/model_executor/kernels/mhc/tilelang.py:/usr/local/lib/python3.12/dist-packages/vllm/model_executor/kernels/mhc/tilelang.py:ro"
  -v /opt/aicad-prod/lib/libncclpin.so:/opt/libncclpin.so:ro
  -v /opt/nccl-ringonly:/opt/nccl-ringonly:ro
)

docker run -d --name "$NAME" \
  --restart no \
  --network host --ipc=host --privileged --gpus all \
  --cpuset-cpus=1-19 \
  --shm-size=64gb --ulimit memlock=-1 --ulimit stack=67108864 \
  --health-cmd "pgrep -f VLLM::EngineCore >/dev/null 2>&1 || exit 1" \
  --health-interval 30s --health-timeout 10s --health-retries 5 --health-start-period 900s \
  "${BINDS[@]}" \
  -v ~/vllm-logs:/var/log/vllm \
  "${ENV_ARGS[@]}" \
  --entrypoint /bin/bash \
  "$IMG" -lc "$SERVE_CMD"

echo "[i] 容器已启动: ${NAME}"
echo "[i] 等待就绪 (≤15min cold start): 轮询 docker logs 'Application startup complete'"
if [ "${NO_WAIT:-0}" = "1" ]; then echo "[i] NO_WAIT 模式: 容器已启动, 交回 monitor 跟随"; exit 0; fi
for i in $(seq 1 180); do
  if docker logs "$NAME" 2>&1 | grep -q "Application startup complete"; then
    echo "[ok] READY (${i}0s)"; exit 0
  fi
  sleep 10
done
echo "[warn] 未就绪（可能仍在加载权重）; 观察 docker logs ${NAME}" >&2
exit 1
