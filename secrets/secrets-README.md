# secrets/ — 密钥生成与注入模板

本目录**故意留空**，不含任何真实密钥。部署时按下方命令生成并写入各机
`/opt/aicad-prod/secrets/vllm.env`（权限 `600 root:root`）。

## 1. vLLM API key（上游鉴权，四机一致）

```bash
# 生成 64 hex 随机 key
NEW_KEY=$(openssl rand -hex 32)

# 四机各写入一次（保持四机 md5 一致）
echo "VLLM_API_KEY=${NEW_KEY}" | sudo tee /opt/aicad-prod/secrets/vllm.env >/dev/null
sudo chmod 600 /opt/aicad-prod/secrets/vllm.env
sudo chown root:root /opt/aicad-prod/secrets/vllm.env

# 校验
sudo cat /opt/aicad-prod/secrets/vllm.env | cut -c1-16   # 只看前缀，勿打印全文
md5sum /opt/aicad-prod/secrets/vllm.env                  # 四机应一致
```

## 2. litellm 网关 master key（客户端接入网关用）

```bash
# 生成 master key（前缀按需自定义 + 32 hex 随机段）
MASTER_KEY="<MASTER_KEY_PREFIX>-$(openssl rand -hex 16)"

# 注入方式（二选一）：
#   A) 环境变量（推荐，配合本包 configs/litellm/config.example.yaml 的 os.environ/LITELLM_MASTER_KEY）：
#      docker run ... -e LITELLM_MASTER_KEY="${MASTER_KEY}" ...
#   B) 直接写 config.yaml 的 general_settings.master_key（不推荐，易误入仓库）
```

## 3. sudo NOPASSWD 配置（部署脚本 shim-deploy.sh 依赖）

本包脚本已移除 sudo 密码机制，改为 `sudo -n` 免密执行。部署者需在每台机器为
部署用户配置 NOPASSWD（示例，按需收紧命令白名单）：

```bash
# 以 root 执行（visudo 追加）
echo 'deployuser ALL=(ALL) NOPASSWD: ALL' | sudo tee /etc/sudoers.d/deploy-nopasswd
sudo chmod 440 /etc/sudoers.d/deploy-nopasswd
```

## 4. 安全铁律

- 任何 key / password 一律不入本仓库、不入文档、不入 scripts/。
- 脚本统一通过 `"${VLLM_API_KEY:?VLLM_API_KEY is not set}"` fail-fast 注入。
- 轮换后立即用旧 key 打 `/v1/models` 应返回 401 验证失效。
