# DGX Spark 四机 TP4 部署发布包（dgxspark-tp4-deploy-kit）

> **面向对象**：全新的部署工程师，在全新 4 台同类 DGX Spark（GB10，UMA 121.6GiB，20 核异构）上从零完成部署。
> **基线日期**：2026-08-13（基于生产落地实测数据与双向审核后修订）。
> **密钥声明**：本发布包为**纯文档与脚本**，**不含任何真实凭据**——不含 SSH 密钥、不含 sudo 密码、不含 vLLM API key、不含 litellm master_key、不含模型权重、不含免密配置。所有密钥由部署者在目标环境自行生成（详见 §4、§7、§12）。

---

## 0. 发布包内容清单

解压后目录结构如下，本文后续章节引用的相对路径均以此为准：

```
dgxspark-tp4-deploy-kit/
├── README.md                 ← 本文档
├── LICENSE                   ← 许可证（以本文件为准，见 §13）
├── docs/                     ← 技术事实权威源（部署指南/runbook/回滚锚点）
│   ├── tp4-service-deployment-guide-2026-08-13.md
│   ├── runbook-tp4-v1.5-2026-08-12.md
│   └── rollback-anchors-2026-08-12.md
├── scripts/                  ← 编排/启动/监控/部署脚本（消毒版）
│   ├── start_tp4_head.sh        # head(rank0) 启动
│   ├── start_tp4_worker.sh      # worker(rank1/2/3) 启动
│   ├── start_tp4_cluster.sh     # TP4 编排（head-first 幂等，含 GPU-gate）
│   ├── monitor_tp4_head.sh      # head 自愈 monitor
│   ├── monitor_tp4_worker.sh    # worker 自愈 monitor（含互杀守卫）
│   ├── check_vllm_script.sh     # vLLM 参数完整性自检
│   ├── start_embed_8022.sh      # embed 服务启动（03/04 主）
│   ├── start_v026r_cluster.sh   # TP2 降级入口（回滚锚点）
│   └── shim-deploy.sh           # 补丁分发（无密码、ssh sudo -n，消毒版）
├── lib/                      ← NCCL 线程绑定 shim 库 + 源码
│   ├── libncclpin.so            # v8（预构建，当前生产）
│   ├── ncclpin.c                # 参考源码（v3 基线，v8 差异见 lib/README.md）
│   └── README.md                # 版本差异与编译说明
├── nccl-ringonly/            ← NCCL ring-only 补丁库 + 源码
│   ├── libnccl.so.2.30.7        # v3 双口（预构建）
│   └── src/                     # 补丁源码（可自行重建，见 §6）
├── systemd/                  ← systemd 单元模板（含 EnvironmentFile 行）
│   ├── vllm-tp4-head.service
│   └── vllm-tp4-worker.service
├── configs/                  ← 系统/网络/监控配置示例
│   ├── docker/daemon.json
│   ├── iptables/rules.v4
│   ├── sysctl/99-sec.conf
│   ├── grub/90-isolcpus.cfg
│   ├── hosts                     # /etc/hosts 示例（dgxspark01~04 别名）
│   ├── netplan/                  # 静态 IP + RoCE MTU 示例
│   ├── nfs/exports               # NFS 导出模板（<MODELS_DIR> 占位）
│   ├── nfs/fstab                 # 系统 fstab（无 NFS 挂载行，需自行 APPEND）
│   ├── litellm/config.example.yaml   # litellm 消毒模板（无任何密钥）
│   ├── monitoring/prometheus.yml
│   └── registry/setup-registry.sh    # registry 初始化脚本
├── secrets/                  # 自建密钥命令模板（目录本身为空）
│   └── secrets-README.md         # 密钥自建命令模板，见 §7
└── verify/                   # 校验与冒烟
    ├── expected-md5s.txt         # 补丁库 MD5 期望值
    └── smoke-check.sh            # 200-token 冒烟脚本
```

> 提示：`configs/`、`systemd/` 下为**模板/示例**，含默认 IP/路径，均可在部署时按现场替换（见各节"可替换"标注）。

---

## 0.1 致 AI Agent

本仓库为 **AI Agent 直接拉取设计**，具备三层自描述能力：

