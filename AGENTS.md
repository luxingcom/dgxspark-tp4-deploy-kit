# AGENTS.md — 面向 AI Agent 的自描述文件

> 本文档按 AGENTS.md 约定编写，供拉取本仓库的 AI Agent 自动读取，以便快速理解项目并正确执行部署任务。
> 目标读者：① AI Agent（自动告知）② 需要快速上手的部署工程师。

---

## 1. 项目是什么

本仓库是一套面向 **4 台 NVIDIA DGX Spark（GB10，UMA 121.6GiB，20 核异构）** 的 **环网 TP4（Tensor Parallel=4）vLLM 推理部署套件**：将 4 台机器通过纯环网（每边双链路 RoCE，MTU 9000）连接，组成 TP4 推理集群，head（rank0）跑单实例 vLLM 对外暴露 `:8001`，litellm 网关统一入口，03/04 附加 embed 服务，02 内建镜像 registry 与监控。

仓库为**纯文档与脚本**：不含任何真实密钥、不含模型权重、不含 SSH 免密配置。

**给 Agent 的一句话使命**：帮助用户把这套环境部署到 4 台 DGX Spark 上，并正确验证、排障、回滚。

---

## 2. 快速上手（Agent 视角）

拉取本仓库后，按以下顺序建立认知：

1. **先看全局**：`ls` 仓库根目录，读本文件（AGENTS.md）与 `README.md`。
2. **CLI 入口**：`bash dgxspark-cli.sh help`（根目录，由本套件提供）——列出全部子命令，是执行部署任务的主入口。
3. **部署核心路径**：`README.md` 第 2–10 章（接线 → 系统基线 → SSH → 镜像仓库 → 补丁 → systemd/secrets → NFS → 启动编排 → 验证）。
4. **权威细节**：`docs/tp4-service-deployment-guide-2026-08-13.md`（部署指南，v1.1）为技术事实权威源；运维/回滚见 `docs/runbook-tp4-v1.5-2026-08-12.md` 与 `docs/rollback-anchors-2026-08-12.md`。

**CLI 子命令一览**（根目录 `dgxspark-cli.sh`，具体实现以该脚本 `help` 输出为准）：

| 子命令 | 作用 |
|---|---|
| `status` | 查看四机服务/容器/补丁状态 |
| `check` | 前置自检（脚本、挂载、补丁 MD5 等） |
| `install` | 安装补丁库与 systemd 单元 |
| `start` | head-first 启动 TP4 集群 |
| `stop` | 按纪律停机（worker → head） |
| `rollback` | 回滚补丁到最近锚点 |
| `verify` | 验收校验（MD5 + 冒烟） |

> 若 `dgxspark-cli.sh` 尚未生成或与上述不符，请以仓库实际脚本为准（`scripts/` 下为底层实现，CLI 是其封装）。

---

## 3. 目录地图

| 路径 | 说明 |
|---|---|
| `README.md` | 主文档，第 2–10 章为部署主线，第 11 章为 14 条故障排查表，第 12 章安全清单 |
| `AGENTS.md` | 本文档（Agent 自描述） |
| `dgxspark-cli.sh` | 部署主入口 CLI（status/check/install/start/stop/rollback/verify） |
| `docs/` | 技术事实权威源：`tp4-service-deployment-guide`（部署指南）、`runbook`（运维）、`rollback-anchors`（回滚锚点） |
| `scripts/` | 编排/启动/监控/部署脚本（消毒版，无密码明文） |
| `lib/` | NCCL 线程绑定 shim：`libncclpin.so`（v8 预构建）+ `ncclpin.c`（v3 参考源码）+ `README.md`（版本差异） |
| `nccl-ringonly/` | NCCL ring-only 补丁库：`libnccl.so.2.30.7`（v3 双口预构建）+ `src/`（补丁源码）+ `nccl-ringonly-v2.30.7-patch.diff` |
| `systemd/` | systemd 单元模板（head/worker，含 `EnvironmentFile` 行） |
| `configs/` | 系统/网络/监控/registry/litellm 配置示例（含默认 IP，需按现场替换） |
| `secrets/` | 密钥自建命令模板（目录本身为空，`secrets-README.md` 指导生成） |
| `verify/` | 校验与冒烟：`expected-md5s.txt`、`smoke-check.sh` |
| `LICENSE` / `NOTICE` / `THIRD_PARTY_LICENSES/` | 开源合规文件（Apache-2.0 主许可 + 第三方归属 + 各上游许可证全文） |

