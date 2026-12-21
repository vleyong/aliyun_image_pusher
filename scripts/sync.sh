#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

DRY_RUN=false
CLI_IMAGES_FILE=""
ENV_FILE="${ENV_FILE:-$ROOT_DIR/.env}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  -f, --file <path>   指定镜像清单文件（本地默认优先 images.local.txt，否则 images.txt）
  -e, --env <path>    指定 .env 文件路径（默认: ./.env）
  -n, --dry-run       仅预览解析与目标镜像名，不实际执行 skopeo copy 和 Webhook
  -h, --help          显示帮助信息
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--file)
      CLI_IMAGES_FILE="$2"
      shift 2
      ;;
    -e|--env)
      ENV_FILE="$2"
      shift 2
      ;;
    -n|--dry-run)
      DRY_RUN=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "未知参数: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

# 本地运行时自动加载 .env（GitHub Actions 环境下直接使用 Secrets 注入的环境变量）
if [[ -z "${GITHUB_ACTIONS:-}" && -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

# 确定镜像清单文件
if [[ -n "$CLI_IMAGES_FILE" ]]; then
  IMAGES_FILE="$CLI_IMAGES_FILE"
elif [[ -n "${IMAGES_FILE:-}" ]]; then
  :
elif [[ -z "${GITHUB_ACTIONS:-}" && -f "$ROOT_DIR/images.local.txt" ]]; then
  IMAGES_FILE="$ROOT_DIR/images.local.txt"
else
  IMAGES_FILE="$ROOT_DIR/images.txt"
fi

if [[ ! -f "$IMAGES_FILE" ]]; then
  echo "错误：找不到镜像清单文件: $IMAGES_FILE" >&2
  exit 1
fi

# 校验必填环境变量（dry-run 允许使用占位值预览）
if [[ "$DRY_RUN" == false ]]; then
  for var in ALIYUN_REGISTRY ALIYUN_NAME_SPACE ALIYUN_REGISTRY_USER ALIYUN_REGISTRY_PASSWORD; do
    if [[ -z "${!var:-}" ]]; then
      echo "错误：缺少必填环境变量 $var，请在 .env 或 GitHub Secrets 中配置。" >&2
      exit 1
    fi
  done
else
  ALIYUN_REGISTRY="${ALIYUN_REGISTRY:-registry.example.com}"
  ALIYUN_NAME_SPACE="${ALIYUN_NAME_SPACE:-namespace}"
fi

# 选择 skopeo 执行方式：优先本地 skopeo，其次 Docker 镜像
run_skopeo() {
  if command -v skopeo >/dev/null 2>&1; then
    skopeo "$@"
  elif command -v docker >/dev/null 2>&1; then
    docker run --rm quay.io/skopeo/stable:latest "$@"
  else
    echo "错误：未找到 skopeo，也未找到 docker。请先安装 skopeo（如 sudo apt install -y skopeo）。" >&2
    exit 1
  fi
}

echo ">>> 使用镜像清单: $IMAGES_FILE"

SYNC_SUMMARY=""
SUCCESS_COUNT=0
FAILURE_COUNT=0

# 源仓库凭据（可选）
SRC_CREDS=()
if [[ -n "${DOCKERHUB_USER:-}" && -n "${DOCKERHUB_TOKEN:-}" ]]; then
  SRC_CREDS=(--src-creds "$DOCKERHUB_USER:$DOCKERHUB_TOKEN")
fi

while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%$'\r'}"
  [[ -z "${line// }" ]] && continue
  [[ "$line" =~ ^[[:space:]]*# ]] && continue

  # 支持写法：--platform=linux/arm64 nginx:1.27
  # 不写平台时默认 linux/amd64
  arch="amd64"
  if [[ "$line" =~ --platform=([^[:space:]]+) ]]; then
    arch="${BASH_REMATCH[1]##*/}"
  fi

  raw_image=$(echo "$line" | awk '{print $NF}')
  full_image="${raw_image%%@*}"
  image_name_tag=$(echo "$full_image" | awk -F'/' '{print $NF}')

  # 去掉 Docker Hub 的默认前缀，官方镜像（node、nginx、elasticsearch）不加任何前缀
  #   node:18-alpine                -> node:18-alpine
  #   openmetadata/server:2.0.1     -> openmetadata_server:2.0.1
  path="${full_image#docker.io/}"
  path="${path#library/}"
  if [[ "$path" == *"/"* ]]; then
    org_part=$(echo "$path" | sed "s|/${image_name_tag}||" | tr '/' '_')
    repo_base="${org_part}_${image_name_tag}"
  else
    repo_base="${image_name_tag}"
  fi

  # 非 amd64 的镜像在名字里加上架构后缀，避免和 amd64 版本互相覆盖
  suffix=""
  [[ "$arch" != "amd64" ]] && suffix="-${arch}"

  new_repo_name="${repo_base}${suffix}"
  target_image="$ALIYUN_REGISTRY/$ALIYUN_NAME_SPACE/$new_repo_name"

  if [[ "$DRY_RUN" == true ]]; then
    echo ">>> [DRY-RUN] $full_image ($arch) -> $target_image"
    continue
  fi

  # 目标已存在则跳过
  if run_skopeo inspect --creds "$ALIYUN_REGISTRY_USER:$ALIYUN_REGISTRY_PASSWORD" \
       "docker://$target_image" >/dev/null 2>&1; then
    echo ">>> Skip: $new_repo_name"
    continue
  fi

  echo ">>> Copy: $full_image ($arch) -> $new_repo_name"
  # 仓库到仓库直接复制，不解压、不落 Docker 存储
  if run_skopeo copy --retry-times 3 \
       --override-os linux --override-arch "$arch" \
       "${SRC_CREDS[@]}" \
       --dest-creds "$ALIYUN_REGISTRY_USER:$ALIYUN_REGISTRY_PASSWORD" \
       "docker://$full_image" "docker://$target_image"; then
    SYNC_SUMMARY="${SYNC_SUMMARY}\n✨ ${new_repo_name}"
    SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
  else
    SYNC_SUMMARY="${SYNC_SUMMARY}\n🚨 ${new_repo_name} (推送失败)"
    FAILURE_COUNT=$((FAILURE_COUNT + 1))
  fi
done < "$IMAGES_FILE"

if [[ "$DRY_RUN" == true ]]; then
  echo ">>> [DRY-RUN] 预览完成。"
  exit 0
fi

# 导出给 GitHub Actions 后续步骤（如存在）
if [[ -n "${GITHUB_ENV:-}" ]]; then
  {
    echo "SUCCESS_COUNT=$SUCCESS_COUNT"
    echo "FAILURE_COUNT=$FAILURE_COUNT"
    echo "SYNC_RESULT<<EOF"
    echo -e "$SYNC_SUMMARY"
    echo "EOF"
  } >> "$GITHUB_ENV"
else
  # 本地运行：直接发送 Webhook 通知（如已配置 WEBHOOK_URL）
  echo ">>> 同步统计: 成功 $SUCCESS_COUNT | 失败 $FAILURE_COUNT"
  if [[ -n "${WEBHOOK_URL:-}" ]]; then
    if [[ "$FAILURE_COUNT" -gt 0 ]]; then
      TITLE="❌ 阿里云镜像同步失败"
      CONTENT="⚠️ 警告：有 $FAILURE_COUNT 个镜像同步出现异常，请及时检查。"
    elif [[ "$SUCCESS_COUNT" -gt 0 ]]; then
      TITLE="✅ 阿里云镜像同步成功"
      CONTENT="本次新增同步镜像如下："
    else
      TITLE="☕ 同步任务完成 (无新镜像)"
      CONTENT="检测到 $(basename "$IMAGES_FILE") 中暂无新镜像需要同步。"
    fi

    SUMMARY_RENDERED="$(echo -e "$SYNC_SUMMARY")"
    RAW_TEXT=$(cat <<EOF
$TITLE
━━━━━━━━━━━━━━━━
$CONTENT
$SUMMARY_RENDERED

📊 统计: 成功 $SUCCESS_COUNT | 失败 $FAILURE_COUNT
🖥️ 来源: 本地服务器 ($(hostname))
EOF
    )
    JSON_PAYLOAD=$(jq -n --arg msg "$RAW_TEXT" '{"msg_type":"text","content":{"text":$msg}}')
    curl -sS -X POST -H "Content-Type: application/json" -d "$JSON_PAYLOAD" "$WEBHOOK_URL" || true
  fi
fi

# 有失败时返回非 0，方便 CI/本地脚本识别
[[ "$FAILURE_COUNT" -eq 0 ]]
