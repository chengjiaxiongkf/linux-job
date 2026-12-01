# docker:cli 自带 docker 与 docker compose 插件，容器内可直接操作宿主机 docker
FROM docker:27-cli

# python3 跑 webhook 服务；git/bash 供部署脚本使用
RUN apk add --no-cache python3 git bash curl tzdata \
    && rm -rf /var/cache/apk/*

WORKDIR /app
COPY app/server.py /app/server.py
RUN mkdir -p /app/logs

ENV TZ=Asia/Shanghai \
    PYTHONUNBUFFERED=1 \
    CONFIG_FILE=/app/config.json \
    LOG_DIR=/app/logs

EXPOSE 9000

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD python3 -c "import urllib.request;urllib.request.urlopen('http://127.0.0.1:9000/health', timeout=3)" || exit 1

ENTRYPOINT ["python3", "-u", "/app/server.py"]
