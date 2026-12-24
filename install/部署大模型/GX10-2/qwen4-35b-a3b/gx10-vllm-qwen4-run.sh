#!/usr/bin/env bash
# ============================================================
# GX10 vLLM 节点启动脚本（安装到 /usr/local/sbin/gx10-vllm-qwen4-run.sh）
# 由 systemd(gx10-vllm-qwen4.service) 调用，按 /etc/gx10-cluster-qwen4.conf 的 NODE_ROLE
# 启动 head 或 worker 容器
# ============================================================
set -euo pipefail

CONF=/etc/gx10-cluster-qwen4.conf
if [ ! -f "$CONF" ]; then
  echo "缺少配置文件 $CONF" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "$CONF"

: "${NODE_ROLE:?NODE_ROLE 未配置}"
case "$NODE_ROLE" in
  head)   NODE_RANK=0 ;;
  worker) NODE_RANK=1 ;;
  *) echo "NODE_ROLE 只能是 head 或 worker，当前: $NODE_ROLE" >&2; exit 1 ;;
esac

CONTAINER_NAME="vllm-qwen4-${NODE_ROLE}"
log() { echo "[gx10-vllm-qwen4][$(date '+%F %T')] $*"; }

command -v docker >/dev/null 2>&1 || { echo "未找到 docker" >&2; exit 1; }
if ! docker image inspect "$VLLM_IMAGE" >/dev/null 2>&1; then
  echo "镜像 $VLLM_IMAGE 不存在，先执行: docker pull $VLLM_IMAGE" >&2
  exit 1
fi
if [ ! -f "${MODEL_DIR}/config.json" ]; then
  echo "模型目录不完整: ${MODEL_DIR}（先执行 download-model.sh）" >&2
  exit 1
fi

mkdir -p /var/cache/gx10-vllm-qwen4

# 清理本部署同名残留容器（只动 vllm-qwen4-*，不影响旧 flash-next 的 vllm-head/vllm-worker）
docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true

cleanup() {
  if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    log "停止容器 $CONTAINER_NAME ..."
    docker stop -t 60 "$CONTAINER_NAME" >/dev/null 2>&1 || true
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

DOCKER_ARGS=(
  --rm
  --name "$CONTAINER_NAME"
  --gpus all
  --ipc host
  --network host
  --ulimit memlock=-1
  --ulimit stack=67108864
  -v "${MODEL_DIR}:${MODEL_DIR}:ro"
  -v /var/cache/gx10-vllm-qwen4:/root/.cache
  -e "VLLM_HOST_IP=${NODE_IP}"
  -e "VLLM_PLE_CPU_OFFLOAD=${VLLM_PLE_CPU_OFFLOAD:-1}"
  -e "VLLM_PLE_OFFLOAD_READY_TIMEOUT=${VLLM_PLE_OFFLOAD_READY_TIMEOUT:-1800}"
  -e "VLLM_USE_RUST_FRONTEND=${VLLM_USE_RUST_FRONTEND:-1}"
  -e "HF_HUB_OFFLINE=${HF_HUB_OFFLINE:-1}"
  -e "TRANSFORMERS_OFFLINE=${TRANSFORMERS_OFFLINE:-1}"
)

if [ -n "${NCCL_IFNAME:-}" ]; then
  DOCKER_ARGS+=(
    -e "NCCL_SOCKET_IFNAME=${NCCL_IFNAME}"
    -e "GLOO_SOCKET_IFNAME=${NCCL_IFNAME}"
  )
fi
if [ -n "${NCCL_IB_HCA:-}" ]; then
  DOCKER_ARGS+=(-e "NCCL_IB_HCA=${NCCL_IB_HCA}")
fi
if [ -n "${NCCL_IB_DISABLE:-}" ]; then
  DOCKER_ARGS+=(-e "NCCL_IB_DISABLE=${NCCL_IB_DISABLE}")
fi
if [ -n "${NCCL_DEBUG:-}" ]; then
  DOCKER_ARGS+=(-e "NCCL_DEBUG=${NCCL_DEBUG}")
fi
# RDMA/IB 设备存在时透传给容器（ConnectX-7 互联）
if [ -d /dev/infiniband ]; then
  DOCKER_ARGS+=(--device /dev/infiniband)
fi

# 注意：vllm/vllm-openai 镜像的 entrypoint 就是 `vllm serve`，这里直接跟模型和参数
VLLM_ARGS=(
  "$MODEL_DIR"
  --served-model-name "$SERVED_MODEL_NAME"
  --trust-remote-code
  --enable-prefix-caching
  --max-model-len "$MAX_MODEL_LEN"
  --disable-flashinfer-autotune
  --kv-cache-dtype "$KV_CACHE_DTYPE"
  --attention-config.indexer_kv_dtype "$INDEXER_KV_DTYPE"
  --enable-auto-tool-choice
  --tool-call-parser qwen4
  --reasoning-parser qwen4
  --speculative-config "$SPECULATIVE_CONFIG"
  --gpu-memory-utilization "$GPU_MEM_UTIL"
  --tensor-parallel-size "$TP_SIZE"
  --nnodes "$NNODES"
  --node-rank "$NODE_RANK"
  --master-addr "$HEAD_IP"
  --master-port "$MASTER_PORT"
)

if [ "$NODE_ROLE" = "head" ]; then
  VLLM_ARGS+=(--host 0.0.0.0 --port "$API_PORT")
else
  if [ "${WORKER_HEADLESS:-1}" = "1" ]; then
    VLLM_ARGS+=(--headless)
  fi
fi

if [ -n "${VLLM_EXTRA_ARGS:-}" ]; then
  read -r -a _extra <<< "$VLLM_EXTRA_ARGS"
  VLLM_ARGS+=("${_extra[@]}")
fi

log "role=${NODE_ROLE} rank=${NODE_RANK} ip=${NODE_IP} head=${HEAD_IP}:${MASTER_PORT}"
log "model=${MODEL_DIR} image=${VLLM_IMAGE} max_len=${MAX_MODEL_LEN} tp=${TP_SIZE}"

docker run "${DOCKER_ARGS[@]}" "$VLLM_IMAGE" "${VLLM_ARGS[@]}"
