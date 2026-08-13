# lib/ — libncclpin CPU 绑核 shim

## 文件说明

| 文件 | 版本 | 说明 |
|---|---|---|
| `libncclpin.so` | **v8**（当前生产） | 预编译 shim，md5 `ce43c688c5164ac7efd5105c94fdab77`，四机统一 |
| `ncclpin.c` | v3 | 参考源码（见下方「版本差异」） |

## 部署方式

```bash
# 分发到四机（配合 scripts/shim-deploy.sh，需 NOPASSWD）
sudo install -m 0755 libncclpin.so /opt/aicad-prod/lib/libncclpin.so
```

由启动脚本通过 `LD_PRELOAD=/opt/libncclpin.so` 注入 vLLM 容器（见
scripts/start_tp4_head.sh 的 ENV_ARGS）。

## v8 运行时绑核布局（实际生效）

- `NCCL*` / `Proxy` / `pt_nccl*` / `pt_tcpstore*` → **CPU 8-9**（isolcpus 隔离核）
- `EngineCore` / `VLLM::EngineC*` → **CPU 15-19**（X925 性能核）
- 其余（default） → **CPU 5-19**

## 版本差异说明（重要）

- 生产环境当前运行的是 **v8** 二进制（`libncclpin.so`），其行为见上方布局。
- 文件系统中**未找到 v8 源码**（编译产物内嵌的源文件名 `ncclpin_v8.c` 未归档）。
- 随包提供的 `ncclpin.c` 为 **v3** 参考实现，其布局为：
  `NCCL → CPU 0-4`、`EngineCore → CPU 5-9`、`default → CPU 5-19`，
  与 v8 不同（v8 增加了 prctl 拦截与线程注册表机制，并调整了绑核区间）。

如需基于 v3 源码重建 v8 行为，请按上述「v8 运行时绑核布局」修改 `pin_pthread`
区间，并补充 prctl 线程名拦截逻辑后重新编译：

```bash
gcc -shared -fPIC -O2 -o libncclpin.so ncclpin.c -ldl -lpthread
```
