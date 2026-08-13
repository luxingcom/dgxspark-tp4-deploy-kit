#!/usr/bin/env bash
# =============================================================================
# dgxspark-cli.sh — DGX Spark 四机 TP4 部署发布包 · 统一命令行入口
# =============================================================================
# 目标：人类与 AI Agent 都能"一条命令上手"。
#   bash dgxspark-cli.sh <子命令> [选项]
#
# 子命令：help | status | check | install | start | stop | rollback | verify | package
#
# 设计约束（务必保持）：
#   * bash 3+ 兼容（不使用关联数组 / readarray / ${var//} / &> 等 bash 4 语法）
#   * 零密钥 / 零密码 / 零真实 IP 硬编码 —— 节点别名从 configs/hosts 解析
#   * ssh 一律 -o BatchMode=yes -o ConnectTimeout=8；sudo 写操作用 sudo -n 探测
#   * 关键写操作（install --apply / start / stop / rollback）默认 dry-run 打印命令，
#     显式加 --yes 才真正执行
#
# 节点环序纪律（仅主机别名，无 IP；实际 IP 见 configs/hosts，部署时按现场替换）：
#   head(rank0)   : dgxspark01
#   worker 启动序 : dgxspark02(rank1) → dgxspark04(rank2) → dgxspark03(rank3)
#   worker 停机序 : 启动逆序 03 → 04 → 02 → head 01
# =============================================================================
set -euo pipefail

# -----------------------------------------------------------------------------
# 常量（仅路径 / 别名 / 单元名，不含任何 IP、密钥、密码）
# -----------------------------------------------------------------------------
SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"
ROOT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
HOSTS_FILE="$ROOT_DIR/configs/hosts"
EXPECTED_MD5="$ROOT_DIR/verify/expected-md5s.txt"
SMOKE_CHECK="$ROOT_DIR/verify/smoke-check.sh"
SHIM_DEPLOY="$ROOT_DIR/scripts/shim-deploy.sh"

HEAD_UNIT="vllm-tp4-head.service"
WORKER_UNIT="vllm-tp4-worker.service"

HEAD_HOST="dgxspark01"
# 启动顺序（rank1→rank2→rank3），停机顺序为逆序
WORKER_START="dgxspark02 dgxspark04 dgxspark03"
WORKER_STOP="dgxspark03 dgxspark04 dgxspark02"

# 状态检查用的关键文件清单（相对 ROOT_DIR）
STATUS_DIRS="scripts lib nccl-ringonly systemd configs verify secrets docs"
STATUS_FILES="README.md LICENSE \
scripts/start_tp4_head.sh scripts/start_tp4_worker.sh scripts/start_tp4_cluster.sh \
scripts/monitor_tp4_head.sh scripts/monitor_tp4_worker.sh scripts/check_vllm_script.sh \
scripts/start_embed_8022.sh scripts/start_v026r_cluster.sh scripts/shim-deploy.sh \
systemd/vllm-tp4-head.service systemd/vllm-tp4-worker.service systemd/vllm-cluster.service \
configs/hosts configs/docker/daemon.json configs/sysctl/99-sec.conf configs/grub/90-isolcpus.cfg \
lib/libncclpin.so lib/ncclpin.c lib/README.md \
nccl-ringonly/libnccl.so.2.30.7 nccl-ringonly/BUILD.md \
verify/expected-md5s.txt verify/smoke-check.sh \
secrets/secrets-README.md"

# 全局状态
SUDO_AVAILABLE=0
NODES=()
RSSH_OUT=""
YES_MODE=0

# -----------------------------------------------------------------------------
# 通用输出辅助
# -----------------------------------------------------------------------------
say_ok()   { echo "  ✅ $*"; }
say_bad()  { echo "  ❌ $*"; }
say_warn() { echo "  ⚠️  $*"; }
say_info() { echo "  · $*"; }

# -----------------------------------------------------------------------------
# 前置自检：root / sudo 探测（仅提示，不硬阻断；写操作前另行校验）
# -----------------------------------------------------------------------------
require_root_or_sudo() {
  if [ "$(id -u 2>/dev/null || echo 1)" = "0" ]; then
    SUDO_AVAILABLE=1
    echo "[sudo] 当前用户为 root，可执行写操作"
  elif sudo -n true 2>/dev/null; then
    SUDO_AVAILABLE=1
    echo "[sudo] 本机免密 sudo 可用（sudo -n 探测通过）"
  else
    SUDO_AVAILABLE=0
    echo "[warn] 本机非 root 且 sudo -n 探测失败：写操作需交互输入 sudo 密码或切换 root"
  fi
  return 0
}