- **自描述文件**：根目录 `AGENTS.md` 是给 AI Agent 的自动告知文件（项目是什么、快速上手、目录地图、关键铁律、行为守则、常见任务映射、密钥规范），拉取后请**先读 `AGENTS.md` 再读本文档**。
- **入口命令**：根目录 `dgxspark-cli.sh` 为部署主入口，`bash dgxspark-cli.sh help` 列出全部子命令（`status/check/install/start/stop/rollback/verify`），底层实现见 `scripts/`。
- **零凭据**：本仓库不含任何真实密钥、密码、SSH 私钥或模型权重，所有密钥由部署者在目标环境自建（见 §4、§7、§12 及 `secrets/secrets-README.md`）。

> Agent 部署主线：接线(§2) → 系统基线(§3) → SSH 免密(§4) → 镜像仓库(§5) → 补丁安装(§6) → systemd+secrets(§7) → NFS(§8) → 启动 head-first(§9) → 验证验收(§10)；排障见 §11 的 14 条表。

---

## 1. 概览

### 1.1 架构摘要

本方案将 4 台 NVIDIA DGX Spark（GB10，UMA 121.6GiB，20 核异构）通过**纯环网**连接，组成 Tensor Parallel=4（TP4）推理集群：head（rank0）在 01，运行单实例 vLLM，对外暴露 `:8001` API；litellm 网关（02 `:4000`，默认并发 12）作为统一入口；03/04 额外承载 embed 服务（`:8022`，Qwen3-0.6B）；02 内建镜像 registry（`:5000`）与 Prometheus/Grafana 监控；01/02 作为模型权重数据源通过 NFS 导出，03/04 经 RoCE 挂载（只读）。

### 1.2 环网拓扑

```
            01 ════════ 02
           ║             ║
           ║             ║
          03 ════════ 04

  环网 01-02-04-03-01（四边全连，每边双链路；每机 2 OSFP = 4 逻辑口全配 IP）
  环序 rank：01(0) → 02(1) → 04(2) → 03(3) → 01
```

**四段双链路网段表**（默认示例，可按现场调整）：

| 边 | 网段 | 备注 |
|---|---|---|
| 01 ↔ 02 | `10.100.136/137` | 每边双链路 |
| 02 ↔ 04 | `10.20.0.8/30` + `10.20.0.12/30` | TP2 遗留段（环网 4 边中该边沿用 10.20.0.x） |
| 04 ↔ 03 | `10.100.138/139` | 每边双链路 |
| 03 ↔ 01 | `10.100.140/141` | 每边双链路 |

- 对角（01↔04、02↔03）无直连；数据面走环邻对 RoCE 直连。
- **管理网**：`192.168.5.186~189`（2.5GbE），承载控制面（TCPStore）、SSH、API、监控流量。
- RoCE：`GID_INDEX=2`，**MTU=9000（jumbo）**。

### 1.3 组件表

| 组件 | 部署位置 | 端口 | 说明 |
|---|---|---|---|
| vLLM TP4 | 四机（head=01） | 8001 | Tensor Parallel=4，`max-model-len=400000`，`--api-key` 鉴权 |
| litellm 网关 | 02 | 4000 | 统一入口，`default_max_parallel_requests=12` |
| embed | 03 / 04 | 8022 | anemll，Qwen3-0.6B，`--task embed` |
| registry | 02 | 5000 | 内建镜像仓库，四机 `insecure-registries` |
| Prometheus | 02 | 8191 | 抓取四机 dcgm/node exporter |
| Grafana | 01 / 02 | 3000 | 双实例（建议保 02 为权威） |
| alertmanager | 02 | 9093 | 告警 |
| dcgm/node-exporter | 四机 | 9400 / 9100 | GPU/节点指标 |
| NFS | 01/02 导出、03/04 挂载 | 2049 | 权重只读导出（nfs4.2/ro/hard） |

---

## 2. 硬件接线

### 2.1 环网接线表

每台 DGX Spark 配置 **2 个 OSFP 端口 = 4 个逻辑口**，全部配置 IP。四段环网双链路网段如下（**默认示例，可按现场调整为其它私有网段**）：

| 节点 | 管理网 IP（示例） | RoCE IP（示例） | 角色 | rank |
|---|---|---|---|---|
| 01 | 192.168.5.186 | 10.100.136/137 + 10.100.140/141 | head(rank0) + 数据源 | 0 |
| 02 | 192.168.5.187 | 10.100.136/137 + 10.20.0.8/30 + 10.20.0.12/30 | worker(rank1) + 监控 + registry + 数据源 | 1 |
| 03 | 192.168.5.188 | 10.100.138/139 + 10.100.140/141 | worker(rank3) + embed | 3 |
| 04 | 192.168.5.189 | 10.100.138/139 + 10.20.0.8/30 + 10.20.0.12/30 | worker(rank2) + embed | 2 |

