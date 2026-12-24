#!/usr/bin/env bash
# ============================================================
# GX10 vLLM 节点一键安装脚本
# 用法:
#   sudo bash install.sh --role head   --ip 192.168.100.10 --head-ip 192.168.100.10 --peer root@192.168.100.11
#   sudo bash install.sh --role worker --ip 192.168.100.11 --head-ip 192.168.100.10 --peer root@192.168.100.10
# 可选参数:
#   --force   覆盖已有的 /etc/gx10-cluster-qwen36.conf（覆盖前自动备份）
#   --start   安装完成后立即启动本机服务
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROLE=""
IP=""
HEAD_IP=""
PEER_SSH=""
FORCE=0
START=0

usage() {
  cat <<'EOF'
用法: sudo bash install.sh --role head|worker --ip <本机IP> --head-ip <head IP> [--peer <user@ip>] [--force] [--start]

  --role      节点角色: head(主节点,提供API) 或 worker(从节点)
  --ip        本机集群通信 IP
  --head-ip   head 节点 IP（head 节点填自己的 IP）
  --peer      对端节点 ssh 地址，供 gx10-qwen36-ctl.sh 远程启停
  --force     覆盖已有 /etc/gx10-cluster-qwen36.conf
  --start     安装后立即启动本机服务
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --role)    ROLE="${2:-}"; shift 2 ;;
    --ip)      IP="${2:-}"; shift 2 ;;
    --head-ip) HEAD_IP="${2:-}"; shift 2 ;;
    --peer)    PEER_SSH="${2:-}"; shift 2 ;;
    --force)   FORCE=1; shift ;;
    --start)   START=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage; exit 1 ;;
  esac
done

[ "$(id -u)" -eq 0 ] || { echo "请用 sudo / root 执行" >&2; exit 1; }
case "$ROLE" in
  head|worker) ;;
  *) echo "必须指定 --role head 或 --role worker" >&2; usage; exit 1 ;;
esac
[ -n "$IP" ] || { echo "必须指定 --ip" >&2; exit 1; }
if [ "$ROLE" = "head" ] && [ -z "$HEAD_IP" ]; then
  HEAD_IP="$IP"
fi
[ -n "$HEAD_IP" ] || { echo "worker 节点必须指定 --head-ip" >&2; exit 1; }

echo "==== 1/4 安装启动脚本与 systemd 单元 ===="
install -d /usr/local/sbin
install -m 0755 "$SCRIPT_DIR/gx10-vllm-qwen36-run.sh" /usr/local/sbin/gx10-vllm-qwen36-run.sh
install -m 0644 "$SCRIPT_DIR/gx10-vllm-qwen36.service" /etc/systemd/system/gx10-vllm-qwen36.service
install -d /var/cache/gx10-vllm-qwen36

echo "==== 2/4 写入 /etc/gx10-cluster-qwen36.conf ===="
if [ -f /etc/gx10-cluster-qwen36.conf ] && [ "$FORCE" -ne 1 ]; then
  echo "已存在 /etc/gx10-cluster-qwen36.conf，保留原文件（需要按参数重写请加 --force）"
else
  if [ -f /etc/gx10-cluster-qwen36.conf ]; then
    cp -a /etc/gx10-cluster-qwen36.conf "/etc/gx10-cluster-qwen36.conf.bak.$(date +%Y%m%d%H%M%S)"
  fi
  install -m 0644 "$SCRIPT_DIR/gx10-cluster-qwen36.conf" /etc/gx10-cluster-qwen36.conf
  sed -i -E "s|^NODE_ROLE=.*|NODE_ROLE=${ROLE}|" /etc/gx10-cluster-qwen36.conf
  sed -i -E "s|^NODE_IP=.*|NODE_IP=${IP}|" /etc/gx10-cluster-qwen36.conf
  sed -i -E "s|^HEAD_IP=.*|HEAD_IP=${HEAD_IP}|" /etc/gx10-cluster-qwen36.conf
  sed -i -E "s|^PEER_SSH=.*|PEER_SSH=${PEER_SSH}|" /etc/gx10-cluster-qwen36.conf
  echo "已写入: NODE_ROLE=${ROLE} NODE_IP=${IP} HEAD_IP=${HEAD_IP} PEER_SSH=${PEER_SSH}"
fi

echo "==== 3/4 注册并设置开机自启 ===="
systemctl daemon-reload
systemctl enable gx10-vllm-qwen36.service

if [ "$START" -eq 1 ]; then
  echo "==== 4/4 启动本机服务 ===="
  systemctl restart gx10-vllm-qwen36.service
  systemctl --no-pager --lines=20 status gx10-vllm-qwen36.service || true
else
  echo "==== 4/4 跳过启动（未指定 --start）===="
fi

cat <<EOF

✅ 本机安装完成（role=${ROLE}）

下一步:
  1. 两台机器都执行: docker pull vllm/vllm-openai:latest
  2. 两台机器都执行: sudo bash download-model.sh
  3. 启动集群（先 worker 后 head，在任一台执行）:
       sudo bash gx10-qwen36-ctl.sh up
  4. 查看状态 / 日志:
       sudo bash gx10-qwen36-ctl.sh status
       sudo bash gx10-qwen36-ctl.sh logs
EOF