# 写操作前的硬校验：非 root 且无免密 sudo 时中止
require_write_capability() {
  if [ "$SUDO_AVAILABLE" != "1" ]; then
    echo "❌ 缺少写权限（非 root 且无免密 sudo）。请以 root 运行，或先配置 NOPASSWD（见 README §4.3）。" >&2
    exit 1
  fi
}

# 解析 --yes / --apply 等执行开关（仅识别 --yes）
parse_flags() {
  YES_MODE=0
  local a
  for a in "$@"; do
    case "$a" in
      --yes) YES_MODE=1 ;;
      --apply) : ;;  # 意图标记，真正执行仍以 --yes 为准
    esac
  done
}

# 从 configs/hosts 解析节点别名（仅主机名，无 IP），文件顺序即节点表顺序
load_nodes() {
  NODES=()
  local ip rest
  if [ -f "$HOSTS_FILE" ]; then
    while read -r ip rest; do
      case "$rest" in
        dgxspark*) NODES+=("$rest") ;;
      esac
    done < "$HOSTS_FILE"
  fi
  if [ "${#NODES[@]}" -eq 0 ]; then
    NODES=(dgxspark01 dgxspark02 dgxspark03 dgxspark04)
    say_warn "configs/hosts 未解析到 dgxspark* 别名，回退默认节点表"
  fi
}

# 只读远程执行：成功返回 0 且输出写入 $RSSH_OUT；失败返回 1
rssh() { # $1=host，其余为远程命令
  local host="$1"; shift
  if RSSH_OUT=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" "$@" 2>&1); then
    return 0
  fi
  return 1
}

# -----------------------------------------------------------------------------
# help
# -----------------------------------------------------------------------------
cmd_help() {
  cat <<'EOF'
================================================================================
 dgxspark-cli.sh — DGX Spark 四机 TP4 部署发布包 · 统一入口
================================================================================
用法：
  bash dgxspark-cli.sh <子命令> [选项]

子命令表：
  status        本地 kit 完整性自检（目录/关键文件/补丁库 MD5 比对），输出 ✅/❌
  check         对目标机只读巡检（容器/健康/MD5/PSR），绝不写服务器
  install       安装引导：打印 README 章节步骤清单 + 所需命令（默认 dry-run）
  start         启动纪律封装（head-first；默认 dry-run，--yes 才执行）
  stop          停机纪律封装（03→04→02→01；默认 dry-run，--yes 才执行）
  rollback      shim 回滚（透传 scripts/shim-deploy.sh rollback；--yes 执行）
  verify        冒烟检查（读 $VLLM_API_KEY）+ 打印验收三值对照表
  package       重新打包当前目录为 tar.gz（排除 .git/ 等）
  help          本帮助

常用示例：
  bash dgxspark-cli.sh status                      # 拉仓库后先自检完整性
  bash dgxspark-cli.sh check                       # 只读巡检 dgxspark01..04
  bash dgxspark-cli.sh check dgxspark02            # 只读巡检指定机
  bash dgxspark-cli.sh install                     # 打印安装步骤（不写任何东西）
  bash dgxspark-cli.sh start                       # 预览启动命令（dry-run）
  bash dgxspark-cli.sh start --yes                 # 实际执行 head-first 启动
  bash dgxspark-cli.sh stop                        # 预览停机命令（dry-run）
  bash dgxspark-cli.sh stop --yes                  # 实际执行 03→04→02→01 停机
  bash dgxspark-cli.sh rollback --yes              # shim 回滚到最近锚点
  VLLM_API_KEY=... bash dgxspark-cli.sh verify     # 200-token 冒烟 + 验收对照
  bash dgxspark-cli.sh package                     # 打包发布 tarball

快捷场景指引：
  1) 拿到新仓库先跑 status，确认补丁库 MD5 与 verify/expected-md5s.txt 一致
  2) 部署前跑 check，只读确认四机容器/健康/MD5/PSR 现状
  3) 按 install 打印的章节顺序逐章执行（README §2~§10），加 --yes 才落盘
  4) 启停严格守纪律：start=head-first；stop=worker(03→04→02)→head(01)
  5) 验收跑 verify，对照 prefill/decode/接受率 三值