> **环序**：01(0)→02(1)→04(2)→03(3)→01。rank 映射由 `start_tp4_worker.sh` 内 `docker -e NODE_RANK` 传入（非 systemd unit 环境变量），部署时请严格按此表对齐，否则 rank 错位导致 TP4 无法组网。

**物理连接**：

| 边 | 双链路网段 |
|---|---|
| 01 ↔ 02 | 10.100.136/137 |
| 02 ↔ 04 | 10.20.0.8/30 + 10.20.0.12/30 |
| 04 ↔ 03 | 10.100.138/139 |
| 03 ↔ 01 | 10.100.140/141 |

**管理网**：四机接入同一 2.5GbE 管理交换机（`192.168.5.186~189`），承载 SSH / 控制面 / API / 监控。

> **IP 方案声明**：本文所有 IP 均为**默认示例**，请按现场实际规划替换（netplan、hosts、iptables、fstab、registry 地址、litellm 路由均需同步替换）。

---

## 3. 系统基线

以下命令在**四台机器上逐一执行**（以 `01` 为例，其余机器同理替换主机名/IP）。

### 3.1 操作系统与内核

```bash
# Ubuntu 24.04（ARM64），确认版本
lsb_release -a          # 期望 Ubuntu 24.04 LTS, aarch64
uname -m                # 期望 aarch64
```

### 3.2 时区（UTC）

```bash
sudo timedatectl set-timezone UTC
timedatectl             # 期望 Time zone: UTC (UTC, +0000)
```

> 注意：生产曾出现单机时区漂移（Asia/Hong_Kong），导致跨机日志墙钟差 8h。**四机必须统一为 UTC**。

### 3.3 静态 IP（netplan）

参考 `configs/netplan/` 示例（含管理网 + 4 个 RoCE 逻辑口），按现场替换 IP 后执行：

```bash
# 示例：写入 netplan 配置（见 configs/netplan/*.yaml），然后
sudo netplan apply
```

### 3.4 隔离核（grub isolcpus）

```bash
sudo mkdir -p /etc/default/grub.d
sudo cp configs/grub/90-isolcpus.cfg /etc/default/grub.d/90-isolcpus.cfg
# 文件内容：GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT isolcpus=8-9 rcu_nocbs=8-9"
sudo update-grub
sudo reboot              # 重启后生效
# 重启后验证
cat /proc/cmdline        # 期望包含 isolcpus=8-9 rcu_nocbs=8-9
```

### 3.5 RoCE MTU 9000（jumbo）

```bash
# 对每个 RoCE 接口设置 MTU=9000（接口名按现场实际，如 enp1s0f0np0 / enP2p1s0f0np0）
sudo ip link set dev <roce_if> mtu 9000
# 持久化：参考 configs/netplan/97-roce-mtu.yaml（写入对应接口 mtu: 9000），再 netplan apply
```

> RoCE 运行时还需 `GID_INDEX=2`（在启动脚本环境变量中设置，见 §9）。排障口径一律按 **jumbo（MTU 9000）**，勿按 1500 推演。

### 3.6 QoS（mlnx-qos DSCP trust）

```bash
sudo systemctl enable --now mlnx-qos.service
systemctl status mlnx-qos.service   # 期望 active
# 语义：DSCP trust（入向按 DSCP 映射到无损优先级队列），DSCP46 → P5 无损；
# 应用侧在启动脚本配合 NCCL_IB_TOS=46，使 NCCL 流量打 DSCP46 标记进入 P5 无损队列
```

### 3.7 iptables 白名单 + 持久化

```bash
# 参考 configs/iptables/rules.v4，只放行已知 peer IP 与端口（RoCE 环邻 + 管理网服务端口）
sudo mkdir -p /etc/iptables
sudo cp configs/iptables/rules.v4 /etc/iptables/rules.v4
sudo iptables-restore < /etc/iptables/rules.v4
sudo iptables-save | sudo tee /etc/iptables/rules.v4 > /dev/null
```

> 常见坑：白名单只放旧相邻 IP 会导致新增链路全 DROP（见 §11 第 6 条）。新增链路后必须同步补白名单并持久化。

### 3.8 rp_filter=1

