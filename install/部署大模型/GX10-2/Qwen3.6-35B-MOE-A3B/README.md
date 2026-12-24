# GX10 双机部署 Qwen3.6-35B-A3B-FP8（vLLM）

两台 GX10（GB10，统一内存）通过 vLLM 多节点 + TP=2 部署 `Qwen/Qwen3.6-35B-A3B-FP8`：
Gated DeltaNet + Gated Attention MoE 架构，`qwen3_next_mtp` MTP 投机解码，KV Cache 用 `fp8`，
parser 用 Qwen3 系的 `qwen3` / `qwen3_coder`（不能用 Qwen4 的 `qwen4`）。

使用独立服务名 `gx10-vllm-qwen36.service` + `/etc/gx10-cluster-qwen36.conf` + `/usr/local/sbin/gx10-vllm-qwen36-run.sh`，
容器 `vllm-qwen36-head/worker`、端口 `8002/29502`，与 Qwen4（8001/29501）、旧 flash-next（8000/25000）互不冲突。

## 文件说明

| 文件 | 安装位置 | 说明 |
| --- | --- | --- |
| `gx10-cluster-qwen36.conf` | `/etc/gx10-cluster-qwen36.conf` | 集群配置（两台各一份，仅角色/IP/对端不同） |
| `gx10-vllm-qwen36-run.sh` | `/usr/local/sbin/gx10-vllm-qwen36-run.sh` | 按角色拼参数并 `docker run` 启动容器 |
| `gx10-vllm-qwen36.service` | `/etc/systemd/system/gx10-vllm-qwen36.service` | systemd 单元 |
| `install.sh` | — | 一键安装上述三个文件并 enable 服务 |
| `download-model.sh` | — | 下载模型到 `/home/admin/models/Qwen3.6-35B-A3B-FP8`（两台都要跑） |
| `gx10-qwen36-ctl.sh` | — | 集群 `up/down/restart/status/logs`，通过 ssh 联动对端 |

## 架构

```
        client
          │  :8002
┌─────────▼─────────┐        :29502 (NCCL/Gloo)        ┌───────────────────┐
│ head  10.10.0.1     │◄──────────────────────────────►│ worker 10.10.0.2    │
│ vllm-qwen36-head    │                                │ vllm-qwen36-worker  │
│ TP=2, HTTP API      │                                │ TP=2, 只参与计算      │
└────────────────────┘                                └───────────────────┘
```

- 容器名：`vllm-qwen36-head` / `vllm-qwen36-worker`，`--network host`，日志走 journald。
- 模型目录 `/home/admin/models/Qwen3.6-35B-A3B-FP8` 两台路径一致，只读挂载进容器。
- 启动顺序：**先 worker，再 head**。
- 与 Qwen4 同机共存时注意内存：两套同时加载大概率放不下，实际基本二选一运行。

## 前置条件

1. 两台 GX10 已装好 Docker + NVIDIA 容器运行时，且能 `docker run --gpus all`。
2. 两台机器 CX-7 直连互通：head `10.10.0.1` / worker `10.10.0.2`（网卡 `enp1s0f0np0`，RDMA 设备 `rocep1s0f0`）。
3. 两台机器模型目录一致（`/home/admin/models/Qwen3.6-35B-A3B-FP8`），磁盘留足空间（FP8 权重约 35GB+，建议 70GB 以上）。
4. 镜像需要 `vllm >= 0.19.0`（默认 `vllm/vllm-openai:latest`）；若镜像没有 `--headless` 则把 `WORKER_HEADLESS=0`。

## 部署步骤

### 1. 两台机器拉镜像

```bash
docker pull vllm/vllm-openai:latest
```

### 2. 两台机器下载模型

```bash
sudo bash download-model.sh
# 走官方源（默认走 hf-mirror.com 镜像）:
# sudo -E HF_ENDPOINT=https://huggingface.co bash download-model.sh
```

### 3. 安装（两台分别执行）

```bash
# head 节点 (gx10-de43)
sudo bash install.sh --role head   --ip 10.10.0.1 --head-ip 10.10.0.1 --peer admin@10.10.0.2

# worker 节点 (gx10-7510)
sudo bash install.sh --role worker --ip 10.10.0.2 --head-ip 10.10.0.1 --peer admin@10.10.0.1
```

`install.sh` 会安装脚本/单元/配置、`daemon-reload` 并 enable。已有 `/etc/gx10-cluster-qwen36.conf`
默认保留（加 `--force` 才覆盖，覆盖前自动备份）。

### 4. 启动

先 worker 再 head（两台分别执行最稳）：

```bash
# worker 上
sudo systemctl start gx10-vllm-qwen36.service
# head 上
sudo systemctl start gx10-vllm-qwen36.service
```

或配置好 ssh 免密后用 `sudo bash gx10-qwen36-ctl.sh up`（同样先 worker 后 head，并等待 `/health`）。

### 5. 验证

```bash
curl -s http://10.10.0.1:8002/v1/models

curl -s http://10.10.0.1:8002/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "qwen3.6-35b-a3b",
    "messages": [{"role": "user", "content": "用一句话介绍你自己"}],
    "temperature": 1.0,
    "top_p": 0.95
  }'
```

如需 API Key，在 `/etc/gx10-cluster-qwen36.conf` 加：

```
VLLM_EXTRA_ARGS=--api-key sk-你的密钥
```

## 配置说明（/etc/gx10-cluster-qwen36.conf）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `NODE_ROLE` | `head` | `head` / `worker` |
| `NODE_IP` / `HEAD_IP` | `192.168.100.10` | 按实际改为 `10.10.0.1` / `10.10.0.2` |
| `NCCL_IFNAME` | `enp1s0f0np0` | 带 10.10.0.x 的 CX-7 网卡 |
| `NCCL_IB_HCA` | `rocep1s0f0` | 对应 RDMA 设备 |
| `VLLM_IMAGE` | `vllm/vllm-openai:latest` | 需支持 Qwen3.6（vllm>=0.19.0） |
| `MODEL_ID` | `Qwen/Qwen3.6-35B-A3B-FP8` | Hugging Face 模型 |
| `MAX_MODEL_LEN` | `262144` | 上下文长度，默认原生最大 256K；OOM 时下调 |
| `KV_CACHE_DTYPE` | `fp8` | KV Cache 精度 |
| `SPECULATIVE_CONFIG` | `qwen3_next_mtp` 2 tokens | MTP 投机解码 |
| `TOOL_CALL_PARSER` | `qwen3_coder` | 工具调用 parser |
| `REASONING_PARSER` | `qwen3` | 思考解析器 |
| `WORKER_HEADLESS` | `1` | worker 加 `--headless` |
| `VLLM_EXTRA_ARGS` | 空 | 追加参数，如 `--api-key xxx`、`--language-model-only` |

## 排障

- **卡在 `distributed_init_method=...backend=nccl`**：NCCL 没绑对网卡，确认 `NCCL_IFNAME=enp1s0f0np0`、`NCCL_IB_HCA=rocep1s0f0`。
- **模型加载慢/显存不涨**：先看 `docker ps -a | grep vllm-qwen36` 和 `journalctl -u gx10-vllm-qwen36 -n 100`，head 的 600s 前端超时说明 worker 没连上或 NCCL 卡住。
- **parser 报错或输出乱**：确认没有用 `qwen4` parser，应为 `qwen3` / `qwen3_coder`。
- **OOM**：降低 `MAX_MODEL_LEN`（如 `65536`）或 `GPU_MEM_UTIL`（如 `0.65`）。
- **只想跑文本**：`VLLM_EXTRA_ARGS=--language-model-only` 跳过视觉编码器。