安全铁律：
  * 本 CLI 零密钥/零密码/零真实 IP 硬编码；节点表来自 configs/hosts
  * 写操作默认 dry-run；仅 --yes 才执行（install/start/stop/rollback）
  * ssh 一律 BatchMode=yes + ConnectTimeout=8；远端 sudo 走 sudo -n（NOPASSWD）
================================================================================
EOF
}

# -----------------------------------------------------------------------------
# status — 本地 kit 完整性
# -----------------------------------------------------------------------------
cmd_status() {
  require_root_or_sudo
  echo "== 本地 kit 完整性检查"
  echo "   根目录: $ROOT_DIR"

  local bad=0
  local d
  echo "-- 目录结构 --"
  for d in $STATUS_DIRS; do
    if [ -d "$ROOT_DIR/$d" ]; then say_ok "目录 $d/"; else say_bad "目录缺失 $d/"; bad=1; fi
  done

  echo "-- 关键文件 --"
  local f
  for f in $STATUS_FILES; do
    if [ -f "$ROOT_DIR/$f" ]; then say_ok "$f"; else say_bad "缺失 $f"; bad=1; fi
  done

  echo "-- 补丁库 MD5 比对 (verify/expected-md5s.txt) --"
  if [ -f "$EXPECTED_MD5" ]; then
    if (cd "$ROOT_DIR" && md5sum -c "$EXPECTED_MD5" 2>&1); then
      say_ok "补丁库 MD5 与期望值一致"
    else
      say_bad "补丁库 MD5 存在不一致（见上）"
      bad=1
    fi
  else
    say_bad "缺失 $EXPECTED_MD5"
    bad=1
  fi

  echo ""
  if [ "$bad" = "0" ]; then
    echo "== ✅ kit 完整 =="
    return 0
  else
    echo "== ❌ kit 不完整（${bad} 类问题） =="
    return 1
  fi
}

# -----------------------------------------------------------------------------
# check — 目标机只读巡检
# -----------------------------------------------------------------------------
check_one() {
  local h="$1"
  echo ""
  echo "===== [$h] ====="

  # 1) 可达性
  if ! rssh "$h" "hostname"; then
    say_bad "不可达（ssh BatchMode 失败）：$(printf '%s' "$RSSH_OUT" | head -1)"
    return 1
  fi
  say_ok "可达：$RSSH_OUT"

  # 2) 容器状态（只读；docker 无权限时退 sudo -n）
  if rssh "$h" "docker ps --format '{{.Names}}|{{.Status}}' 2>/dev/null || sudo -n docker ps --format '{{.Names}}|{{.Status}}' 2>/dev/null || echo '(docker 不可用)'"; then
    say_info "容器状态："
    printf '%s\n' "$RSSH_OUT" | sed 's/^/        /'
  else
    say_bad "容器查询失败"
  fi

  # 3) 补丁库 MD5（只读）
  if rssh "$h" "md5sum /opt/nccl-ringonly/libnccl.so.2.30.7 /opt/aicad-prod/lib/libncclpin.so 2>/dev/null || echo MISSING"; then
    say_info "补丁库 MD5："
    printf '%s\n' "$RSSH_OUT" | sed 's/^/        /'
  fi

  # 4) PSR 抽检（只读）
  if rssh "$h" "ps -eLo pid,tid,psr,comm 2>/dev/null | grep -E 'NCCL|EngineC' | head -8 || echo '(无 NCCL/EngineCore 线程)'"; then
    say_info "PSR 抽检（期望 NCCL*→8-9、EngineCore→15-19）："
    printf '%s\n' "$RSSH_OUT" | sed 's/^/        /'
  fi

  # 5) /health（仅 head 有效，loopback 无 IP）
  if [ "$h" = "$HEAD_HOST" ]; then
    if rssh "$h" "curl -s -m5 -o /dev/null -w '%{http_code}' http://127.0.0.1:8001/health 2>/dev/null || echo 000"; then
      if [ "$RSSH_OUT" = "200" ]; then
        say_ok "/health = 200（免鉴权）"
      else
        say_bad "/health = $RSSH_OUT（期望 200）"
      fi
    fi
  fi
  return 0
}

