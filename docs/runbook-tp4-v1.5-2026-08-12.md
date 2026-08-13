# Runbook：TP4 v1.5（R11 修复增量）2026-08-12

**版本**：v1.5-R11｜**维护**：Docu｜**前置**：先读 `README.md` + `ops/ops-discipline-quickref.md`
**关系**：本文为 `runbook-tp4-append-2026-08-12.md`（§A-D，TP4 上线基线）之后的 **R11 修复增量**；与旧 runbook 合并时以本文覆盖旧 §2/§4 中"隔离核 1-4/seqs=12/StartLimit 600/8"等过期值。

---

## §A. R11 修复内容（8/12 落地，四机重启验证 7 项全过）

### A.1 修复清单
| # | 修复 | 变更 | 落地证据 |
|---|---|---|---|
| 1 | **worker 就绪门禁** | worker monitor 等 head TCPStore:25999 就绪后再启容器，避免冷启动抢跑 | runbook append §A.5 |
| 2 | **monitor 退避** | systemd StartLimit **1800s/20 次**（原 600/8），防崩溃循环误入 failed | `vllm-tp4-*.service` 实测 |
| 3 | **head 快速失败 + worker 120s** | head 起容器后限时等待就绪，超时退出交 systemd；worker 容器缺失且集群成形才触发 head 全链重建 | monitor 脚本实测 |
| 4 | **NFS 启动竞态修复** | 03/04 改**本地 serving**（`.local-backup`），消除 NFS 挂载竞态；NFS 集中化恢复中 | fv ⑥ `readlink` 实测 |
| 5 | **互杀守卫** | worker 仅在 **head API 健康且集群已成形（rank 全连 TCPStore）但本 rank 缺失** 时才 `rm rank0` 触发全链重建；**冷启动未成形不动 head** | `monitor_tp4_worker.sh` 注释实测 |
| 6 | **shim v8** | `libncclpin.so` v6→v7→**v8**：NCCL/PT 线程绑 **8-9**（isolcpus=8-9），EngineCore 15-19 | PSR 实测 aff=8-9 / 15-19 |
| 7 | **fix72 capture** | `--max-cudagraph-capture-size 64` + sizes 1..64（原 80/1..80） | head 日志 serve 命令实测 |
| 8 | **seqs=6 / util 0.65** | `--max-num-seqs 12→6`、`--gpu-memory-utilization 0.60→0.65` | head 日志实测 |

### A.2 验证 7 项（final_verify.sh，8/12 23:41）
① isolcpus=8-9 四机 + nproc=18 ✅ ② head/worker 服务 active（互斥各 1）✅ ③ vllm-tp4-rank0~3 全 Up(healthy)、8001=200 ✅ ④ PSR：EngineCore aff=15-19、NCCL Progress/pt_nccl_*/pt_tcpstore aff=8-9 ✅ ⑤ 互杀 HEAD_KILL=0（02/03/04，当前 boot）✅ ⑥ 03/04 本地 serving OK（.local-backup）✅ ⑦ chat 冒烟 `"OK"` ✅

### A.3 重启恢复流程（R11 增量）
- 开机顺序 01→02→03→04；systemd 已 enable，正常重启**勿手动启**（head monitor 链式自愈）。
- 重启后复核：`isolcpus=8-9` / MTU 9000 / GID=2 / `/opt/nccl-ringonly` md5 `b7784b49885659c27765e648884e4edd` / shim v8 md5（01=`06069400...` 对应脚本）→ 8001=200 即就绪。
- 故障定位沿用 runbook append §A.7 故障表 + quickref §4。

## §B. 512-131072 测试配置基线（TP4S，Tessa 全矩阵）

### B.1 矩阵规格（45 组合，seqs=6 生产配置）
- ctx ∈ {512, 2048, 8192, 32768, 131072} × task ∈ {coding, json, prose} × conc ∈ {1, 3, 5}
- rounds：小档（512/2048/8192）=3、大档（32768/131072）=2
- 执行器：`_tessa_tp4_bench/tp4s_matrix_run.py`（endpoint 8001/v1，uuid 随机前缀防 prefix 命中，投机指标 /metrics 差分）
- 输出：`_tessa_tp4_bench/TP4S/`

### B.2 基线口径（提交验收时引用）
- 主指标：p50×conc（prefill / decode / TTFT / TPOT / TPS）；峰值取 max；禁用 agg_*。
- 早期抽测（conc=1）：decode 100-122 tok/s（coding/json 档）、TTFT 512=0.3s / 131072=56.9s、spec accept≈0.75-0.86、prefix hit=0（预期）。
- 结果回填由 Tessa 完成（任务 #14/15）；本文仅固化**口径与基线规格**。

## §C. NFS 集中化恢复流程（进行中）

1. **当前态**：01/02 本地模型（NFS 导出源保留）；03/04 走本地 `.local-backup`；`mount | grep nfs` 无业务 NFS 挂载。
2. **恢复目标**：01 主源 export → 03 挂 10.100.140.1；02 备源 → 04 挂 10.20.0.9（原双源拓扑，见 fault-tolerance.md §2）。
3. **恢复步骤（窗口执行）**：
   - 01/02 确认 exportfs 在位（`exportfs -v`）→ 03/04 `mount -a` 后 `mount | grep nfs4` 复核。
   - 软链检查：03/04 `/opt/aicad-prod/models/deepseek-v4-flash-0731` → `/data/models/...`（挂载版），`.local-backup` 保留作兜底。
   - 启动验证走 §A.3；**恢复后须更新 server-maintenance-handbook.md §1/§4**（NFS 双源状态）。
4. **回退**：若恢复后出现启动竞态 → 软链改回 `.local-backup` 重走 §A.3（即 R11 修复态）。

## §D. 遗留跟踪（P2）
双口 v3 补丁（预期 25GB/s，停线窗口）｜异常点复测（16384/coding/c1 等）｜mft/mlxlink FEC 基线｜QoS 持久化｜NFS 集中化恢复落地与文档回填。
