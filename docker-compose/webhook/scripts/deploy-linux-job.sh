#!/usr/bin/env bash
# 示例部署脚本：拉取代码 + 重启指定服务
# 由 webhook 容器调用，运行环境变量见 server.py 的 build_env()
#   GITLAB_REPO / GITLAB_BRANCH / GITLAB_AFTER / GITLAB_USER / GITLAB_COMMIT_TITLE ...
set -euo pipefail

REPO_DIR="${REPO_DIR:-/repos/linux-job}"
BRANCH="${GITLAB_BRANCH:-master}"

echo "==> 开始部署 $(date '+%F %T')"
echo "==> 仓库: ${GITLAB_REPO:-unknown}  分支: ${BRANCH}  提交: ${GITLAB_AFTER:-unknown}"
echo "==> 提交说明: ${GITLAB_COMMIT_TITLE:-}"

cd "$REPO_DIR"

# 容器内以 root 跑 git，宿主机目录属主不同会报 dubious ownership
git config --global --add safe.directory "$REPO_DIR" 2>/dev/null || true

echo "==> git fetch && reset --hard origin/${BRANCH}"
git fetch --all --prune
# 注意：这是"部署专用"的工作副本，本地改动会被丢弃；
#      如果要保留本地改动，改成 git pull --ff-only
git reset --hard "origin/${BRANCH}"

echo "==> 当前提交: $(git log -1 --pretty='%h %s (%an, %ad)' --date=short)"

# ------- 按需拉起需要更新的服务，不需要就删掉这一段 -------
# docker compose -f docker-compose/nginx/docker-compose.yml up -d
# docker compose -f docker-compose/nacos/docker-compose.yml up -d
# ----------------------------------------------------------

echo "==> 部署完成 $(date '+%F %T')"
