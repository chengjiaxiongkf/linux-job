#!/usr/bin/env bash
# ============================================================
# GX10 双机集群启停控制
# 用法: sudo bash gx10-qwen36-ctl.sh {up|down|restart|status|logs}
# 依赖 /etc/gx10-cluster-qwen36.conf，对端操作通过 PEER_SSH 执行 systemctl
# ============================================================
set -euo pipefail

CONF=/etc/gx10-cluster-qwen36.conf
if [ ! -f "$CONF" ]; then
  echo "缺少配置文件 $CONF，先执行 install.sh" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "$CONF"

SERVICE=gx10-vllm-qwen36.service
ACTION="${1:-}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-1800}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)

local_svc() { systemctl "$@" "$SERVICE"; }

remote_svc() {
  [ -n "${PEER_SSH:-}" ] || return 0
  # 对端是 root 直接 systemctl；普通用户走 sudo -n（需配置免密 sudo）
  ssh "${SSH_OPTS[@]}" "$PEER_SSH" "if [ \"\$(id -u)\" -eq 0 ]; then systemctl $* $SERVICE; else sudo -n systemctl $* $SERVICE; fi"
}

wait_ready() {
  local url="http://${HEAD_IP}:${API_PORT}/health"
  local deadline=$(( $(date +%s) + WAIT_TIMEOUT ))
  echo "等待 ${url} 就绪（最长 ${WAIT_TIMEOUT}s，首次加载模型较慢）..."
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if curl -fsS --max-time 3 "$url" >/dev/null 2>&1; then
      echo "✅ head 已就绪: http://${HEAD_IP}:${API_PORT}/v1"
      return 0
    fi
    sleep 5
  done
  echo "⚠️  ${WAIT_TIMEOUT}s 内未就绪，查看日志: journalctl -u ${SERVICE} -n 200 --no-pager" >&2
  return 1
}

do_up() {
  if [ "$NODE_ROLE" = "head" ]; then
    if [ -n "${PEER_SSH:-}" ]; then
      echo "1) 启动 worker (${PEER_SSH}) ..."
      remote_svc start || echo "⚠️  远程启动 worker 失败，请到 worker 上手动 systemctl start ${SERVICE}"
    else
      echo "⚠️  未配置 PEER_SSH，请先到 worker 节点手动: systemctl start ${SERVICE}"
    fi
    sleep 3
    echo "2) 启动 head (本机) ..."
    local_svc start
  else
    echo "1) 启动 worker (本机) ..."
    local_svc start
    sleep 3
    if [ -n "${PEER_SSH:-}" ]; then
      echo "2) 启动 head (${PEER_SSH}) ..."
      remote_svc start || echo "⚠️  远程启动 head 失败，请到 head 上手动 systemctl start ${SERVICE}"
    else
      echo "⚠️  未配置 PEER_SSH，请到 head 节点手动: systemctl start ${SERVICE}"
    fi
  fi
  wait_ready
}

do_down() {
  if [ "$NODE_ROLE" = "head" ]; then
    echo "1) 停止 head (本机) ..."
    local_svc stop || true
    if [ -n "${PEER_SSH:-}" ]; then
      echo "2) 停止 worker (${PEER_SSH}) ..."
      remote_svc stop || true
    fi
  else
    if [ -n "${PEER_SSH:-}" ]; then
      echo "1) 停止 head (${PEER_SSH}) ..."
      remote_svc stop || true
    fi
    echo "2) 停止 worker (本机) ..."
    local_svc stop || true
  fi
  echo "已停止"
}

do_status() {
  echo "== 本机 (role=${NODE_ROLE}, ip=${NODE_IP}) =="
  systemctl is-active "$SERVICE" || true
  docker ps --filter "name=vllm-" --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' || true
  if [ -n "${PEER_SSH:-}" ]; then
    echo "== 对端 (${PEER_SSH}) =="
    ssh "${SSH_OPTS[@]}" "$PEER_SSH" \
      "(systemctl is-active ${SERVICE} || sudo -n systemctl is-active ${SERVICE} || true); docker ps --filter name=vllm- --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'" \
      || echo "ssh 连接失败"
  fi
  echo "== API 健康检查 =="
  if curl -fsS --max-time 5 "http://${HEAD_IP}:${API_PORT}/health" >/dev/null 2>&1; then
    echo "http://${HEAD_IP}:${API_PORT}/health -> OK"
  else
    echo "http://${HEAD_IP}:${API_PORT}/health -> 未就绪"
  fi
}

case "$ACTION" in
  up)      do_up ;;
  down)    do_down ;;
  restart) do_down; sleep 3; do_up ;;
  status)  do_status ;;
  logs)    journalctl -u "$SERVICE" -n "${2:-200}" -f ;;
  *)
    echo "用法: $0 {up|down|restart|status|logs}" >&2
    exit 1
    ;;
esac