cmd_check() {
  require_root_or_sudo

  if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    cat <<'EOF'
check — 对目标机做只读巡检（绝不写服务器）
用法：bash dgxspark-cli.sh check [<host_alias>...]
默认：configs/hosts 中的 dgxspark01..04
巡检项（全只读）：可达性 / 容器状态 / /health / 补丁库 MD5 / PSR 抽检
EOF
    return 0
  fi

  local hosts=()
  if [ $# -gt 0 ]; then
    hosts=("$@")
  else
    load_nodes
    hosts=("${NODES[@]}")
  fi

  echo "== 目标机只读巡检（${#hosts[@]} 台）"
  local h bad=0
  for h in "${hosts[@]}"; do
    check_one "$h" || bad=1
  done

  echo ""
  if [ "$bad" = "0" ]; then
    echo "== ✅ 巡检完成（无不可达主机） =="
  else
    echo "== ⚠️  存在不可达/异常主机，请检查 ssh 互信与主机名 =="
  fi
  return "$bad"
}

# -----------------------------------------------------------------------------
# install — 安装引导（默认 dry-run；--yes 才执行本机配置落盘）
# -----------------------------------------------------------------------------
print_install_plan() {
  load_nodes
  echo "== 节点表（来自 configs/hosts，按文件顺序） =="
  local n i=1
  for n in "${NODES[@]}"; do
    echo "  节点$i: $n"; i=$((i+1))
  done

  cat <<'EOF'
== 安装步骤清单（对应 README 章节，按顺序执行） ==
  §2  硬件接线         —— 环网 01-02-04-03 双链路接线，rank 对齐
  §3  系统基线         —— 时区/静态IP/isolcpus/MTU9000/QoS/iptables/rp_filter/禁WiFi
  §4  SSH 免密         —— ssh-keygen + ssh-copy-id + sudoers NOPASSWD
  §5  镜像与仓库       —— 02 建 registry + 四机 daemon.json + 镜像拉取入仓
  §6  补丁安装         —— 分发 libncclpin.so / libnccl.so.2.30.7（用 shim-deploy.sh）
  §7  systemd+secrets  —— openssl rand -hex 32 生成 key + 安装 unit 模板
  §8  NFS 权重         —— 01/02 导出、03/04 RoCE 只读挂载
  §9  启动编排         —— head-first（详见 start 子命令）
  §10 验证验收         —— /health + 冒烟 + 验收三值（详见 verify 子命令）

== 本机可自动落盘的 configs 步骤（--yes 才执行） ==
  1) sudo cp configs/docker/daemon.json    /etc/docker/daemon.json
  2) sudo cp configs/sysctl/99-sec.conf    /etc/sysctl.d/99-sec.conf
  3) sudo cp configs/grub/90-isolcpus.cfg  /etc/default/grub.d/90-isolcpus.cfg
  4) sudo cp configs/iptables/rules.v4     /etc/iptables/rules.v4
  5) 其余步骤（netplan / nfs / registry / unit / secrets / 免密）需按现场逐机执行，
     请严格参照 README 各章节命令；本 CLI 不自动跨机写盘。

提示：
  * 本 CLI 零密钥/零密码：密钥请用 openssl rand -hex 32 自行生成（README §7.1）
  * 跨机写操作一律人工 ssh 逐机执行，避免误操作
EOF
}

apply_local_install() {
  local step bad=0
  step="configs/docker/daemon.json → /etc/docker/daemon.json"
  if [ -f "$ROOT_DIR/configs/docker/daemon.json" ]; then
    if sudo -n mkdir -p /etc/docker && sudo -n cp "$ROOT_DIR/configs/docker/daemon.json" /etc/docker/daemon.json; then
      say_ok "$step"
    else say_bad "$step"; bad=1; fi
  else say_warn "跳过（源缺失）$step"; fi

  step="configs/sysctl/99-sec.conf → /etc/sysctl.d/99-sec.conf"
  if [ -f "$ROOT_DIR/configs/sysctl/99-sec.conf" ]; then
    if sudo -n cp "$ROOT_DIR/configs/sysctl/99-sec.conf" /etc/sysctl.d/99-sec.conf; then
      say_ok "$step"
    else say_bad "$step"; bad=1; fi
  else say_warn "跳过（源缺失）$step"; fi

  step="configs/grub/90-isolcpus.cfg → /etc/default/grub.d/90-isolcpus.cfg"
  if [ -f "$ROOT_DIR/configs/grub/90-isolcpus.cfg" ]; then
    if sudo -n mkdir -p /etc/default/grub.d && sudo -n cp "$ROOT_DIR/configs/grub/90-isolcpus.cfg" /etc/default/grub.d/90-isolcpus.cfg; then
      say_ok "$step"
    else say_bad "$step"; bad=1; fi
  else say_warn "跳过（源缺失）$step"; fi

  step="configs/iptables/rules.v4 → /etc/iptables/rules.v4"
  if [ -f "$ROOT_DIR/configs/iptables/rules.v4" ]; then
    if sudo -n mkdir -p /etc/iptables && sudo -n cp "$ROOT_DIR/configs/iptables/rules.v4" /etc/iptables/rules.v4; then
      say_ok "$step"
    else say_bad "$step"; bad=1; fi
  else say_warn "跳过（源缺失）$step"; fi

  if [ "$bad" = "0" ]; then
    echo "== ✅ 本机 configs 落盘完成（其余步骤请按 README 逐机执行） =="
  else
    echo "== ⚠️  部分步骤失败（详见上） =="
  fi
  return "$bad"
}

