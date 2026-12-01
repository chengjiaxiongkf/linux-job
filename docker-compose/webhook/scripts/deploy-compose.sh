#!/usr/bin/env bash
# 通用脚本：拉代码 + 对传入的 compose 文件依次 up -d
# 用法（在 config.json 里通过 args 传入）：
#   "script": "/scripts/deploy-compose.sh",
#   "args": ["docker-compose/nginx/docker-compose.yml"]
set -euo pipefail

REPO_DIR="${REPO_DIR:-/repos/linux-job}"
BRANCH="${GITLAB_BRANCH:-master}"

if [ "$#" -eq 0 ]; then
  echo "用法: $0 <compose 文件相对路径> [更多文件...]" >&2
  exit 2
fi

echo "==> 开始部署 $(date '+%F %T')  分支=${BRANCH}"
cd "$REPO_DIR"
git config --global --add safe.directory "$REPO_DIR" 2>/dev/null || true

git fetch --all --prune
git reset --hard "origin/${BRANCH}"
echo "==> 当前提交: $(git log -1 --pretty='%h %s' )"

for f in "$@"; do
  if [ ! -f "$f" ]; then
    echo "!! 找不到 compose 文件: $f" >&2
    exit 3
  fi
  echo "==> docker compose -f $f up -d"
  docker compose -f "$f" up -d
done

echo "==> 部署完成 $(date '+%F %T')"