```bash
sudo cp configs/sysctl/99-sec.conf /etc/sysctl.d/99-sec.conf
# 内容（节选）：net.ipv4.conf.all.rp_filter = 1（文件另含其它安全相关 sysctl）
sudo sysctl --system
sysctl net.ipv4.conf.all.rp_filter   # 期望 = 1
```

### 3.9 禁用 Wi-Fi

```bash
sudo nmcli radio wifi off
# 或物理/BIOS 禁用；确保管理网仅走 2.5GbE 有线
```

---

## 4. SSH 与免密（自建）

> **本发布包不含任何 SSH 密钥，也不含任何免密配置。** 免密互信由部署者在本环境自行生成与配置。

### 4.1 生成密钥并配置互信（01 → 02/03/04）

```bash
# 01 上执行（部署者自建密钥，按需设置口令）
ssh-keygen -t ed25519 -C "deploy@dgxspark01"

# 分发公钥到 02/03/04（需输入目标机登录密码，仅此一次）
for h in 02 03 04; do
  ssh-copy-id -i ~/.ssh/id_ed25519.pub deploy@dgxspark$h
done
```

### 4.2 主机别名模板

参考 `configs/hosts`（单个文件，非目录），将其内容追加到四机 `/etc/hosts`（IP 按现场替换）：

```bash
# /etc/hosts 追加（示例）
192.168.5.186  dgxspark01
192.168.5.187  dgxspark02
192.168.5.188  dgxspark03
192.168.5.189  dgxspark04
```

> 推荐再用 `~/.ssh/config` 固化别名与用户，便于后续脚本 `ssh dgxspark02 ...` 直连。

### 4.3 sudo 提权（NOPASSWD 限定条目）

包内脚本（尤其 `shim-deploy.sh`）**按无密码执行设计**：分发/校验通过 `ssh ... sudo -n` 完成，前提是目标机为部署账号配置了**限定条目的 NOPASSWD**。部署者自行创建：

```bash
# 四机 /etc/sudoers.d/aicad-deploy（用 visudo -f 创建，权限 0440）
deploy ALL=(ALL) NOPASSWD: /opt/aicad-prod/scripts/shim-deploy.sh, \
    /usr/bin/systemctl start vllm-tp4-head.service, \
    /usr/bin/systemctl start vllm-tp4-worker.service, \
    /usr/bin/systemctl stop vllm-tp4-head.service, \
    /usr/bin/systemctl stop vllm-tp4-worker.service, \
    /usr/bin/systemctl daemon-reload, \
    /usr/bin/docker
```

> 条目按现场最小权限裁剪；`deploy` 替换为实际部署账号。**本包不提供 sudoers 文件、不内置任何密码。**

---

## 5. 镜像与仓库

### 5.1 内建 registry（02）

```bash
# 02 执行：初始化 registry（脚本见 configs/registry/setup-registry.sh）
sudo mkdir -p /data/registry
docker run -d --restart=unless-stopped \
  --name registry -p 5000:5000 \
  -v /data/registry:/var/lib/registry \
  registry:2
```

### 5.2 四机 daemon.json（insecure-registries）

```bash
# 四机执行：参考 configs/docker/daemon.json
sudo mkdir -p /etc/docker
sudo cp configs/docker/daemon.json /etc/docker/daemon.json
# 内容示例：{ "insecure-registries": ["192.168.5.187:5000"] }
sudo systemctl restart docker
docker info | grep -A2 Insecure   # 确认生效
```

> registry 地址 `192.168.5.187:5000` 为默认示例，按现场替换。

### 5.3 拉取推理镜像并推入仓库

```bash
# 02 拉取权威镜像（ghcr.io）→ 打 registry tag → push
docker pull ghcr.io/anemll/dspark-vllm-gx10:0.2.1-v026.0
docker tag ghcr.io/anemll/dspark-vllm-gx10:0.2.1-v026.0 \
           192.168.5.187:5000/dspark-vllm-gx10:0.2.1-v026.0
docker push 192.168.5.187:5000/dspark-vllm-gx10:0.2.1-v026.0

# 四机本地常备（启动不依赖 registry 在线）
docker pull 192.168.5.187:5000/dspark-vllm-gx10:0.2.1-v026.0
```

### 5.4 其它镜像来源