cmd_install() {
  require_root_or_sudo
  parse_flags "$@"

  if [ "$YES_MODE" = "1" ]; then
    require_write_capability
    print_install_plan
    echo ""
    echo "== 执行本机 configs 落盘（--yes） =="
    apply_local_install
  else
    echo "[dry-run] 以下为安装引导（未执行任何写操作）"
    print_install_plan
    echo ""
    echo "[提示] 确认执行本机 configs 落盘：bash dgxspark-cli.sh install --yes"
  fi
  return 0
}

# -----------------------------------------------------------------------------
# start / stop — 启停纪律封装
# -----------------------------------------------------------------------------
cmd_start() {
  require_root_or_sudo
  parse_flags "$@"

  echo "== 启动纪律（head-first） =="
  echo "  顺序：$HEAD_HOST(head) → $WORKER_START(worker rank1→2→3)"
  echo ""

  local unit host
  unit="$HEAD_UNIT"; host="$HEAD_HOST"
  echo "  将执行：ssh $host 'sudo -n systemctl start $unit'"
  for host in $WORKER_START; do
    echo "  将执行：ssh $host 'sudo -n systemctl start $WORKER_UNIT'"
  done

  if [ "$YES_MODE" != "1" ]; then
    echo ""
    echo "[dry-run] 未执行。确认执行请加 --yes。"
    return 0
  fi

  require_write_capability
  echo ""
  echo "== 执行启动 =="
  local ok=1
  if ssh -o BatchMode=yes -o ConnectTimeout=8 "$HEAD_HOST" "sudo -n systemctl start $HEAD_UNIT"; then
    say_ok "$HEAD_HOST start $HEAD_UNIT"
  else ok=0; say_bad "$HEAD_HOST start $HEAD_UNIT"; fi
  for host in $WORKER_START; do
    if ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" "sudo -n systemctl start $WORKER_UNIT"; then
      say_ok "$host start $WORKER_UNIT"
    else ok=0; say_bad "$host start $WORKER_UNIT"; fi
  done

  if [ "$ok" = "1" ]; then echo "== ✅ 启动完成（head-first） =="; else echo "== ⚠️  部分启动失败 =="; return 1; fi
  return 0
}

cmd_stop() {
  require_root_or_sudo
  parse_flags "$@"

  echo "== 停机纪律（worker 03→04→02 → head 01） =="
  echo "  顺序：$WORKER_STOP(worker) → $HEAD_HOST(head)"
  echo ""

  local host
  for host in $WORKER_STOP; do
    echo "  将执行：ssh $host 'sudo -n systemctl stop $WORKER_UNIT'"
  done
  echo "  将执行：ssh $HEAD_HOST 'sudo -n systemctl stop $HEAD_UNIT'"

  if [ "$YES_MODE" != "1" ]; then
    echo ""
    echo "[dry-run] 未执行。确认执行请加 --yes。"
    return 0
  fi

  require_write_capability
  echo ""
  echo "== 执行停机 =="
  local ok=1
  for host in $WORKER_STOP; do
    if ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" "sudo -n systemctl stop $WORKER_UNIT"; then
      say_ok "$host stop $WORKER_UNIT"
    else ok=0; say_bad "$host stop $WORKER_UNIT"; fi
  done
  if ssh -o BatchMode=yes -o ConnectTimeout=8 "$HEAD_HOST" "sudo -n systemctl stop $HEAD_UNIT"; then
    say_ok "$HEAD_HOST stop $HEAD_UNIT"
  else ok=0; say_bad "$HEAD_HOST stop $HEAD_UNIT"; fi

  if [ "$ok" = "1" ]; then echo "== ✅ 停机完成（03→04→02→01） =="; else echo "== ⚠️  部分停机失败 =="; return 1; fi
  return 0
}

