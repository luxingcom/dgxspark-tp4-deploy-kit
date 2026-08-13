# TP4 ring-only NCCL 补丁归档（2026-08-12）

**场景**：4×DGX Spark（GB10 sm_121）纯环网直连（每机 2 OSFP 口，无交换机）TP=4 vLLM。
stock NCCL 无法 4 rank TP4（init 对全 rank 对建 IB QP + 按 HCA index 统一配对，非直连必 ibv_modify_qp 110）。
解决方案：社区 GLM-5.2 路线 ring-only 补丁（v1 过滤 + v2 per-peer 对口映射）。

## 目录结构
- `src/`                源码（NCCL v2.30.7-1，commit 73cf112，已含补丁修改；build/ 已排除）
- `nccl-ringonly-v2.30.7-patch.diff`  git diff（v1+v2 全部改动，99 行）
- `src/src/transport/net.cc.orig-v1`  v1 补丁后、v2 前的原始副本
- `artifacts/`           构建产物 libnccl.so.2.30.7 + 符号链接
- `scripts/`             构建/补丁/分发脚本
- `logs/`                构建与自测日志

## 补丁内容
1. **v1（src/transport.cc, ncclTransportP2pConnect）**：跨机非环邻对跳过——
   `if (peer hostHash != self && peer != ringPrev && peer != ringNext) continue;`
   解决 PAT 无条件为 distance-2 对（0-2/1-3）建连的死结。
2. **v2（src/transport/net.cc）**：`ncclIbPeerHcaOverride()` 读 env `NCCL_IB_PEER_HCA="peerRank=devName;..."`，
   在 sendSetup/recvSetup 覆盖 req.netDev，强制环邻对用物理对口。

## 构建步骤（已可复现）
```bash
# 01 上，容器内构建（anemll 0.2.1 镜像，glibc 兼容）：
docker run --rm --user root --entrypoint bash \
  -v /tmp/sre-nccl:/tmp/sre-nccl \
  192.168.5.187:5000/anemll/dspark-vllm-gx10:0.2.1-v026.0 \
  -c "cd /tmp/sre-nccl/nccl-ringonly && make -j src.build CUDA_HOME=/usr/local/cuda NVCC_GENCODE=\"-gencode=arch=compute_121,code=sm_121\""
# 产物：build/lib/libnccl.so.2.30.7 → 分发到四机 /opt/nccl-ringonly/
```

## 产物校验（四机 MD5 一致）
- 历史构建记录 MD5: 4cc43e3b25ddf275701c11b3d566b686
- **最终生产部署 MD5**: b7784b49885659c27765e648884e4edd（本包 verify/expected-md5s.txt 以此为准，与 nccl-ringonly/libnccl.so.2.30.7 一致）
- 版本 banner: `2.30.7+cuda13.0`（补丁版） vs `2.30.7+cuda13.3`（pip 原版）
- 符号链接：libnccl.so -> libnccl.so.2 -> libnccl.so.2.30.7

## 加载方式
docker run `-v /opt/nccl-ringonly:/opt/nccl-ringonly:ro -e LD_PRELOAD=/opt/libncclpin.so /opt/nccl-ringonly/libnccl.so.2`
（LD_PRELOAD 前插补丁库 + NCCL CPU 绑定库）

## 关键 env（TP4 运行全集，见 runbook §TP4）
- NCCL_ALGO=RING  NCCL_IB_SUBNET_AWARE_ROUTING=1  NCCL_IB_MERGE_NICS=0
- NCCL_IB_HCA=rocep1s0f0,roceP2p1s0f0,rocep1s0f1,roceP2p1s0f1
- NCCL_IB_PEER_HCA=...（per-rank 表见 runbook）
- NCCL_SOCKET_IFNAME=enP7s7（控制面走管理网）NCCL_IB_TOS=46

## 四机产物部署校验命令
```bash
for h in 01 02 03 04; do ssh dgxspark$h md5sum /opt/nccl-ringonly/libnccl.so.2.30.7; done
# 全部 = 4cc43e3b25ddf275701c11b3d566b686
```

## 回滚
TP4 容器 stop/rm → 还原 start_tp4 脚本（.bak-tp4-patch2）或直接跑 start_v026r_cluster.sh 恢复 TP2（脚本/镜像/权重未动）。

---

# 附录：《TP4 重启恢复流程》要点（2026-08-12）

## 开机顺序
1. 01 → 02 → 03 → 04 依次开机（embed 双活兜底）；重启后复核：
   isolcpus(nproc=18)、MTU 9000、GID、对外端口 3000/8191/8001、iptables 白名单
2. 确认 01/02 内存余量（available ≥10G，必要时清 buff/cache 或降 max-num-seqs）
3. 确认 /opt/nccl-ringonly 四机 lib 在位（md5 校验，见上）

## 启动（head 01 执行编排）
```bash
cd /opt/aicad-prod/scripts && bash start_tp4_cluster.sh
# 内部：head(rank0=01) 先启 → 轮询 :25000 → 02(rank1) → 04(rank2) → 03(rank3)
```
- 容器：vllm-tp4-rank0~3，`--restart no`，`--tensor-parallel-size 4 --nnodes 4`
- head-first 铁律；禁止 worker 先启/单边重建

## 8001 验证
```bash
curl -s -o /dev/null -w "%{http_code}\n" -H "Authorization: Bearer <internal-key>" http://127.0.0.1:8001/v1/models   # 期望 200
docker ps --format "{{.Names}} {{.Status}}" | grep vllm-tp4   # 四机 rank0~3 Up (healthy)
# 冒烟：curl chat "2+2=?" → "4"
```

## 补丁 banner 校验
```bash
# 容器内加载后确认 banner 为补丁版（cuda13.0 而非 13.3）：
docker logs vllm-tp4-rank0 --tail 50 | grep -i "NCCL version"
# 期望：2.30.7+cuda13.0（补丁版）；若出现 13.3 = LD_PRELOAD 未生效，立即排查
```

## 常见故障快速定位
| 症状 | 快速定位 | 处置 |
|---|---|---|
| NCCL 110（ibv_modify_qp） | 日志搜 "110" / CONN sum<6 | 确认 PEER_HCA 表与环拓扑一致、补丁 banner 正确 |
| 8001 不监听 / 卡 init | 宿主机 `ss -ltnp|grep 25000`、NCCL_DEBUG 日志 | head-first 重来（双脚本重启） |
| healthy 但 API 不可达 | docker logs --tail 200 | 权重加载中，等 5-8 分钟 |
| 内存不足 OOM | free -h、dmesg | 清缓存/降 max-num-seqs，swap 不增长 |
| 链路错误 | ethtool 16 口计数、dmesg | iperf3 复核；FEC 异常重插复位 |
