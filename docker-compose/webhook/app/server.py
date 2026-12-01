#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
GitLab Webhook -> 部署脚本执行器

只依赖 Python 3 标准库，镜像小、无第三方包。
流程：校验 Secret Token -> 命中仓库配置 -> 后台执行部署脚本 -> 立即返回 202。

端点：
    GET  /health          健康检查
    GET  /                服务信息（已配置的仓库列表）
    POST /webhook         GitLab Push Hook 入口
"""

from __future__ import annotations

import hmac
import json
import os
import subprocess
import sys
import threading
import uuid
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

MAX_BODY = 5 * 1024 * 1024          # 请求体上限 5MB
ZERO_SHA = "0" * 40                 # 删除分支时 after 为全 0
SEEN_LIMIT = 200                    # 事件去重缓存条数

_lock = threading.Lock()
_repo_locks: dict[str, threading.Lock] = {}
_seen_events: list[str] = []


def log(msg: str, level: str = "INFO") -> None:
    print(f"[{datetime.now():%Y-%m-%d %H:%M:%S}] [{level}] {msg}", flush=True)


# --------------------------------------------------------------------------- #
# 配置
# --------------------------------------------------------------------------- #
def load_config() -> dict:
    path = os.environ.get("CONFIG_FILE", "/app/config.json")
    if not Path(path).is_file():
        log(f"配置文件不存在: {path}（请从 config.example.json 复制一份）", "FATAL")
        sys.exit(1)
    with open(path, "r", encoding="utf-8") as f:
        cfg = json.load(f)

    cfg.setdefault("port", 9000)
    cfg.setdefault("bind", "0.0.0.0")
    cfg.setdefault("log_dir", os.environ.get("LOG_DIR", "/app/logs"))
    cfg.setdefault("timeout", 1800)
    cfg.setdefault("token", "")
    cfg.setdefault("repos", {})

    if not cfg["repos"]:
        log("配置里 repos 为空，没有任何仓库会被处理", "WARN")

    # 每个仓库都必须能拿到 secret，否则拒绝启动（避免无鉴权裸奔）
    for name, repo in cfg["repos"].items():
        if not (repo.get("secret") or cfg["token"]):
            log(f"仓库 {name} 既没有 secret 也没有全局 token，拒绝启动", "FATAL")
            sys.exit(1)
        if not repo.get("script"):
            log(f"仓库 {name} 缺少 script 配置，拒绝启动", "FATAL")
            sys.exit(1)

    Path(cfg["log_dir"]).mkdir(parents=True, exist_ok=True)
    return cfg


def resolve_repo(cfg: dict, payload: dict) -> tuple[str | None, dict | None]:
    """按 project.path_with_namespace / 末段 / name 依次匹配配置。

    故意不做"只配了一个仓库就兜底"的模糊匹配：否则任何其他仓库的推送
    都会触发本仓库的部署脚本。
    """
    project = payload.get("project") or {}
    full = project.get("path_with_namespace") or ""
    short = project.get("name") or ""
    last = full.rsplit("/", 1)[-1] if full else ""
    repos = cfg.get("repos") or {}

    for key in (full, last, short):
        if key and key in repos:
            return key, repos[key]
    return None, None


# --------------------------------------------------------------------------- #
# 执行
# --------------------------------------------------------------------------- #
def _mark_seen(event_key: str) -> bool:
    """返回 True 表示重复事件。"""
    with _lock:
        if event_key in _seen_events:
            return True
        _seen_events.append(event_key)
        if len(_seen_events) > SEEN_LIMIT:
            del _seen_events[: len(_seen_events) - SEEN_LIMIT]
        return False


def _get_repo_lock(name: str) -> threading.Lock:
    with _lock:
        return _repo_locks.setdefault(name, threading.Lock())


def build_env(repo_name: str, payload: dict, branch: str, event_id: str) -> dict:
    project = payload.get("project") or {}
    commits = payload.get("commits") or []
    head = commits[-1] if commits else {}
    env = os.environ.copy()
    env.update(
        {
            "GITLAB_REPO": repo_name,
            "GITLAB_PROJECT_URL": str(project.get("web_url") or ""),
            "GITLAB_BRANCH": branch,
            "GITLAB_REF": str(payload.get("ref") or ""),
            "GITLAB_BEFORE": str(payload.get("before") or ""),
            "GITLAB_AFTER": str(payload.get("after") or ""),
            "GITLAB_USER": str(payload.get("user_name") or payload.get("user_username") or ""),
            "GITLAB_COMMIT_COUNT": str(payload.get("total_commits_count") or 0),
            "GITLAB_COMMIT_TITLE": str(head.get("title") or head.get("message") or "").split("\n")[0],
            "WEBHOOK_EVENT_ID": event_id,
        }
    )
    return env


def run_script(
    cfg: dict,
    repo_name: str,
    repo_cfg: dict,
    payload: dict,
    branch: str,
    event_id: str,
    lock: threading.Lock,
) -> None:
    try:
        script = repo_cfg["script"]
        args = [str(a) for a in (repo_cfg.get("args") or [])]
        workdir = repo_cfg.get("workdir") or "/"
        timeout = int(repo_cfg.get("timeout") or cfg["timeout"])
        interp = repo_cfg.get("interpreter") or "bash"
        cmd = [interp, script] + args

        stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        safe_name = repo_name.replace("/", "_")
        log_path = Path(cfg["log_dir"]) / f"{safe_name}-{stamp}.log"

        if not Path(script).is_file():
            log(f"[{repo_name}] 脚本不存在: {script}", "ERROR")
            return

        env = build_env(repo_name, payload, branch, event_id)
        log(f"[{repo_name}] 开始执行 {' '.join(cmd)} (cwd={workdir}, timeout={timeout}s, log={log_path})")

        with open(log_path, "w", encoding="utf-8") as lf:
            lf.write(f"# repo={repo_name} branch={branch} event={event_id}\n")
            lf.write(f"# commit={env['GITLAB_AFTER']} user={env['GITLAB_USER']}\n")
            lf.write(f"# title={env['GITLAB_COMMIT_TITLE']}\n")
            lf.flush()

            try:
                proc = subprocess.Popen(
                    cmd,
                    cwd=workdir,
                    env=env,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                    encoding="utf-8",       # 不依赖宿主机 locale，避免中文输出解码失败
                    errors="replace",
                )
                try:
                    out, _ = proc.communicate(timeout=timeout)
                    rc = proc.returncode
                except subprocess.TimeoutExpired:
                    proc.kill()
                    out, _ = proc.communicate()
                    rc = -9
                    log(f"[{repo_name}] 执行超时（>{timeout}s），已强制终止", "ERROR")
            except Exception as exc:  # noqa: BLE001
                out, rc = f"启动脚本失败: {exc}\n", -1

            lf.write(out or "")
            lf.write(f"\n# exit_code={rc}\n")

        for line in (out or "").splitlines():
            log(f"[{repo_name}] {line}")

        if rc == 0:
            log(f"[{repo_name}] 部署成功 (exit=0)")
        else:
            log(f"[{repo_name}] 部署失败 (exit={rc})，详见 {log_path}", "ERROR")
    except Exception as exc:  # noqa: BLE001
        log(f"[{repo_name}] 执行线程异常: {exc}", "ERROR")
    finally:
        lock.release()


# --------------------------------------------------------------------------- #
# HTTP
# --------------------------------------------------------------------------- #
class Handler(BaseHTTPRequestHandler):
    server_version = "GitlabWebhook/1.0"
    protocol_version = "HTTP/1.1"
    cfg: dict = {}

    # 用统一格式的访问日志，屏蔽默认实现
    def log_message(self, fmt: str, *args) -> None:
        log(f"{self.address_string()} {fmt % args}", "HTTP")

    def _send(self, code: int, obj: dict) -> None:
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self) -> None:  # noqa: N802
        path = urlparse(self.path).path.rstrip("/") or "/"
        if path in ("/health", "/healthz"):
            return self._send(200, {"status": "ok", "time": datetime.now().isoformat(timespec="seconds")})
        if path == "/":
            return self._send(
                200,
                {
                    "service": "gitlab-webhook",
                    "endpoints": ["POST /webhook", "GET /health"],
                    "repos": sorted((self.cfg.get("repos") or {}).keys()),
                },
            )
        return self._send(404, {"error": "not found"})

    def do_POST(self) -> None:  # noqa: N802
        path = urlparse(self.path).path.rstrip("/") or "/"
        if path not in ("/webhook", "/webhook/gitlab"):
            return self._send(404, {"error": "not found"})

        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            return self._send(400, {"error": "bad content-length"})
        if length <= 0:
            return self._send(400, {"error": "empty body"})
        if length > MAX_BODY:
            return self._send(413, {"error": "body too large"})

        raw = self.rfile.read(length)
        try:
            payload = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            return self._send(400, {"error": "invalid json"})
        if not isinstance(payload, dict):
            return self._send(400, {"error": "invalid payload"})

        repo_name, repo_cfg = resolve_repo(self.cfg, payload)
        if not repo_cfg:
            project = payload.get("project") or {}
            log(f"未配置的仓库: {project.get('path_with_namespace')}", "WARN")
            return self._send(404, {"error": "repo not configured"})

        # 1) Secret Token 校验
        expected = repo_cfg.get("secret") or self.cfg.get("token")
        got = self.headers.get("X-Gitlab-Token") or ""
        if not hmac.compare_digest(str(expected).encode(), got.encode()):
            log(f"[{repo_name}] Secret Token 不匹配，拒绝", "WARN")
            return self._send(401, {"error": "invalid token"})

        # 2) 事件类型
        event = self.headers.get("X-Gitlab-Event") or ""
        if event and "Push Hook" not in event:
            return self._send(200, {"status": "ignored", "reason": f"event={event}"})
        kind = payload.get("object_kind")
        if kind and kind != "push":
            return self._send(200, {"status": "ignored", "reason": f"object_kind={kind}"})

        # 3) 分支
        after = str(payload.get("after") or "")
        if not after or after == ZERO_SHA:
            return self._send(200, {"status": "ignored", "reason": "branch deleted"})

        ref = str(payload.get("ref") or "")
        want = str(repo_cfg.get("branch") or "master")
        branch = ref[len("refs/heads/"):] if ref.startswith("refs/heads/") else ref
        if want != "*" and ref != f"refs/heads/{want}":
            return self._send(200, {"status": "ignored", "reason": f"branch {ref} != refs/heads/{want}"})

        # 4) 去重（GitLab 重试 / 同一次推送重复投递）
        event_id = self.headers.get("X-Gitlab-Event-UUID") or f"{repo_name}:{after}:{ref}"
        if _mark_seen(event_id):
            return self._send(200, {"status": "duplicate", "event": event_id})

        # 5) 同一仓库串行执行，避免并发部署互相打架
        lock = _get_repo_lock(repo_name)
        if not lock.acquire(blocking=False):
            log(f"[{repo_name}] 上一次部署还在执行，本次请求被拒绝", "WARN")
            return self._send(429, {"error": "deploy already running", "repo": repo_name})

        log(f"[{repo_name}] 已接受推送 event={event_id} branch={branch} sha={after[:8]}")
        try:
            threading.Thread(
                target=run_script,
                args=(self.cfg, repo_name, repo_cfg, payload, branch, event_id, lock),
                daemon=True,
                name=f"deploy-{repo_name}",
            ).start()
        except Exception as exc:  # noqa: BLE001
            lock.release()
            log(f"[{repo_name}] 无法启动执行线程: {exc}", "ERROR")
            return self._send(500, {"error": "cannot start deploy"})

        return self._send(
            202,
            {"status": "accepted", "repo": repo_name, "branch": branch, "sha": after, "event": event_id},
        )


def main() -> None:
    cfg = load_config()
    Handler.cfg = cfg
    addr = (cfg["bind"], int(cfg["port"]))
    httpd = ThreadingHTTPServer(addr, Handler)
    log(f"监听 http://{addr[0]}:{addr[1]}  repos={sorted(cfg['repos'].keys())}  log_dir={cfg['log_dir']}")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        log("收到退出信号，关闭")
    finally:
        httpd.server_close()


if __name__ == "__main__":
    main()
