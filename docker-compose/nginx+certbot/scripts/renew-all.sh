#!/bin/bash
#
# 证书续期（供 cron 调用）
#
# 设计要点：
#   1. certbot renew 本身逐个证书处理，单个证书失败不会中断其它证书；
#      但它只要有一个失败就 exit 1，所以脚本不能拿 exit code 当"全部失败"用。
#   2. 只要有证书真的续期成功，就必须 reload nginx —— 即使同时有其它证书失败。
#      旧版脚本在 exit 1 处直接返回，跳过了 reload，导致新证书签下来却没被 nginx 加载。
#   3. 有真失败时仍以 exit=1 退出，方便 cron/监控告警；已确认废弃的证书写进
#      certbot/skip-certs.txt（一行一个证书名，# 开头为注释），不再计入失败。
#   4. 每次运行的完整输出单独落一份到 logs/certbot/，不用再进容器翻 letsencrypt.log。

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH

cd "$(dirname "$0")/.." || { echo "$(date): 无法进入项目目录" >&2; exit 1; }

ARCHIVE_DIR="./data/letsencrypt/archive"
LOG_DIR="./logs/certbot"
SKIP_FILE="./certbot/skip-certs.txt"

mkdir -p "$LOG_DIR"
RUN_LOG="$LOG_DIR/renew-$(date +%Y%m%d-%H%M%S).log"

# 用文件 mtime 判断"这次到底有没有证书被真正替换"，比解析 certbot 输出可靠
MARKER=$(mktemp "$LOG_DIR/.marker.XXXXXX") || exit 1
trap 'rm -f "$MARKER"' EXIT

echo "===== $(date): 开始证书续期 ====="

docker compose run --rm -T certbot renew --no-random-sleep-on-renew 2>&1 | tee "$RUN_LOG"
RENEW_RC=${PIPESTATUS[0]}
echo "certbot exit=$RENEW_RC，输出已存至 $RUN_LOG"

# ---------- 1. 本次实际被替换的证书 ----------
NEWLY_RENEWED=""
if [ -d "$ARCHIVE_DIR" ]; then
    NEWLY_RENEWED=$(find "$ARCHIVE_DIR" -maxdepth 2 -name '*.pem' -newer "$MARKER" -printf '%h\n' 2>/dev/null \
                    | sed 's#.*/##' | sort -u)
fi

# ---------- 2. 本次失败的证书 ----------
FAILED=$(sed -n 's#^  /etc/letsencrypt/live/\([^/]*\)/fullchain\.pem (failure)$#\1#p' "$RUN_LOG" | sort -u)

# ---------- 3. 区分"已确认废弃"和"真失败" ----------
is_skipped() {
    [ -f "$SKIP_FILE" ] || return 1
    sed 's/#.*//' "$SKIP_FILE" | tr -d ' \t\r' | grep -qxF -- "$1"
}

REAL_FAILED=""
SKIPPED=""
for c in $FAILED; do
    if is_skipped "$c"; then
        SKIPPED="$SKIPPED $c"
    else
        REAL_FAILED="$REAL_FAILED $c"
    fi
done

# ---------- 4. 只要有证书更新就 reload（不受失败影响）----------
RELOAD_FAILED=""
if [ -n "$NEWLY_RENEWED" ]; then
    echo "本次已续期的证书:"
    echo "$NEWLY_RENEWED" | sed 's/^/  - /'
    if docker compose exec -T nginx nginx -t >/dev/null 2>&1; then
        if docker compose exec -T nginx nginx -s reload; then
            echo "Nginx 已重载，新证书生效"
        else
            echo "$(date): Nginx reload 失败" >&2
            RELOAD_FAILED=1
        fi
    else
        echo "$(date): nginx -t 未通过，已跳过 reload（证书已更新，需手动处理）" >&2
        RELOAD_FAILED=1
    fi
else
    echo "本次没有证书被更新，跳过 Nginx reload"
fi

# ---------- 5. 失败明细 ----------
if [ -n "$REAL_FAILED" ]; then
    echo "" >&2
    echo "===== 续期失败 =====" >&2
    for c in $REAL_FAILED; do
        echo "  - $c" >&2
        detail=$(grep -E "^  (Identifier|Detail):" "$RUN_LOG" | grep -F -- "$c" | sed 's/^  */      /')
        if [ -z "$detail" ]; then
            detail=$(grep -F -- "Failed to renew certificate $c" "$RUN_LOG" | sed 's/^/      /')
        fi
        [ -n "$detail" ] && echo "$detail" >&2
    done
    if grep -q "NXDOMAIN" "$RUN_LOG"; then
        echo "" >&2
        echo "提示: 出现 NXDOMAIN，说明域名在 DNS 里已不存在。" >&2
        echo "      确认废弃的，执行 docker compose run --rm -T certbot delete --cert-name <域名>，" >&2
        echo "      或写进 $SKIP_FILE 后不再计入失败。" >&2
    fi
    echo "完整日志: $RUN_LOG" >&2
    exit 1
fi

[ -n "$SKIPPED" ] && echo "以下证书续期失败但已列入 skip 列表，忽略:$SKIPPED"
[ -n "$RELOAD_FAILED" ] && exit 1

echo "$(date): 续期完成"
exit 0
