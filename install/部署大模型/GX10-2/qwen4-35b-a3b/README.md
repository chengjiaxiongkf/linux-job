# GX10 双机部署 Qwen4-35B-A3B-FP8（vLLM）

两台 GX10（GB10，统一内存）通过 vLLM 多节点 + TP=2 部署 `Qwen/Qwen4-35B-A3B-FP8`：
PLE（N-gram）表常驻主机内存（`VLLM_PLE_CPU_OFFLOAD=1`），KV Cache 用 `fp8`
（GX10 是 SM121，NVFP4 KV Cache 需要给 FlashInfer 打 SM121a 补丁，先稳跑 fp8），
开启 MTP 投机解码。

使用独立服务名 `gx10-vllm-qwen4.service` + `/etc/gx10-cluster-qwen4.conf` + `/usr/local/sbin/gx10-vllm-qwen4-run.sh`，
容器 `vllm-qwen4-head/worker`、端口 `8001/29501`，与旧的 `gx10-vllm.service`（Qwen3.8-Flash-Next）互不冲突，可同时存在。

## 文件说明

| 文件 | 安装位置 | 说明 |
| --- | --- | --- |
| `gx10-cluster-qwen4.conf` | `/etc/gx10-cluster-qwen4.conf` | 集群配置（两台各一份，仅角色/IP/对端不同） |
| `gx10-vllm-qwen4-run.sh` | `/usr/local/sbin/gx10-vllm-qwen4-run.sh` | 按角色拼参数并 `docker run` 启动容器 |
| `gx10-vllm-qwen4.service` | `/etc/systemd/system/gx10-vllm-qwen4.service` | systemd 单元 |
| `install.sh` | — | 一键安装上述三个文件并 enable 服务 |
| `download-model.sh` | — | 下载模型到 `/home/admin/models/Qwen4-35B-A3B-FP8`（两台都要跑） |
| `gx10-qwen4-ctl.sh` | — | 集群 `up/down/restart/status/logs`，通过 ssh 联动对端 |

## 架构

```
        client
          │  :8001
┌─────────▼─────────┐        :29501 (NCCL/Gloo)        ┌───────────────────┐
│ head  192.168.100.10 │◄──────────────────────────────►│ worker 192.168.100.11 │
│ vllm-qwen4-head (r0)│                                │ vllm-qwen4-worker (r1, --headless)│
│ TP=2, HTTP API      │                                │ TP=2, 只参与计算      │
└────────────────────┘                                └───────────────────┘
```

- 容器名：`vllm-qwen4-head` / `vllm-qwen4-worker`，`--network host`，日志走 journald。
- 独立命名：旧部署（`gx10-vllm.service`、容器 `vllm-head/vllm-worker`、API 8000、master 25000）完全不受影响。
- 模型目录 `/home/admin/models/Qwen4-35B-A3B-FP8` 两台路径一致，只读挂载进容器。
- 启动顺序：**先 worker，再 head**（`gx10-qwen4-ctl.sh up` 已处理）。

## 前置条件

1. 两台 GX10 已装好 Docker + NVIDIA 容器运行时，且能 `docker run --gpus all`。
2. 两台机器网络互通（建议走 ConnectX-7 互联或同网段管理口），确认 IP 和网卡名：`ip -br addr`。
3. 两台机器模型目录一致（`/home/admin/models/Qwen4-35B-A3B-FP8`），FP8 检查点约 60GB，磁盘至少留 70GB。
4. 若要用 `gx10-qwen4-ctl.sh` 远程启停：配置好到对端的 ssh 免密（默认 `root@<ip>`），
   对端用该账号执行 `systemctl`。

## 部署步骤

### 1. 两台机器拉镜像

```bash
docker pull vllm/vllm-openai:qwen4
```

### 2. 两台机器下载模型

```bash
sudo bash download-model.sh
# 走官方源（默认走 hf-mirror.com 镜像）:
# sudo -E HF_ENDPOINT=https://huggingface.co bash download-model.sh
```

### 3. 与旧部署共存

新部署使用独立服务名/配置/容器名/端口，不会动旧的 `gx10-vllm.service`。
如果旧 flash-next 还在跑并占用资源（内存/显存），按需手动停掉：

```bash
sudo systemctl disable --now gx10-vllm.service
```

### 4. 安装（两台分别执行）