| 服务 | 镜像 | 版本基线 | 来源 |
|---|---|---|---|
| 推理/embed | `dspark-vllm-gx10` | 0.2.1-v026.0 | ghcr.io/anemll → 02 registry |
| 网关 | `litellm` | v1.83.7-stable | ghcr.io/berriai → 02 registry |
| registry | `registry` | 2.x | 官方 |
| 监控 | grafana / prometheus / alertmanager / dcgm-exporter / node-exporter | 13.1.1 / 2.x | 官方 → 02 registry |

> **模型权重不在包内**：权重文件由部署者按需放置到 01/02 的源路径（默认示例 `/home/<user>/models/deepseek-v4-flash-0731`，见 §8），并经 NFS 导出，03/04 挂载只读。本包只交付编排与补丁，不交付任何权重。

---

## 6. 补丁安装

> 关键补丁（详见 `docs/tp4-service-deployment-guide-2026-08-13.md` §5）：
> - **P1/P2**：NCCL ring-only v3 双口（`nccl-ringonly/libnccl.so.2.30.7`）——纯环网 4 rank 可行 + 双口带宽 13.9→23.9 GB/s。
> - **P3**：libncclpin shim v8（`lib/libncclpin.so`）——NCCL 线程绑隔离核 8-9、EngineCore 绑 15-19。
>
> 两者通过容器内 `LD_PRELOAD=/opt/libncclpin.so /opt/nccl-ringonly/libnccl.so.2` 生效（由启动脚本注入）。

### 6.1 路径 A：使用包内预构建库（推荐）

```bash
# 分发到四机（以 01 为例，其余机器同理；目录先建）
sudo mkdir -p /opt/nccl-ringonly /opt/aicad-prod/lib
sudo cp nccl-ringonly/libnccl.so.2.30.7 /opt/nccl-ringonly/libnccl.so.2.30.7
sudo cp lib/libncclpin.so                /opt/aicad-prod/lib/libncclpin.so

# MD5 校验（期望值见 verify/expected-md5s.txt）
md5sum /opt/nccl-ringonly/libnccl.so.2.30.7   # 期望 b7784b49885659c27765e648884e4edd（v3 双口）
md5sum /opt/aicad-prod/lib/libncclpin.so      # 期望 ce43c688c5164ac7efd5105c94fdab77（v8）
```

### 6.2 路径 B：源码重建（可选）

```bash
# 1) NCCL ring-only 补丁：容器内构建（源码 nccl-ringonly/src/）
docker run --rm --entrypoint bash --user root \
  -v "$PWD/nccl-ringonly/src:/src" \
  ghcr.io/anemll/dspark-vllm-gx10:0.2.1-v026.0 \
  -c "cd /src && make src.build CUDA_HOME=/usr/local/cuda NVCC_GENCODE=sm_121"

# 2) shim 编译（参考源码 lib/ncclpin.c，为 v3 基线）
gcc -shared -fPIC -O2 -o libncclpin.so lib/ncclpin.c -ldl -lpthread
sudo cp libncclpin.so /opt/aicad-prod/lib/libncclpin.so
```

> **版本差异（重要）**：随包源码 `lib/ncclpin.c` 为 **v3 基线**（绑核布局 `NCCL→0-4`、`EngineCore→5-9`），与包内预构建 **v8**（`NCCL→8-9`、`EngineCore→15-19`）不同；v8 源码未归档，差异详见 `lib/README.md`。**建议先用包内预构建 v8 `.so`（路径 A）**，仅在需自行二次开发时才从 v3 源码重建，并按 `lib/README.md` 的 v8 布局改造 `pin_pthread` 区间、补充 prctl 线程名拦截逻辑。
> 重建产物 MD5 可能与包内预构建不同（工具链差异），此时应更新 `verify/expected-md5s.txt` 并重新校验，勿盲目沿用旧值。

### 6.3 shim-deploy.sh 用法

```bash
# 消毒版：无密码（ssh ... sudo -n），前提是 §4.3 NOPASSWD 已就绪
./scripts/shim-deploy.sh check      # 校验四机补丁库 MD5 是否一致
./scripts/shim-deploy.sh deploy     # 分发 + MD5 校验 + 自动备份锚点
./scripts/shim-deploy.sh rollback   # 回滚到最近锚点
./scripts/shim-deploy.sh diff       # 对比本机与远端库差异
```

---

## 7. systemd 安装

### 7.1 secrets 自建（部署者生成自己的 key）