**`scripts/` 关键脚本速览**（按作用分组）：

| 脚本 | 作用 |
|---|---|
| `start_tp4_head.sh` | head(rank0=01) 启动，注入 `LD_PRELOAD` 与 `--api-key` |
| `start_tp4_worker.sh` | worker(rank1/2/3) 启动，`NODE_RANK` 由编排传入 |
| `start_tp4_cluster.sh` | TP4 编排（head-first 幂等，含 GPU-gate / 对端门禁） |
| `monitor_tp4_head.sh` / `monitor_tp4_worker.sh` | 自愈 monitor（worker 含互杀守卫） |
| `check_vllm_script.sh` | vLLM 参数完整性自检 |
| `shim-deploy.sh` | 补丁分发/校验/回滚（无密码，`ssh sudo -n`） |
| `start_embed_8022.sh` | embed 服务启动（03/04 主） |
| `start_v026r_cluster.sh` | TP2 降级入口（回滚锚点） |

---

## 4. 关键事实与铁律（Agent 必须知道）

以下为部署的**不变量**，Agent 在执行任何部署/排障任务前必须内化：

1. **环序 rank 映射**：`01(0) → 02(1) → 04(2) → 03(3) → 01`。注意 **04 是 rank2、03 是 rank3**（非常见直觉顺序）。rank 由 `start_tp4_worker.sh` 内 `docker -e NODE_RANK` 传入，错位会导致 TP4 无法组网。
2. **MTU 9000（jumbo）**：RoCE 接口与排障口径一律按 jumbo，勿按 1500 推演。
3. **每机 2 OSFP = 4 逻辑口全配 IP**：四段环网每边双链路，四个逻辑口全部配置 IP，缺一口即断环。
4. **启停纪律**：启动 **head-first**（01 先启，再 02→04→03 按 rank 顺序）；停机 **worker 03→04→02 → head 01**。禁止 worker 先启 / 单边重建。
5. **API key 注入**：经 `/opt/aicad-prod/secrets/vllm.env` 注入，脚本内以 `${VLLM_API_KEY:?VLLM_API_KEY is not set}` fail-fast 引用，**绝不写死在脚本/unit**。
6. **补丁 MD5**：NCCL ring-only 库 `b7784b49885659c27765e648884e4edd`；shim `ce43c688c5164ac7efd5105c94fdab77`（见 `verify/expected-md5s.txt`）。
7. **权重不在仓库内**：模型权重（如 `deepseek-v4-flash-0731`）由部署者自备，经 01/02 NFS 导出、03/04 只读挂载；本仓库只交付编排与补丁，不交付权重。
8. **rank 环序 vs 管理网 IP**：01=192.168.5.186、02=.187、04=.189、03=.188（rank 与 IP 末位不是顺序对应）。

**关键运行参数（R11 基线，来自启动脚本头注释）**：
- `--max-num-seqs 6`、`--gpu-memory-utilization 0.65`、`--max-model-len 400000`、`--max-cudagraph-capture-size 64`
- 绑核口径（shim v8）：`NCCL* → CPU 8-9`（isolcpus 隔离核）、`EngineCore → CPU 15-19`；`LD_PRELOAD=/opt/libncclpin.so /opt/nccl-ringonly/libnccl.so.2`
- 控制面：`MASTER_ADDR=192.168.5.186`、`MASTER_PORT=25999`（TCPStore 门禁）；RoCE `GID_INDEX=2`

---

## 5. Agent 行为守则

执行任务时，Agent 必须遵守：

