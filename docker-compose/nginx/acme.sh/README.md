### 1. 从 Gitee 克隆仓库
    git clone https://gitee.com/neilpang/acme.sh.git
    cd acme.sh
### 2. 执行安装
    ./acme.sh --install -m 514471552@qq.com
### 3. 加载环境变量
    source ~/.bashrc
### 4. 将 CF_Token 的值替换为你刚复制的密钥
    export CF_Token="你的_Cloudflare_API令牌"
### 5. 申请证书
    acme.sh --issue --dns dns_cf -d ai-gateway.sampras.vip
### 6. 自动续期证书
    acme.sh --install-cert -d ai-gateway.sampras.vip \
        --key-file       /data/volumes/nginx/cert/ai-gateway.key \
        --fullchain-file /data/volumes/nginx/cert/ai-gateway.crt \
        --reloadcmd      "docker exec nginx nginx -s reload"