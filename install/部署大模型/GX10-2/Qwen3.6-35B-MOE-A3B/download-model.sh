#!/usr/bin/env bash
# ============================================================
# 下载 Qwen3.6-35B-A3B-FP8 模型到本地目录（两台 GX10 都要执行）
# 用法:
#   sudo bash download-model.sh
#   HF_ENDPOINT=https://huggingface.co sudo -E bash download-model.sh   # 走官方源
# 默认使用 hf-mirror.com 镜像加速
# ============================================================
set -euo pipefail

CONF="${CONF:-/etc/gx10-cluster-qwen36.conf}"
if [ -f "$CONF" ]; then
  # shellcheck disable=SC1090
  source "$CONF"
fi

MODEL_ID="${MODEL_ID:-Qwen/Qwen3.6-35B-A3B-FP8}"
MODEL_DIR="${MODEL_DIR:-/home/admin/models/Qwen3.6-35B-A3B-FP8}"
HF_ENDPOINT="${HF_ENDPOINT:-https://hf-mirror.com}"
export HF_ENDPOINT

echo "模型: ${MODEL_ID}"
echo "目录: ${MODEL_DIR}"
echo "源  : ${HF_ENDPOINT}"

PARENT="$(dirname "$MODEL_DIR")"
mkdir -p "$PARENT"
AVAIL_KB="$(df -Pk "$PARENT" | awk 'NR==2 {print $4}')"
NEED_KB=$((70 * 1024 * 1024))
if [ "$AVAIL_KB" -lt "$NEED_KB" ]; then
  echo "磁盘空间不足: ${PARENT} 可用 $((AVAIL_KB / 1024 / 1024))GB，至少需要 70GB" >&2
  exit 1
fi

export PATH="$HOME/.local/bin:$PATH"
if ! command -v hf >/dev/null 2>&1 && ! command -v huggingface-cli >/dev/null 2>&1; then
  echo "未找到 hf / huggingface-cli，尝试安装 huggingface_hub[cli] ..."
  python3 -m pip install --user --ignore-installed -U "huggingface_hub[cli]" hf_transfer \
    || python3 -m pip install --break-system-packages --ignore-installed -U "huggingface_hub[cli]" hf_transfer
  export PATH="$HOME/.local/bin:$PATH"
fi

if python3 -c "import hf_transfer" >/dev/null 2>&1; then
  export HF_HUB_ENABLE_HF_TRANSFER=1
fi

mkdir -p "$MODEL_DIR"
if command -v hf >/dev/null 2>&1; then
  hf download "$MODEL_ID" --local-dir "$MODEL_DIR" --max-workers 8
else
  huggingface-cli download "$MODEL_ID" --local-dir "$MODEL_DIR" --max-workers 8
fi

echo "==== 校验下载结果 ===="
for f in config.json tokenizer_config.json; do
  if [ ! -f "${MODEL_DIR}/${f}" ]; then
    echo "下载不完整，缺少 ${MODEL_DIR}/${f}" >&2
    exit 1
  fi
done
if ! ls "${MODEL_DIR}"/*.safetensors >/dev/null 2>&1; then
  echo "下载不完整，未找到 *.safetensors" >&2
  exit 1
fi
du -sh "$MODEL_DIR"
echo "✅ 模型下载完成: ${MODEL_DIR}"
