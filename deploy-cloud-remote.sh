#!/usr/bin/env bash
# 在云机上执行：Node 24 + pnpm + DSH 0.3.0-rc.4 + dsh-wechat + systemd 常驻 + Cloudflare HTTPS 隧道
set -uo pipefail
DSH_PORT="8787"
say(){ printf '\n[云机] ==> %s\n' "$*"; }
export DEBIAN_FRONTEND=noninteractive

say "系统与资源"
. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME / $(uname -m)"
nproc 2>/dev/null | sed 's/^/CPU 核数: /'
free -m 2>/dev/null | sed -n 2p
df -h / | tail -1

# ---------- Node 24（DSH 0.3.0-rc.4 要求 ^24.22.3 || >=26.13.1） ----------
say "准备 Node.js >= 24"
apt-get update -qq >/dev/null 2>&1
apt-get install -y -qq curl ca-certificates xz-utils >/dev/null 2>&1
need=1
if command -v node >/dev/null 2>&1; then
  NV=$(node -v 2>/dev/null | sed 's/v//;s/\..*//' || echo 0)
  echo "已有 node v$(node -v)"
  [ "$NV" -ge 24 ] && need=0
fi
if [ "$need" = "1" ]; then
  V=$(curl -fsSL --max-time 40 https://cdn.npmmirror.com/binaries/node/index.json 2>/dev/null \
      | jq -r '[.[]|select(.version|startswith("v24."))][0].version' 2>/dev/null)
  [ -z "$V" ] && V="v24.22.3"
  echo "安装 Node $V"
  curl -fsSL --max-time 400 "https://cdn.npmmirror.com/binaries/node/$V/node-$V-linux-x64.tar.xz" -o /tmp/node.tar.xz \
    && mkdir -p /usr/local/lib/nodejs && tar -xJf /tmp/node.tar.xz -C /usr/local/lib/nodejs \
    && ln -sf "/usr/local/lib/nodejs/node-$V-linux-x64/bin/node" /usr/local/bin/node \
    && ln -sf "/usr/local/lib/nodejs/node-$V-linux-x64/bin/npm"  /usr/local/bin/npm \
    && ln -sf "/usr/local/lib/nodejs/node-$V-linux-x64/bin/npx"  /usr/local/bin/npx \
    && echo "Node 安装完成" || echo "!! Node 安装失败"
fi
export PATH="/usr/local/bin:$PATH"
node -v; npm -v
npm config set registry https://registry.npmmirror.com 2>/dev/null
npm config set fetch-retries 5 2>/dev/null
NPM_REG="--registry=https://registry.npmmirror.com"

# ---------- pnpm（dsh plugin 依赖） ----------
say "准备 pnpm"
if ! command -v pnpm >/dev/null 2>&1; then
  npm i -g pnpm@latest $NPM_REG || npm i -g pnpm@latest || echo "!! pnpm 安装失败"
fi
export PATH="$(npm prefix -g 2>/dev/null)/bin:/usr/local/bin:$PATH"
command -v pnpm && pnpm -v || echo "!! 仍无 pnpm"

# ---------- DSH ----------
say "安装/升级 DSH"
npm i -g @deepseek-ai/dsh@latest $NPM_REG || npm i -g @deepseek-ai/dsh@latest || echo "!! 安装 DSH 失败"
export PATH="$(npm prefix -g 2>/dev/null)/bin:/usr/local/bin:$PATH"
command -v dsh && dsh --version 2>&1 | head -2

# ---------- 插件 ----------
say "安装微信桥接插件 dsh-wechat（web profile）"
mkdir -p "$HOME/.dsh/profiles/web"
dsh plugin --profile web add dsh-wechat 2>&1 | tail -10 || echo "（安装失败）"
dsh plugin --profile web list --depth 0 2>&1 | tail -8