# -----------------------------------------------------------------------------
# rollback — shim 回滚（透传 shim-deploy.sh rollback）
# -----------------------------------------------------------------------------
cmd_rollback() {
  require_root_or_sudo
  parse_flags "$@"

  echo "== shim 回滚（透传 scripts/shim-deploy.sh rollback） =="
  echo "  将执行：bash $SHIM_DEPLOY rollback"

  if [ "$YES_MODE" != "1" ]; then
    echo ""
    echo "[dry-run] 未执行。回滚会对四机执行 sudo -n 写操作，确认请加 --yes。"
    return 0
  fi

  require_write_capability
  echo ""
  bash "$SHIM_DEPLOY" rollback
}

# -----------------------------------------------------------------------------
# verify — 冒烟 + 验收三值
# -----------------------------------------------------------------------------
cmd_verify() {
  require_root_or_sudo

  if [ -z "${VLLM_API_KEY:-}" ]; then
    echo "❌ 未设置 VLLM_API_KEY 环境变量。"
    echo "   设置方式：export VLLM_API_KEY=\$(sudo grep VLLM_API_KEY /opt/aicad-prod/secrets/vllm.env | cut -d= -f2)"
    return 2
  fi

  local head="${1:-}"
  echo "== 冒烟检查（verify/smoke-check.sh） =="
  if [ -n "$head" ]; then
    bash "$SMOKE_CHECK" "$head"
  else
    bash "$SMOKE_CHECK"
  fi

  echo ""
  echo "== 验收三值对照表（131072 档 c1，对标 TP4FINAL） =="
  cat <<'EOF'
  +------------------------+-----------------------------+
  | 指标                    | 验收值                      |
  +------------------------+-----------------------------+
  | prefill                | ≥ 2000 tok/s                |
  | decode                 | ≥ 100 tok/s (coding/json)   |
  | 投机接受率              | ≥ 0.75                      |
  +------------------------+-----------------------------+
EOF
  return 0
}

# -----------------------------------------------------------------------------
# package — 重新打包（排除 .git/ 等）
# -----------------------------------------------------------------------------
cmd_package() {
  require_root_or_sudo

  local ts out parent base
  ts=$(date +%Y%m%d-%H%M%S)
  parent="$(dirname "$ROOT_DIR")"
  base="$(basename "$ROOT_DIR")"
  # 产物写到被归档目录之外（父目录），避免 tar 边读边写自身导致 "file changed as we read it"
  out="$parent/dgxspark-tp4-deploy-kit-${ts}.tar.gz"

  echo "== 打包 $base → $out（排除 .git/、*.tar.gz、_verify_extract/、.env） =="
  tar -czf "$out" -C "$parent" \
    --exclude='.git' \
    --exclude='*.tar.gz' \
    --exclude='_verify_extract' \
    --exclude='.env' \
    "$base"

  if [ -f "$out" ]; then
    say_ok "已生成 $out"
    du -sh "$out" 2>/dev/null || ls -lh "$out"
    return 0
  fi
  say_bad "打包失败"
  return 1
}

# -----------------------------------------------------------------------------
# 主分发
# -----------------------------------------------------------------------------
main() {
  local sub="${1:-}"
  if [ $# -gt 0 ]; then shift; fi

  case "$sub" in
    help|-h|--help|"")
      cmd_help
      ;;
    status)
      cmd_status
      ;;
    check)
      cmd_check "$@"
      ;;
    install)
      cmd_install "$@"
      ;;
    start)
      cmd_start "$@"
      ;;
    stop)
      cmd_stop "$@"
      ;;
    rollback)
      cmd_rollback "$@"
      ;;
    verify)
      cmd_verify "$@"
      ;;
    package)
      cmd_package
      ;;
    *)
      echo "❌ 未知子命令：$sub" >&2
      echo ""
      cmd_help
      exit 2
      ;;
  esac
}

main "$@"