- **零凭据入库**：不得向仓库提交任何密钥/密码（SSH 私钥、sudo 密码、`VLLM_API_KEY`、`LITELLM_MASTER_KEY`、任何 `.env` 现成值）。
- **不含模型文件**：不得把模型权重/checkpoint 纳入仓库。
- **改脚本先校验**：修改任何 `.sh` 须先 `bash -n <file>` 语法通过，再留 `.bak-<tag>` 留档（沿用脚本头 `CHANGE:` 约定）。
- **重启需维护窗口**：涉及服务重启，必须先 `systemctl stop` 相关单元并确认 monitor 退出（`pgrep -af monitor_tp4` 无输出）、清理容器残留，再操作；遵守启停纪律（§4 第 4 条）。
- **保留上游许可**：引用上游开源（尤其 `nccl-ringonly/src/` 的 NVIDIA NCCL 版权头）时，必须保留其原始许可证头与归属声明；分发/重建时随包附带对应 LICENSE/NOTICE。

---

## 6. 常见任务映射（用户请求 → 怎么做）

| 用户请求 | Agent 应执行的路径 |
|---|---|
| "部署到新服务器 / 从零部署" | 按 `README.md` 第 2–9 章顺序执行（接线→基线→SSH→镜像→补丁→systemd/secrets→NFS→启动）；或调用 `dgxspark-cli.sh install` + `start` |
| "验证环境 / 检查部署结果" | `bash dgxspark-cli.sh verify`，并核对 `verify/expected-md5s.txt`（`md5sum -c`）+ `verify/smoke-check.sh` 200-token 冒烟 |
| "回滚补丁 / 恢复上一版本" | `scripts/shim-deploy.sh rollback`（或 `dgxspark-cli.sh rollback`）恢复到最近锚点 |
| "启动/停止集群" | `dgxspark-cli.sh start`（head-first）/ `dgxspark-cli.sh stop`（worker 03→04→02→head） |
| "排障 / 起不来 / 报错" | 先查 `README.md` 第 11 章 14 条故障排查表，再查 `docs/runbook-tp4-v1.5-2026-08-12.md` |
| "查看当前状态" | `dgxspark-cli.sh status`（四机容器/补丁/服务状态） |

**排障速查（节选自 README 第 11 章，完整 14 条见该章）**：

| 现象 | 快速定位 |
|---|---|
| `ibv_modify_qp 110` | ring-only 补丁未生效/rank 错位，核对 `NCCL_IB_PEER_HCA` 表与环拓扑 |
| 单口 4.4GB/s 上不去 | v3 双 dev `channelId%2` 未启用，核对补丁 banner |
| `No available memory for cache blocks` | util 低于地板，提高到 0.65 |
| 重启后 worker failed | NFS 挂载失败 + 秒退烧限流，查 fstab RoCE 源 |
| 冷启动互杀循环 | 互杀守卫 + 门禁，集群成形才触发 |
| `curl /v1/models` 401 | 未带 `Authorization: Bearer $VLLM_API_KEY`（`/health` 免鉴权） |

---

## 7. 环境变量与密钥

**本仓库零凭据**，所有密钥由部署者在目标环境自行生成。

- **VLLM_API_KEY**（vLLM 上游鉴权，四机一致）：
  ```bash
  NEW_KEY=$(openssl rand -hex 32)
  echo "VLLM_API_KEY=${NEW_KEY}" | sudo tee /opt/aicad-prod/secrets/vllm.env >/dev/null
  sudo chmod 600 /opt/aicad-prod/secrets/vllm.env
  sudo chown root:root /opt/aicad-prod/secrets/vllm.env
  ```
  存放位置 `/opt/aicad-prod/secrets/vllm.env`，权限 **600 root:root**，**绝不入库**。
- **注入机制**：systemd 单元 `EnvironmentFile=/opt/aicad-prod/secrets/vllm.env` 注入 `VLLM_API_KEY`；脚本内以 `${VLLM_API_KEY:?VLLM_API_KEY is not set}` fail-fast 引用（缺失即报错退出，避免带空 key 启动）。
- **LITELLM_MASTER_KEY**（litellm 网关客户端 key）：`openssl rand -hex 16`（可加前缀），经环境变量注入（见 `configs/litellm/config.example.yaml` 的 `os.environ/LITELLM_MASTER_KEY`）。
- 完整密钥自建命令见 `secrets/secrets-README.md`；SSH 密钥自建见 `README.md` §4；sudo NOPASSWD 配置见 `README.md` §4.3。
- 校验密钥时只打印前缀（`cut -c1-16`），勿打印全文。
