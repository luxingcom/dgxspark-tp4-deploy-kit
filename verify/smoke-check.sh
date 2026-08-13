#!/bin/bash
# =============================================================================
# smoke-check.sh — TP4 集群通用冒烟检查
# 用法：VLLM_API_KEY=<64hex> bash smoke-check.sh [head_ip] [model_name]
# 默认：head_ip=192.168.5.186  model_name=deepseek-v4-flash-0731
# 依赖：curl / jq（可选，无 jq 时退化为 grep）
# =============================================================================
set -uo pipefail

HEAD_IP="${1:-192.168.5.186}"
PORT="${PORT:-8001}"
MODEL="${2:-deepseek-v4-flash-0731}"
KEY="${VLLM_API_KEY:?请在调用前设置 VLLM_API_KEY 环境变量}"

BASE="http://${HEAD_IP}:${PORT}"
pass=0; fail=0
ok()   { echo "  [OK]   $1"; pass=$((pass+1)); }
bad()  { echo "  [FAIL] $1"; fail=$((fail+1)); }

echo "== TP4 冒烟检查  ${BASE}  model=${MODEL}"

# 1. 免鉴权 /health
code=$(curl -s -m5 -o /dev/null -w '%{http_code}' "${BASE}/health")
[ "$code" = "200" ] && ok "/health 200 (免鉴权)" || bad "/health 返回 ${code}"

# 2. 新 key /v1/models 200 + max_model_len
resp=$(curl -s -m10 -H "Authorization: Bearer ${KEY}" "${BASE}/v1/models")
ml=$(echo "$resp" | grep -o '"max_model_len":[0-9]*' | head -1)
if echo "$resp" | grep -q '"id"'; then ok "/v1/models 200 (新 key)"; else bad "/v1/models 未返回模型列表"; fi
echo "         ${ml:-max_model_len 缺失}"

# 3. 旧 key 应 401（旧 key 值请自行传入 OLD_KEY 环境变量）
if [ -n "${OLD_KEY:-}" ]; then
  code=$(curl -s -m10 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${OLD_KEY}" "${BASE}/v1/models")
  [ "$code" = "401" ] && ok "旧 key /v1/models 401" || bad "旧 key /v1/models 返回 ${code} (预期 401)"
else
  echo "  [skip] 未提供 OLD_KEY，跳过旧 key 失效验证"
fi

# 4. 最小推理冒烟
body="{\"model\":\"${MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with: ok\"}],\"max_tokens\":32}"
r=$(curl -s -m60 -H "Authorization: Bearer ${KEY}" -H "Content-Type: application/json" \
     -X POST "${BASE}/v1/chat/completions" -d "$body")
if echo "$r" | grep -q '"content"'; then
  c=$(echo "$r" | grep -o '"content":"[^"]*"' | head -1)
  ok "推理冒烟 200 ${c}"
else
  bad "推理冒烟无 content: $(echo "$r" | head -c 200)"
fi

echo "== 结果: ${pass} 通过, ${fail} 失败 =="
[ "$fail" = "0" ] && exit 0 || exit 1
