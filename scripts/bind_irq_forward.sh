#!/bin/bash
# =============================================================
# SCRIPT: bind_irq_forward.sh
# VERSION: legacy-20260809
# USAGE: bash bind_irq_forward.sh
# ROLE: worker(02) 转发路径 mlx5 中断绑定（隔离核 18/19）
# HOST: dgxspark02
# ENV:  无
# DOCS: ops/server-maintenance-handbook.md | ops/ops-discipline-quickref.md
# NOTE: 遗留脚本 —— 已由 /usr/local/sbin/mlx-irq-pin.sh + mlx-irq-pin.service
#       取代（CPU 5-9 cluster0 方案，系统已启用），本脚本仅保留备查，勿再部署。
# EXITCODES: 0=成功（ok/fail 明细见输出）
# CHANGE: 修改须 Rex 验证 + bash -n + .bak-<tag> 留档
# =============================================================
# DGX 转发节点（02）：mlx5 中断绑定隔离核 18/19，持久化转发路径
# 由 systemd mlx5-irq-affinity.service 开机执行（注：现行服务名为 mlx-irq-pin.service）
MASK_A=0x40000   # cpu18
MASK_B=0x80000   # cpu19
ok=0; fail=0; i=0
for irq in $(grep "mlx5_comp" /proc/interrupts | awk -F: "{print \$1}" | sort -n); do
  M=$MASK_A; [ $((i % 2)) -eq 1 ] && M=$MASK_B
  if echo $M > /proc/irq/$irq/smp_affinity 2>/dev/null; then ok=$((ok+1)); else fail=$((fail+1)); fi
  i=$((i+1))
done
# ksoftirqd 优先级（转发路径软中断实时化）
for k in /proc/$(ls /proc | grep -E "^[0-9]+$" | while read p; do grep -q ksoftirqd /proc/$p/comm 2>/dev/null && echo $p; done | head -2); do :; done
echo "IRQ 绑定完成: ok=$ok fail=$fail (总$i)"