```bash
# 四机执行：创建密钥目录并生成 vLLM API key（部署者生成自己的随机 key）
sudo mkdir -p /opt/aicad-prod/secrets
echo "VLLM_API_KEY=$(openssl rand -hex 32)" | sudo tee /opt/aicad-prod/secrets/vllm.env > /dev/null
sudo chmod 600 /opt/aicad-prod/secrets/vllm.env
sudo chown root:root /opt/aicad-prod/secrets/vllm.env
```

> 更多自建密钥命令模板见 `secrets/secrets-README.md`（litellm master_key 等同理生成）。**包内不提供任何现成 key。**

### 7.2 安装 unit 模板

```bash
# 01（head）
sudo cp systemd/vllm-tp4-head.service /etc/systemd/system/vllm-tp4-head.service
# 02/03/04（worker）
sudo cp systemd/vllm-tp4-worker.service /etc/systemd/system/vllm-tp4-worker.service
sudo systemctl daemon-reload
```

**unit 要点**（模板全文见 `systemd/` 目录，此处为关键行说明）：

```ini
# vllm-tp4-worker.service 关键片段
[Unit]
After=network-online.target docker.service remote-fs.target
RequiresMountsFor=/data/models/deepseek-v4-flash-0731   # NFS 权重就绪门禁
StartLimitIntervalSec=1800
StartLimitBurst=20
[Service]
Type=simple
Restart=always
RestartSec=15
TimeoutStartSec=1500
EnvironmentFile=/opt/aicad-prod/secrets/vllm.env        # ← 注入 VLLM_API_KEY
ExecStart=/opt/aicad-prod/scripts/start_tp4_worker.sh
[Install]
WantedBy=multi-user.target
```

- `EnvironmentFile` 行：从 §7.1 生成的 `vllm.env` 注入 `VLLM_API_KEY`，脚本内以 `$VLLM_API_KEY` 引用，**不写死在脚本/unit**。
- `NODE_RANK` 与 `LD_PRELOAD` 由 `start_tp4_worker.sh` 内 `docker -e` 传入（非 unit `Environment`）：04=rank2、03=rank3（01=0、02=1）。

---

## 8. NFS 权重

> 权重源路径为**默认示例**（生产为 `/home/<user>/models/deepseek-v4-flash-0731`），请按实际放置位置替换。挂载点统一 `/data/models/deepseek-v4-flash-0731`（只读）。

### 8.1 导出（01 / 02）

```bash
# 01：导出给 03（RoCE 源 10.100.140.1）
sudo cp configs/nfs/exports /etc/exports      # 模板含 <MODELS_DIR> 占位，先替换为实际路径
sudo exportfs -ra
sudo exportfs -v                              # 确认在位

# 02：导出给 04（RoCE 源 10.20.0.9），同理
```

```bash
# /etc/exports（01 示例，<MODELS_DIR> 替换为实际模型目录绝对路径）
<MODELS_DIR> 10.100.140.0/24(ro,sync,no_subtree_check) 192.168.5.0/24(ro,sync,no_subtree_check)
```

### 8.2 挂载（03 / 04）

```bash
# 03：挂 01 的 10.100.140.1（nfs4 ro/vers=4.2/hard/timeo=600/nconnect=4）
sudo mkdir -p /data/models/deepseek-v4-flash-0731
# 注意：configs/nfs/fstab 仅含系统根分区、无 NFS 挂载行——请勿直接覆盖 /etc/fstab，
# 而是把下面这一行 APPEND 到 /etc/fstab 末尾（权重路径因现场而异，由部署者填写）
```

```bash
# /etc/fstab 追加（03 示例，<MODELS_DIR> 替换为 01 上实际模型目录绝对路径）
10.100.140.1:/<MODELS_DIR>  /data/models/deepseek-v4-flash-0731  nfs4  ro,vers=4.2,hard,timeo=600,nconnect=4,_netdev  0 0
# 追加后执行
sudo mount -a
mount | grep nfs4                             # 复核
```

> 04 挂 02 的 `10.20.0.9`，源路径同源。挂载参数必须含 `ro,vers=4.2,hard,timeo=600,nconnect=4`；worker unit 的 `RequiresMountsFor` 依赖此挂载点就绪才拉起容器（防 NFS 竞态秒退）。
> 需 `nfs-utils` 支持 `nconnect`；NFS 走 RoCE 对口（约 45-90s 加载），勿走 2.5GbE 管理网（会超 300s）。

---

## 9. 启动编排

### 9.1 启动顺序（head-first）

```bash
# 1) head（01）先行
sudo systemctl start vllm-tp4-head.service

# 2) workers（02→04→03 按 rank 顺序）
sudo systemctl start vllm-tp4-worker.service   # 02(rank1)、04(rank2)、03(rank3)
```

