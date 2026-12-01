# gitlab-webhook

GitLab 推送代码后自动执行部署脚本的最小实现。纯 Python 标准库，无第三方依赖。

```
GitLab Push  -->  POST /webhook  -->  校验 Token / 分支  -->  后台 bash 部署脚本
                   (立即返回 202)
```

## 目录

| 文件 | 说明 |
| --- | --- |
| `docker-compose.yml` | 服务编排，端口 9000 |
| `Dockerfile` | 基于 `docker:27-cli`，带 python3 / git / bash |
| `app/server.py` | webhook 服务本体 |
| `app/config.example.json` | 配置模板，复制成 `config.json` 后修改（已 gitignore） |
| `scripts/deploy-linux-job.sh` | 示例脚本：拉代码 + 重启服务 |
| `scripts/deploy-compose.sh` | 通用脚本：拉代码 + 对指定 compose 文件 `up -d` |
| `logs/` | 每次执行的日志，文件名 `仓库名-时间.log` |

## 部署步骤

```bash
cd /data/code/linux-job/docker-compose/webhook      # 换成本机实际路径
cp app/config.example.json app/config.json
vi app/config.json                                   # 改 token / 仓库路径 / 脚本

# 代码仓库目录（宿主机路径），与 compose 里的 ${CODE_DIR} 对应
export CODE_DIR=/data/code

docker compose up -d --build
docker compose logs -f
curl http://127.0.0.1:9000/health
```

宿主机上要有一份用于部署的代码副本，例如：

```bash
git clone https://github.com/chengjiaxiongkf/linux-job.git /data/code/linux-job
```

## 配置说明 `app/config.json`

```json
{
  "port": 9000,
  "timeout": 1800,
  "token": "全局默认 secret",
  "repos": {
    "chengjiaxiongkf/linux-job": {
      "secret": "该仓库单独使用的 secret，可省略",
      "branch": "master",
      "workdir": "/repos/linux-job",
      "script": "/scripts/deploy-linux-job.sh",
      "args": [],
      "timeout": 1800
    }
  }
}
```

- `repos` 的 key 用 GitLab 的 `path_with_namespace`（也支持仓库名或末段名匹配）。
- `branch` 写 `*` 表示任意分支都触发。
- `secret` 优先于全局 `token`；两者都没有时服务拒绝启动。
- `script` 以 `<interpreter> <script> <args...>` 执行，`interpreter` 默认 `bash`，`cwd` 为 `workdir`。
- 必须精确匹配仓库名，不做"只配了一个仓库就兜底"的模糊匹配，避免别的仓库推送误触发部署。

脚本可用的环境变量：`GITLAB_REPO`、`GITLAB_BRANCH`、`GITLAB_BEFORE`、`GITLAB_AFTER`、`GITLAB_USER`、`GITLAB_COMMIT_TITLE`、`GITLAB_COMMIT_COUNT`、`GITLAB_PROJECT_URL`、`WEBHOOK_EVENT_ID`。

## GitLab 侧配置

仓库 → Settings → Webhooks → Add new webhook：

- **URL**：`http://<服务器IP或域名>:9000/webhook`
- **Secret token**：与 `config.json` 里的 `token` / `secret` 完全一致
- **Trigger**：只勾 `Push events`，分支填 `master`
- SSL verification 视证书情况

保存后点 **Test → Push events** 验证，服务日志里会看到 `已接受推送`。

## 接口

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/health` | 健康检查，返回 `{"status":"ok"}` |
| GET | `/` | 服务信息与已配置仓库列表 |
| POST | `/webhook` | GitLab Push Hook 入口 |

返回码：`202` 已接受并开始部署 / `200` 忽略或重复 / `401` token 错误 / `404` 仓库未配置 / `429` 该仓库上次部署仍在执行 / `413` 请求体过大。

## 行为细节

- **串行**：同一仓库同一时间只跑一个部署，重复推送返回 `429`，不会排队堆积。
- **去重**：按 `X-Gitlab-Event-UUID`（缺失时用 `repo:sha:ref`）去重，GitLab 重试不会重复部署。
- **超时**：脚本超过 `timeout` 秒被强制 kill，退出码记为 `-9`。
- **忽略**：非 Push 事件、分支不匹配、分支删除（`after` 全 0）都返回 `200 ignored`。

## 安全提醒

- `config.json` 含 secret，已加入 `.gitignore`，别提交。
- 端口 9000 只对内网开放；需要公网时用 nginx 反代并加 IP 白名单 / Basic Auth。
- 挂载了 `/var/run/docker.sock`，容器内等于宿主机 root 权限，务必只跑可信脚本。

## 相对路径的坑

容器内通过宿主机的 docker.sock 执行 `docker compose` 时，compose 文件里的**相对路径会以容器内路径解析**。本仓库的 compose 文件都用 `/data/volumes/...` 这类绝对路径，所以没问题；如果某个服务用了 `./data` 之类的相对挂载，需要改成绝对路径。
