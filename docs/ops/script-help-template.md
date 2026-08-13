# 生产脚本帮助头方案（Script Help Header Standard）v1.5-R11

**日期**：2026-08-12（R11 修订）
**维护**：Docu（tech-writer）｜**脚本落地**：Rex（sre-engineer）协调
**范围**：`/opt/aicad-prod/scripts/` 生产脚本 + `/usr/local/sbin/` 工具脚本
**目标**：①任何不熟悉项目的人员接手第一时间可自解释；②帮助头内容**可被脚本/文档调用**（grep 锚点约定）；③`-h/--help` 输出结构化帮助；④**任何脚本可被查文档**——`# DOCS:` 指向 `/opt/aicad-prod/docs/`（权威索引 `scripts/REFERENCE.md`）。
**R11 变更**：KEY_PARAMS 更新为 seqs=6/util 0.65/capture 64；DOCS 引用改为绝对路径（`file:///opt/aicad-prod/docs/...`）。

---

## 1. 帮助头统一标准

所有生产脚本在 `#!/bin/bash` 后、业务逻辑前，嵌入以下固定格式注释块（**字段名保持中英锚点，便于 grep**）：

```bash
# =============================================================
# SCRIPT: start_tp4_head.sh            # 脚本名（与文件名一致）
# VERSION: v4-400k-r11                 # 版本标签（.bak-* 演化后缀）
# USAGE: bash start_tp4_head.sh [NODE_RANK=0] [NO_WAIT=1]     # 直接可抄用法
# ROLE: head(rank0)                    # 角色归属
# HOST: dgxspark01                     # 允许运行的主机（hostname 白名单）
# HELP: bash <script> -h               # 输出结构化帮助
# DOCS: file:///opt/aicad-prod/docs/scripts/REFERENCE.md
# DOCS: file:///opt/aicad-prod/docs/ops/server-maintenance-handbook.md | file:///opt/aicad-prod/docs/ops/ops-discipline-quickref.md
# ENV:  MASTER_ADDR=192.168.5.186  MASTER_PORT=25999  PORT=8001
#       NODE_RANK（worker 必填） VLLM_HOST_IP（worker 必填）
#       NO_WAIT=1（跳过就绪轮询，供 systemd monitor 调用）
#       NCCL_IB_HCA / NCCL_IB_PEER_HCA（补丁库参数，勿改）
# KEY_PARAMS: --max-model-len 400000 --max-num-seqs 6
#       --gpu-memory-utilization 0.65 --max-cudagraph-capture-size 64
#       --cudagraph-capture-sizes 1 2 4 8 16 24 32 36 40 48 56 64 (fix72)
#       --kv-cache-dtype nvfp4_ds_mla --enable-prefix-caching
#       LD_PRELOAD=/opt/libncclpin.so /opt/nccl-ringonly/libnccl.so.2
#       PSR: NCCL/pt_nccl→8-9  EngineCore→15-19 (isolcpus=8-9)
# EXITCODES: 0=成功 1=业务失败(挂载/GPU/参数) 2=用法错误 130=被 signal
# FAIL_MODE: 见 ops/ops-discipline-quickref.md §4 错误码表
# CHANGE: 修改须 Rex 验证 + check_vllm_script.sh 通过 + .bak-<tag> 留档 + 更新 REFERENCE.md
# =============================================================
```

## 2. `-h/--help` 运行时输出模板

脚本内实现（放在参数解析处）：

```bash
usage() {
  cat <<'EOF'
用法: bash start_tp4_head.sh [选项]
选项:
  -h, --help   显示本帮助
环境变量(关键):
  NODE_RANK    rank 号(worker 必填: 1/2/3); head 固定 0
  VLLM_HOST_IP worker 本机管理 IP(02=.187 04=.189 03=.188)
  NO_WAIT=1    跳过就绪轮询(仅 systemd monitor 内部调用)
启停纪律: worker→head 停; head-first 启; 防自愈停法见速查
错误码: 0=成功 1=业务失败 2=用法错误 130=被signal
详细: 参考 ops/ops-discipline-quickref.md
EOF
  exit 0
}
[ "$1" = "-h" ] || [ "$1" = "--help" ] && usage
```

> 约定：所有脚本统一支持 `-h/--help`；`check_vllm_script.sh` 保持 `exit 2=用法错误` 兼容；monitor_*.sh **不加 `-h` 分支**（systemd 调用），仅头部 DOCS 引用。

## 3. 落地清单（Rex 执行，按优先级）

| 脚本 | 改动 | 验证方式 |
|---|---|---|
| `start_tp4_head.sh` / `start_tp4_worker.sh` / `start_tp4_cluster.sh` | 加帮助头（含 DOCS 引用）+ `-h` | `check_vllm_script.sh` 通过 + 冒烟 8001=200 |
| `monitor_tp4_head.sh` / `monitor_tp4_worker.sh` | 加帮助头（勿加 `-h` 分支，systemd 调用） | `bash -n` + systemd 重启一次 |
| `check_vllm_script.sh` | ✅ 已完成（8/12 14:48）：关键参数已为 `400000` + `VLLM_USE_BREAKABLE_CUDAGRAPH=1`；仅需在头部加 DOCS 块 | 对 start_tp4_head.sh 跑一遍 |
| `start_embed_8022.sh` | 加帮助头 | bash -n + embed 冒烟 |
| `/usr/local/sbin/mlnx-qos-setup.sh`、`iptables-save-custom.sh` | 加帮助头（注释即可） | bash -n |
| 02 `bind_irq_forward.sh` | 补帮助头（当前裸脚本） | bash -n |

## 4. 被脚本/文档调用的锚点约定

- 帮助头内 `# SCRIPT:` / `# USAGE:` / `# ENV:` / `# EXITCODES:` / `# DOCS:` 为**可 grep 锚点**（`grep '^# DOCS:' script.sh`）。
- tools-index、维护手册与 `scripts/REFERENCE.md` 按锚点自动提取 USAGE/EXITCODES/DOCS 生成速查，防文档与脚本漂移。
- 帮助头必须引用 `ops/ops-discipline-quickref.md`（错误码→响应动作唯一权威）+ `scripts/REFERENCE.md`（脚本↔文档索引），正文不重复维护动作。