```bash
# head 节点
sudo bash install.sh --role head   --ip 192.168.100.10 --head-ip 192.168.100.10 --peer root@192.168.100.11

# worker 节点
sudo bash install.sh --role worker --ip 192.168.100.11 --head-ip 192.168.100.10 --peer root@192.168.100.10
```

`install.sh` 会安装脚本/单元/配置、`daemon-reload` 并 enable。已有 `/etc/gx10-cluster-qwen4.conf`
默认保留（加 `--force` 才覆盖，覆盖前自动备份）。

### 5. 启动

在任意一台执行（或分别在两台按先 worker 后 head 的顺序 `systemctl start gx10-vllm-qwen4`）：

```bash
sudo bash gx10-qwen4-ctl.sh up
```

首次启动会等待 `/health` 就绪，最长 30 分钟（模型加载 + CUDA graph 捕获较慢）。

### 6. 验证

```bash
curl http://192.168.100.10:8001/v1/models

curl http://192.168.100.10:8001/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "qwen4-35b-a3b",
    "messages": [{"role": "user", "content": "用一句话介绍你自己"}],
    "temperature": 1.0,
    "top_p": 0.95
  }'
```

## 配置说明（/etc/gx10-cluster-qwen4.conf）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `NODE_ROLE` | `head` | `head` / `worker` |
| `NODE_IP` | `192.168.100.10` | 本机集群通信 IP，同时作为 `VLLM_HOST_IP` |
| `HEAD_IP` | `192.168.100.10` | head IP（两台都填它） |
| `PEER_SSH` | `root@192.168.100.11` | 对端 ssh，仅 `gx10-qwen4-ctl.sh` 用 |
| `NCCL_IFNAME` | 空 | 绑定 NCCL/Gloo 网卡，跨机通信异常时填实际网卡名 |
| `MAX_MODEL_LEN` | `1048576` | 上下文长度，默认原生最大 1M；OOM 或太慢时下调 |
| `GPU_MEM_UTIL` | `0.75` | 统一内存分配比例 |
| `KV_CACHE_DTYPE` | `fp8` | 避免 SM121 NVFP4 补丁问题 |
| `SPECULATIVE_CONFIG` | MTP-3 | 投机解码配置 |
| `WORKER_HEADLESS` | `1` | worker 加 `--headless` 不启 HTTP；镜像不支持时改 `0` |
| `VLLM_EXTRA_ARGS` | 空 | 追加给 `vllm serve` 的参数 |

改完配置后执行 `sudo systemctl restart gx10-vllm-qwen4`（或 `gx10-qwen4-ctl.sh restart`）。

## 日常运维

```bash
sudo bash gx10-qwen4-ctl.sh status   # 双机服务/容器/健康检查
sudo bash gx10-qwen4-ctl.sh logs     # 本机 journal 日志（默认跟随最新）
sudo bash gx10-qwen4-ctl.sh down     # 先停 head 再停 worker
sudo bash gx10-qwen4-ctl.sh up       # 先起 worker 再起 head
sudo systemctl restart gx10-vllm-qwen4  # 单机重启（跨机需两边都重启）
```

## 排障

- **worker 启动报连不上 master / TCPStore 超时**：确认 head 已起、两台 `HEAD_IP:29501` 互通；
  `NCCL_IFNAME` 填互联/管理网卡名，确认防火墙放行 29501 与 8001。
- **显存/内存不足（OOM）**：先降 `MAX_MODEL_LEN`（如 `262144`/`131072`）或 `GPU_MEM_UTIL`（如 `0.65`）。
- **PLE 表加载超时**：调大 `VLLM_PLE_OFFLOAD_READY_TIMEOUT`（默认 1800 秒）。
- **`--attention-config.indexer_kv_dtype` 报参数错误**：改成
  `--attention-config '{"indexer_kv_dtype":"fp8"}'` 通过 `VLLM_EXTRA_ARGS` 传入。
- **`--headless` 不识别**：把 `WORKER_HEADLESS=0` 后重启。
- **想试 NVFP4 KV Cache**：把 `KV_CACHE_DTYPE=nvfp4`，但需先确认镜像的 FlashInfer 已注册 SM121a，
  否则初始化失败；不建议作为默认。
- **回滚旧部署**：恢复 `/etc/gx10-cluster-qwen4.conf.bak.*`，重启服务即可。