- **TCPStore 门禁**：worker 等待 head `:25999` 就绪（120s）；head 就绪后 60s 内缺秩则 `exit(1)` 全链重建。
- **GPU-gate**：编排路径 `scripts/start_tp4_cluster.sh` 启动前 `nvidia-smi` 探测 ≤180s 才拉起（等价 Ready 门控）。
- **对端门禁/退避**：worker 失败退避线性 60s×n（60..600s，≤10 次）+ `StartLimitBurst=20/1800s` 防永久 failed。

### 9.2 停机顺序（纪律）

```bash
# worker（03 → 04 → 02）→ head（01）
sudo systemctl stop vllm-tp4-worker.service   # 03
sudo systemctl stop vllm-tp4-worker.service   # 04
sudo systemctl stop vllm-tp4-worker.service   # 02
sudo systemctl stop vllm-tp4-head.service     # 01
```

### 9.3 防自愈干扰

维护窗口必须先停 systemd 单元并**确认 monitor 退出**、清理容器残留，再操作：

```bash
sudo systemctl stop vllm-tp4-head.service vllm-tp4-worker.service
pgrep -af monitor_tp4                        # 确认 monitor 已退出（无输出）
docker rm -f vllm-tp4-rank0 vllm-tp4-rank1 vllm-tp4-rank2 vllm-tp4-rank3 2>/dev/null
# 无残留后再做维护；否则 monitor 会拉起重启、副本抢 GPU 导致 Exited(1)
```

> 正常开机重启**勿手动启**：systemd 已 enable，head monitor 链式自愈。开机顺序 01→02→03→04。

---

## 10. 验证与验收

### 10.1 服务健康

```bash
curl -s 192.168.5.186:8001/health                 # 200（/health 免鉴权，可裸测）
curl -s -H "Authorization: Bearer $VLLM_API_KEY" \
     192.168.5.186:8001/v1/models                  # /v1/* 需鉴权；期望 max_model_len=400000
```

### 10.2 200-token 冒烟

```bash
# 使用包内 verify/smoke-check.sh（需先 export VLLM_API_KEY 或读 vllm.env）
export VLLM_API_KEY=$(sudo grep VLLM_API_KEY /opt/aicad-prod/secrets/vllm.env | cut -d= -f2)
bash verify/smoke-check.sh 192.168.5.186:8001    # 发 200-token 请求，期望 "OK"
```

### 10.3 补丁生效验证（四机）

```bash
# 1) 库 MD5
md5sum /opt/nccl-ringonly/libnccl.so.2.30.7   # b7784b49885659c27765e648884e4edd
md5sum /opt/aicad-prod/lib/libncclpin.so      # ce43c688c5164ac7efd5105c94fdab77

# 2) 线程绑定 PSR（负载下采样）
ps -eLo pid,tid,psr,comm | grep -E "NCCL|EngineC"
# 期望：NCCL* → 8-9、EngineCore 主要落 15-19（允许个别线程偏离）

# 3) RING-ONLY banner（在 NCCL_DEBUG_FILE，不在 docker logs stdout）
docker exec vllm-tp4-rank0 sh -c 'grep -R "RING-ONLY" ~/.vllm-logs/nccl-*.log'
```

> 注：shim v8 绑核口径（EngineCore 15-19）为生产实测主区间，个别线程可能落相邻核（如 PSR=13），属预期内偏差；该口径待上游复核，详见 `lib/README.md`。

### 10.4 验收三值（对标 TP4FINAL）

| 指标（131072 档 c1） | 验收值 |
|---|---|
| prefill | ≥ 2000 tok/s |
| decode | ≥ 100 tok/s（coding/json） |
| 投机接受率 | ≥ 0.75 |

---

## 11. 故障排查（14 条）

