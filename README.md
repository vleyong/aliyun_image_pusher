# Aliyun Image Pusher

### 基于 Skopeo 的镜像同步工具（支持 GitHub Actions 与本地服务器运行）

本项目是一个轻量级的镜像中转工具，旨在将 Docker Hub 等源仓库的镜像自动同步至阿里云容器镜像服务（ACR），解决国内环境拉取镜像慢的问题。

## ✨ 核心特性

1. **仓库到仓库直传（Skopeo）**：
   - 使用 `skopeo copy` 直接在源仓库与目标仓库之间复制，不经过本地 Docker 存储、无需解压，几乎不占用磁盘空间，轻松支持数 GB 级大型镜像。
2. **命名空间隔离与官方镜像简化**：
   - 带组织名的镜像自动映射为 `组织名_镜像名:标签`（如 `openmetadata/server:2.1.1` → `openmetadata_server:2.1.1`），避免不同组织同名镜像冲突。
   - Docker Hub 官方镜像（自动去除 `docker.io/` 与 `library/` 前缀）保留简洁名称（如 `mysql:8.0` → `mysql:8.0`）。
3. **多架构支持**：
   - 默认同步 `linux/amd64`，也支持通过 `--platform=linux/arm64` 指定其他架构；非 `amd64` 镜像会自动追加 `-<arch>` 后缀（如 `nginx:1.27-arm64`），避免覆盖 `amd64` 版本。
4. **智能增量同步**：
   - 通过 `skopeo inspect` 探测目标仓库，**已存在的镜像自动跳过**，避免重复推送。
5. **Webhook 通知**：
   - 支持飞书 / 企微 Webhook，同步完成后自动推送统计结果与新增镜像清单。
6. **支持本地服务器私有运行**：
   - 可在自有服务器通过 `.env` + `images.local.txt`（均已加入 `.gitignore`）直接运行 `scripts/sync.sh`，无需向公开仓库提交即可私有同步镜像。

---

## 🚀 快速使用

### 方式一：GitHub Actions 自动同步

#### 1. 配置 Secrets

在 GitHub 仓库的 `Settings` -> `Secrets and variables` -> `Actions` 中添加：

- `ALIYUN_REGISTRY`：阿里云仓库地址（如 `registry.cn-hangzhou.aliyuncs.com`）
- `ALIYUN_NAME_SPACE`：命名空间
- `ALIYUN_REGISTRY_USER`：阿里云镜像服务用户名
- `ALIYUN_REGISTRY_PASSWORD`：阿里云镜像服务访问令牌 / 密码
- `DOCKERHUB_USER`：（可选）Docker Hub 用户名，避免匿名拉取限流
- `DOCKERHUB_TOKEN`：（可选）Docker Hub Access Token
- `WEBHOOK_URL`：（可选）飞书 / 企微机器人 Webhook 地址

#### 2. 编辑镜像列表

修改 `images.txt` 文件，每行填入一个镜像地址（支持 `#` 注释与 `--platform=`）：

```text
# 官方镜像保留简洁名称：mysql:8.0
mysql:8.0

# 组织镜像自动转为：openmetadata_server:2.1.1
openmetadata/server:2.1.1

# 指定架构（非 amd64 自动追加后缀）：nginx:1.27-arm64
--platform=linux/arm64 nginx:1.27
```

#### 3. 执行同步

- **自动触发**：修改并提交 `images.txt` 到 `main` 分支后，工作流会自动运行。
- **手动触发**：在 `Actions` 页面点击 `Run workflow`。

---

### 方式二：本地服务器私有运行（不提交到公开仓库）

适合个人高频推送镜像，既保护隐私又不会打扰仓库订阅者：

```bash
# 1. 复制环境变量模板并填入你自己的凭据（.env 已被 .gitignore 忽略）
cp .env.example .env
vim .env

# 2. 创建私有镜像清单（images.local.txt 已被 .gitignore 忽略）
cat <<'EOF' > images.local.txt
nginx:1.27
--platform=linux/arm64 alpine:3.20
EOF

# 3. 先预览目标镜像名（不会实际推送）
./scripts/sync.sh --dry-run

# 4. 正式执行同步（优先使用本地 skopeo，未安装时自动回退到 Docker 版 skopeo）
./scripts/sync.sh
```

---

## 📝 命名转换规则参考

| 源镜像配置 | 阿里云仓库名 (ACR) |
| --- | --- |
| `mysql:8.0` | `mysql:8.0` |
| `docker.io/library/nginx:1.27` | `nginx:1.27` |
| `openmetadata/server:2.1.1` | `openmetadata_server:2.1.1` |
| `--platform=linux/arm64 nginx:1.27` | `nginx:1.27-arm64` |
| `ghcr.io/org/app:1.0` | `ghcr.io_org_app:1.0` |
