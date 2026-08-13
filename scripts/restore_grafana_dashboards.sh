#!/bin/bash
# 恢复 Grafana dashboard 配置（volume 误删/容器迁移后使用）
# 用法: bash restore_grafana_dashboards.sh [备份目录]
# DOCS: file:///opt/aicad-prod/docs/scripts/REFERENCE.md | file:///opt/aicad-prod/docs/ops/tools-index.md | file:///opt/aicad-prod/docs/ops/server-maintenance-handbook.md
BK=${1:-/opt/aicad-prod/backups/grafana-20260813}
CT=aicad-grafana-1
echo "[1/3] 恢复 dashboard JSON 到容器 volume..."
for f in vllm-realtime.json vllm-dspark-cluster.json aicad-dashboard.json; do
  if [ -f "$BK/$f" ]; then
    docker cp "$BK/$f" $CT:/var/lib/grafana/dashboards/$f && echo "  OK $f"
  else
    echo "  SKIP $f (备份缺失)"
  fi
done
echo "[2/3] 恢复 provisioning 配置 (aicad.yml -> 宿主机 bind 源)..."
if [ -f "$BK/aicad.yml" ]; then
  cp "$BK/aicad.yml" /opt/aicad/monitoring/grafana/provisioning/dashboards/aicad.yml && echo "  OK aicad.yml"
fi
echo "[3/3] 等待 provisioning 加载并健康检查..."
sleep 15
curl -s -o /dev/null -w "Grafana health HTTP=%{http_code}\n" -u admin:aicad_grafana_dev http://127.0.0.1:3000/api/health
curl -s -o /dev/null -w "dashboard HTTP=%{http_code}\n" -u admin:aicad_grafana_dev http://127.0.0.1:3000/api/dashboards/uid/vllm-realtime
echo "恢复完成"