| # | 报错/现象 | 根因 | 解决 |
|---|---|---|---|
| 1 | `ibv_modify_qp 110`（4 rank） | stock NCCL 纯环建全 rank 对 QP + index 配对 | ring-only 补丁 v1+v2（包内 `nccl-ringonly/`） |
| 2 | 单口 4.4GB/s 上不去 | PEER_HCA 单 dev | v3 双 dev `channelId%2` 轮换 |
| 3 | `No available memory for cache blocks` | util < 地板（400k×12 需 0.60） | util 提到 0.65；核算内存账 |
| 4 | 重启后 worker failed（StartLimit） | NFS 挂载失败 + 秒退烧限流 | fstab 正确 RoCE 源 + `RequiresMountsFor` + 退避 + StartLimit 1800/20 |
| 5 | 冷启动 head/worker 互杀循环 | health=pgrep 误判 + 双删 | 互杀守卫（集群成形才触发）+ 门禁 |
| 6 | 新链路 TCP 全 DROP | iptables 白名单只放旧相邻 IP | 白名单补新段 + rules.v4 持久化 |
| 7 | NFS `Network is unreachable for <旧IP>` | fstab 用改名前的旧 IP（stale） | fstab 改正确 RoCE 源（10.100.140.1 / 10.20.0.9） |
| 8 | `VLLM_USE_BREAKABLE_CUDAGRAPH=0` 后 prefill -25% | 单设 0 逼 torch.compile（0.25.x 不支持） | 保持 =1（fix72 需 1+capture 组合） |
| 9 | capture-sizes 参数不生效 | `nargs='+'` 需空格分隔 | `--cudagraph-capture-sizes 1 2 ... 64` |
| 10 | 副本测试 WorkerProc 失败 | TCPStore 死锁（head-first 顺序）或 util 差异 | 并发启动 + util 对齐生产 |
| 11 | 管理网 NFS 10min 超 300s | 2.5GbE 带宽不足 | 走 RoCE 对口（45-90s） |
| 12 | 容器反复 Exited(1) | systemd 自愈 monitor 未停 + 副本抢 GPU | 维护窗口先 `systemctl stop` + 确认 monitor 退出 |
| 13 | `curl /v1/models` 返回 401 | API 鉴权已启用（--api-key） | 带 `Authorization: Bearer $VLLM_API_KEY`（/health 免鉴权） |
| 14 | 误记 MTU 1500 | 实测 9000（jumbo） | 排障按 jumbo 口径，QoS/RoCE 均 jumbo |

---

## 12. 安全清单

- **本包零凭据**：不含 SSH 密钥、sudo 密码、vLLM API key、litellm master_key、任何 `.env` 现成值。
- **密钥自建**：全部密钥由部署者在目标环境生成（§4 SSH 密钥、§7 `openssl rand -hex 32`、`secrets/secrets-README.md`）。
- **权限规范**：密钥文件一律 `chmod 600` 且 `root:root`；核心脚本收敛为 700/750（包内脚本默认无明文密码，`shim-deploy.sh` 使用 `ssh sudo -n`）。
- **sshd 硬化建议**：显式收敛为仅公钥认证、禁 root 登录（部署者自行执行）：

```bash
# /etc/ssh/sshd_config（部署者按现场策略调整）
PasswordAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
# 改完 sudo systemctl reload ssh
```

- **明确不含**：模型权重、密钥/密码、免密配置——这三类均不在本包交付范围，须由部署者自备。
- 网络收敛：iptables 白名单仅放行已知 peer IP/端口；`rp_filter=1`；管理网 Wi-Fi 禁用；RoCE 走 mlnx-qos DSCP trust。

---

## 13. LICENSE 说明

本发布包内各组件的许可证如下（**以包内 `LICENSE` 文件为准**）：

| 组件 | 许可证 |
|---|---|
| NCCL ring-only 补丁源码（`nccl-ringonly/src/`） | BSD-style（随 NVIDIA NCCL 上游） |
| vLLM 及镜像内组件（`ghcr.io/anemll/dspark-vllm-gx10`） | Apache-2.0（vLLM 上游） |
| 本工程编排/部署脚本（`scripts/`、`systemd/`、`configs/`、`verify/`） | 建议 Apache-2.0 或 MIT，以 `LICENSE` 文件为准 |

> 若你在自有环境重建/分发本包，请务必核对各上游许可证义务并随包附带对应 `LICENSE` 与 `NOTICE`。

---

## 附：快速部署顺序速览

```
接线(§2) → 系统基线(§3) → SSH 免密(§4) → 镜像仓库(§5)
→ 补丁安装(§6) → systemd+secrets(§7) → NFS(§8)
→ 启动 head-first(§9) → 验证验收(§10)
```

权威技术细节请以 `docs/tp4-service-deployment-guide-2026-08-13.md`（v1.1）为准；运维/回滚细节见 `docs/runbook-tp4-v1.5-2026-08-12.md` 与 `docs/rollback-anchors-2026-08-12.md`。