# ---------- magpie key ----------
say "探测本机 magpie 鉴权"
MAGPIE_KEY="sk-magpie-key-c4c0945f1b0c9084e872df96b8ee8d8a81902e7b4af3ae07"
for k in "$MAGPIE_KEY" sk-local-magpie magpie; do
  code=$(curl -s -m 6 -o /tmp/mm.out -w '%{http_code}' http://127.0.0.1:3425/v1/models -H "Authorization: Bearer $k" 2>/dev/null)
  echo "试 key=${k:0:12}… -> HTTP $code"
  [ "$code" = "200" ] && { MAGPIE_KEY="$k"; break; }
done

# ---------- 写 provider（node 写，避免 shell 引号/缩进问题） ----------
say "重写模型渠道配置（指向本机 magpie）"
cat > /tmp/wr.mjs <<'MJSEOF'
import fs from 'node:fs';
const P = process.argv[2], KEY = process.argv[3];
const block = [
  '- id: llm-pi-ai',
  '  name: "@deepseek-ai/dsh-llm-pi-ai"',
  '  config:',
  '    providers:',
  '      custom-magpie-local:',
  '        displayName: 云机直连 · magpie(127.0.0.1:3425)',
  '        api: openai-completions',
  '        baseURL: http://127.0.0.1:3425/v1',
  '        apiKey: ' + KEY,
  '        models:',
  '          - id: workbuddy/minimax-m3.1-flash',
  '            name: MiniMax-M3.1-Flash (云机 magpie)',
  '            contextWindow: 1000000',
  '            maxTokens: 128000',
  '            input:',
  '              - text',
  '              - image',
  ''
].join('\n');
// 只保留「顶层 - id: xxx」及缩进块，丢弃空数组 []、非法行、注释块
let cur = fs.existsSync(P) ? fs.readFileSync(P, 'utf8') : '';
const lines = cur.split('\n');
const kept = [];
let inItem = false;
for (const l of lines) {
  if (/^\s*-\s+id:/.test(l)) { inItem = true; kept.push(l); continue; }
  if (/^\s*$/.test(l)) { if (inItem) kept.push(l); continue; }
  if (/^\s*#/.test(l)) continue;
  if (/^\s+/.test(l)) { if (inItem) kept.push(l); continue; }
  // 其它顶层行（如 []、乱码）：丢弃
  inItem = false;
}
// 去掉旧的 llm-pi-ai 块
const out2 = [];
let skip = false;
for (const l of kept) {
  if (/^\s*-\s+id: llm-pi-ai/.test(l)) { skip = true; continue; }
  if (skip && /^\s*-\s+id:/.test(l)) skip = false;
  if (!skip) out2.push(l);
}
const base = out2.join('\n').replace(/\n{3,}/g, '\n\n').replace(/\s*$/, '');
fs.writeFileSync(P, (base ? base + '\n' : '') + block);
console.log('已重写 ' + P + '（保留 ' + out2.length + ' 行 + 新块 ' + block.split('\n').length + ' 行）');
MJSEOF
node /tmp/wr.mjs "$HOME/.dsh/profiles/web/cordis.patch.yml" "$MAGPIE_KEY"

say "校验配置能否被 dsh 解析（失败则回退：先修 YAML，再不行就清空 overlay）"
for i in 1 2 3 4; do
  if timeout 90 dsh web --port 0 --host 127.0.0.1 --no-open >/tmp/dshcheck.log 2>&1; then
    echo "✔ 配置解析正常（第 $i 次）"; break
  fi
  echo "第 $i 次失败，错误行："; grep -m2 -E "YAMLParseError|Error:" /tmp/dshcheck.log || tail -4 /tmp/dshcheck.log
  if [ "$i" -le 2 ]; then
    node /tmp/wr.mjs "$HOME/.dsh/profiles/web/cordis.patch.yml" "$MAGPIE_KEY"
  else
    echo "→ 重建最简 overlay（只留合法顶层条目）"
    node /tmp/wr.mjs "$HOME/.dsh/profiles/web/cordis.patch.yml" "$MAGPIE_KEY"
    # 若仍失败，最后手段：移除 overlay
    if timeout 90 dsh web --port 0 --host 127.0.0.1 --no-open >/tmp/dshcheck.log 2>&1; then
      echo "✔ 重建后正常"; break
    fi
    echo "→ 仍失败，先备份并移除 overlay"
    cp "$HOME/.dsh/profiles/web/cordis.patch.yml" "$HOME/.dsh/profiles/web/cordis.patch.yml.bak" 2>/dev/null || true
    rm -f "$HOME/.dsh/profiles/web/cordis.patch.yml"
    if timeout 90 dsh web --port 0 --host 127.0.0.1 --no-open >/tmp/dshcheck.log 2>&1; then
      echo "✔ 移除 overlay 后正常（渠道稍后用 Settings 界面加）"; break
    fi
    echo "!! 仍失败，日志："; tail -12 /tmp/dshcheck.log
  fi
done

# ---------- systemd ----------
say "注册 systemd：dsh-web"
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
ExecStart=$DSH_BIN web --port $DSH_PORT --host 127.0.0.1 --no-open
Restart=always
RestartSec=5
Environment=NODE_ENV=production
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/root/.npm-global/bin
Environment=DSH_HOME=/root/.dsh

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable dsh-web.service >/dev/null 2>&1
systemctl restart dsh-web.service
sleep 15
systemctl --no-pager --full status dsh-web.service 2>&1 | head -16
echo "--- dsh web 日志尾部 ---"
journalctl -u dsh-web.service --no-pager 2>/dev/null | tail -18
echo "--- 本机端口探测 ---"
curl -s -o /dev/null -w 'http://127.0.0.1:$DSH_PORT -> HTTP %{http_code}\n' --max-time 8 "http://127.0.0.1:$DSH_PORT/" || true

say "注册 systemd：cf-tunnel-dsh"
if command -v cloudflared >/dev/null 2>&1; then
  cat > /etc/systemd/system/cf-tunnel-dsh.service <<UNIT
[Unit]
Description=Cloudflare quick tunnel for DSH web
After=network-online.target dsh-web.service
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
  sleep 15
  URL=$(journalctl -u cf-tunnel-dsh.service --no-pager 2>/dev/null | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | tail -1)
  [ -z "$URL" ] && URL=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' /var/log/cf-tunnel-dsh.log 2>/dev/null | tail -1)
  echo ""
  echo "================================================================"
  echo "  DSH_WEB_URL=$URL"
  echo "  本机地址: http://127.0.0.1:$DSH_PORT"
  echo "================================================================"
  echo "  手机: Safari 打开上面的 URL → 登录 → 设置 › WeChat → 扫码 → 用微信小号扫"
else
  echo "!! 未装 cloudflared"
fi

say "完成"
