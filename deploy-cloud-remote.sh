#!/usr/bin/env bash
# 在云机 47.76.138.221 上执行：装 Node → 装 DSH → 装 dsh-wechat → systemd 常驻 → Cloudflare 隧道
set -uo pipefail
DSH_PORT="8787"
say(){ printf '\n[云机] ==> %s\n' "$*"; }

say "系统与资源"
. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME / $(uname -m)"
nproc 2>/dev/null | sed 's/^/CPU 核数: /'
free -m 2>/dev/null | sed -n 2p
df -h / | tail -1

say "装 Node.js >= 20（用阿里云同源的 npmmirror 二进制）"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null 2>&1
apt-get install -y -qq curl ca-certificates xz-utils >/dev/null 2>&1
if ! command -v node >/dev/null 2>&1 || [ "$(node -v 2>/dev/null | sed 's/v//;s/\..*//' || echo 0)" -lt 20 ]; then
  V=$(curl -fsSL --max-time 30 https://cdn.npmmirror.com/binaries/node/index.json 2>/dev/null | jq -r '[.[]|select(.version|startswith("v22."))][0].version' 2>/dev/null)
  [ -z "$V" ] && V="v22.14.0"
  echo "安装 Node $V"
  curl -fsSL --max-time 180 "https://cdn.npmmirror.com/binaries/node/$V/node-$V-linux-x64.tar.xz" -o /tmp/node.tar.xz \
    && mkdir -p /usr/local/lib/nodejs && tar -xJf /tmp/node.tar.xz -C /usr/local/lib/nodejs \
    && ln -sf "/usr/local/lib/nodejs/node-$V-linux-x64/bin/node" /usr/local/bin/node \
    && ln -sf "/usr/local/lib/nodejs/node-$V-linux-x64/bin/npx" /usr/local/bin/npx \
    && ln -sf "/usr/local/lib/nodejs/node-$V-linux-x64/bin/npm" /usr/local/bin/npm \
    && echo "Node 安装完成" || echo "!! Node 安装失败"
else
  echo "已有 node v$(node -v)"
fi
node -v 2>&1; npm -v 2>&1

say "安装/升级 DSH（DeepSeek Harness，npmmirror 源）"
npm config set registry https://registry.npmmirror.com 2>/dev/null
npm config set fetch-retries 5 2>/dev/null
NPM_REG="--registry=https://registry.npmmirror.com"
if command -v dsh >/dev/null 2>&1; then
  echo "已有 dsh: $(command -v dsh)"
  npm i -g @deepseek-ai/dsh@latest $NPM_REG || npm i -g @deepseek-ai/dsh@latest || echo "（升级失败，沿用旧版）"
else
  npm i -g @deepseek-ai/dsh@latest $NPM_REG || npm i -g @deepseek-ai/dsh@latest || { echo "!! 安装 DSH 失败"; exit 1; }
fi
export PATH="/usr/local/bin:$(npm prefix -g 2>/dev/null)/bin:$PATH"
command -v dsh && dsh --version 2>&1 | head -3

say "探测 dsh web 参数"
dsh web --help 2>&1 | head -20

say "探测本机 magpie 网关鉴权（127.0.0.1:3425）"
MAGPIE_KEY="sk-magpie-key-c4c0945f1b0c9084e872df96b8ee8d8a81902e7b4af3ae07"
for k in "$MAGPIE_KEY" sk-local-magpie magpie sk-magpie; do
  code=$(curl -s -m 5 -o /tmp/mm.out -w '%{http_code}' http://127.0.0.1:3425/v1/models -H "Authorization: Bearer $k" 2>/dev/null)
  echo "试 key=${k:0:12}… -> HTTP $code"
  if [ "$code" = "200" ]; then MAGPIE_KEY="$k"; echo "==> magpie 接受该 key"; break; fi
done
if [ -z "$MAGPIE_KEY" ]; then
  for f in /etc/magpie/*.json /root/.magpie/*.json /etc/systemd/system/magpie*.service; do
    [ -f "$f" ] || continue
    k=$(grep -hoE '"?(api_?key|master_?key|gateway_?key)"?[[:space:]]*[:=][[:space:]]*"[^"]+"' "$f" 2>/dev/null | head -1 | grep -oE '"[^"]+"$' | tr -d '"')
    if [ -n "$k" ]; then MAGPIE_KEY="$k"; echo "从 $f 找到 key"; break; fi
  done
fi
[ -z "$MAGPIE_KEY" ] && MAGPIE_KEY="sk-local-magpie"
echo "MAGPIE_KEY=${MAGPIE_KEY:0:12}…"

say "准备 profile 并安装微信桥接插件 dsh-wechat"
mkdir -p "$HOME/.dsh/profiles/desktop" "$HOME/.dsh/profiles/web"
for prof in desktop web; do
  echo "--- profile: $prof"
  dsh plugin --profile "$prof" add dsh-wechat 2>&1 | tail -10 || echo "（$prof 安装失败，稍后可重试）"
done

say "写模型渠道配置（指向本机 magpie）"
for prof in desktop web; do
  P="$HOME/.dsh/profiles/$prof/cordis.patch.yml"
  mkdir -p "$(dirname "$P")"
  if [ -f "$P" ] && grep -q 'custom-magpie-local' "$P"; then
    echo "$prof: 已配置，跳过"
  else
    cat >> "$P" <<YML

- id: llm-pi-ai
  name: "@deepseek-ai/dsh-llm-pi-ai"
  config:
    providers:
      custom-magpie-local:
        displayName: 云机直连 · magpie(127.0.0.1:3425)
        api: openai-completions
        baseURL: http://127.0.0.1:3425/v1
        apiKey: $MAGPIE_KEY
        models:
          - id: workbuddy/minimax-m3.1-flash
            name: MiniMax-M3.1-Flash (云机 magpie)
            contextWindow: 1000000
            maxTokens: 128000
            input:
              - text
              - image
YML
    echo "$prof: 已写入 $P"
  fi
done

say "注册 systemd：dsh-web（云机常驻）"
DSH_BIN="$(command -v dsh)"
cat > /etc/systemd/system/dsh-web.service <<UNIT
[Unit]
Description=DSH Web Server (cloud host for WeChat bridge)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/root
ExecStart=$DSH_BIN web --port $DSH_PORT --host 127.0.0.1
Restart=always
RestartSec=5
Environment=NODE_ENV=production
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/root/.npm-global/bin

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable dsh-web.service >/dev/null 2>&1
systemctl restart dsh-web.service
sleep 10
systemctl --no-pager --full status dsh-web.service 2>&1 | head -16 || true
echo "--- dsh web 日志尾部 ---"
journalctl -u dsh-web.service --no-pager 2>/dev/null | tail -20 || true

say "注册 systemd：cf-tunnel-dsh（把 DSH web 暴露成 HTTPS，扫码要用）"
if command -v cloudflared >/dev/null 2>&1; then
  cat > /etc/systemd/system/cf-tunnel-dsh.service <<UNIT
[Unit]
Description=Cloudflare quick tunnel for DSH web
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=/usr/bin/cloudflared tunnel --no-autoupdate --url http://127.0.0.1:$DSH_PORT
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable cf-tunnel-dsh.service >/dev/null 2>&1
  systemctl restart cf-tunnel-dsh.service
  sleep 12
  URL=$(journalctl -u cf-tunnel-dsh.service --no-pager 2>/dev/null | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | tail -1)
  [ -z "$URL" ] && URL=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' /var/log/cf-tunnel-dsh.log 2>/dev/null | tail -1)
  echo ""
  echo "================================================================"
  echo "  DSH_WEB_URL=$URL"
  echo "  本机地址: http://127.0.0.1:$DSH_PORT"
  echo "  插件: $(ls "$HOME/.dsh/profiles/web/plugins" 2>/dev/null | tr '\n' ' ')"
  echo "================================================================"
  echo "  手机: Safari 打开上面的 URL → 登录 → 设置 › WeChat → 扫码 → 用微信小号扫"
  echo "  日志: journalctl -u dsh-web.service -f"
else
  echo "!! 未装 cloudflared；可 apt-get install cloudflared，或 SSH 端口转发访问 127.0.0.1:$DSH_PORT"
fi

say "完成"
