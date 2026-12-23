#!/usr/bin/env bash
# deploy-ubuntu.sh — Ubuntu 一键部署 codegraph HTTP 服务（路线 B：supergateway 桥接）
#
# 用法:
#   sudo ./deploy-ubuntu.sh /data/repos/repo1 [/data/repos/repo2 ...]
#   sudo ./deploy-ubuntu.sh --expose 10.0.0.5 /data/repos/repo1   # 跨机访问（配合 ufw 白名单）
#   sudo ./deploy-ubuntu.sh --skip-node-install /data/repos/repo1  # 内网环境已预装 Node>=20
#
# 幂等：可重复执行（已装跳过、已索引跳过、unit 覆盖更新）

set -euo pipefail

PORT=8111
SERVICE=codegraph-mcp
ENV_FILE=/etc/codegraph-mcp.env
UNIT=/etc/systemd/system/${SERVICE}.service
REPOS=()
EXPOSE_IP=""
SKIP_NODE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --expose)   EXPOSE_IP="$2"; shift 2 ;;
    --skip-node-install) SKIP_NODE=1; shift ;;
    -h|--help)  grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)          REPOS+=("$1"); shift ;;
  esac
done

[[ ${#REPOS[@]} -gt 0 ]] || { echo "错误: 请至少指定一个仓库路径"; exit 1; }
[[ $EUID -eq 0 ]] || { echo "错误: 请用 sudo 运行"; exit 1; }

HOST_BIND="127.0.0.1"
[[ -n "$EXPOSE_IP" ]] && HOST_BIND="$EXPOSE_IP"

log() { echo -e "\n=== $* ==="; }

# ---------- 1. Node >= 20 ----------
log "检查 Node.js"
if command -v node >/dev/null 2>&1; then
  NODE_MAJOR=$(node -v | sed 's/^v//' | cut -d. -f1)
  echo "当前 Node: $(node -v)"
else
  NODE_MAJOR=0
fi

if (( NODE_MAJOR < 20 )); then
  if (( SKIP_NODE )); then
    echo "错误: Node>=20 未安装且指定了 --skip-node-install"; exit 1
  fi
  echo "安装 Node 22 (NodeSource)..."
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y nodejs
fi
node -v

# ---------- 2. npm 全局包 ----------
log "安装 codegraph + supergateway"
npm install -g @colbymchenry/codegraph supergateway
codegraph --version
CG_BIN=$(command -v codegraph)
SG_BIN=$(command -v supergateway)
echo "codegraph: $CG_BIN"
echo "supergateway: $SG_BIN"

# ---------- 3. 建索引 ----------
for repo in "${REPOS[@]}"; do
  [[ -d "$repo" ]] || { echo "警告: 仓库不存在，跳过: $repo"; continue; }
  if [[ -d "$repo/.codegraph" ]]; then
    echo "已索引，跳过: $repo"
  else
    echo "建索引: $repo"
    codegraph init "$repo"
  fi
  codegraph status "$repo" --json | head -c 400; echo
done

# ---------- 4. token + env 文件 ----------
log "生成访问令牌"
if [[ -f "$ENV_FILE" ]]; then
  # 幂等：已存在则复用
  . "$ENV_FILE"
  echo "复用已有 token: $ENV_FILE"
else
  CG_TOKEN="cg_$(openssl rand -hex 24)"
  umask 077
  printf 'CG_TOKEN=%s\n' "$CG_TOKEN" > "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  echo "已生成 token: $ENV_FILE"
fi

# ---------- 5. systemd unit ----------
log "写入 systemd 服务"
cat > "$UNIT" <<EOF
[Unit]
Description=CodeGraph MCP HTTP Gateway (supergateway bridge)
After=network.target

[Service]
Type=simple
EnvironmentFile=${ENV_FILE}
Environment=PATH=$(dirname "$CG_BIN"):/usr/local/bin:/usr/bin:/bin
ExecStart=${SG_BIN} --stdio "${CG_BIN} serve --mcp" \\
  --outputTransport streamableHttp \\
  --host ${HOST_BIND} --port ${PORT} \\
  --streamableHttpPath /mcp \\
  --stateful \\
  --apiKey \${CG_TOKEN}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now "$SERVICE"
sleep 2
systemctl is-active --quiet "$SERVICE" || { echo "服务启动失败，查看: journalctl -u $SERVICE -n 50"; exit 1; }
echo "服务已启动: $SERVICE (bind=${HOST_BIND}:${PORT})"

# ---------- 6. ufw 提示 ----------
if [[ -n "$EXPOSE_IP" ]]; then
  echo
  echo "跨机访问已启用，请确认防火墙仅放行平台服务器 IP:"
  echo "  ufw allow from <平台B的IP> to any port ${PORT} proto tcp"
  echo "  ufw enable"
fi

# ---------- 7. curl 冒烟 ----------
log "冒烟测试"
CG_TOKEN="$CG_TOKEN" bash "$(dirname "$0")/curl-test.sh" "http://127.0.0.1:${PORT}" "$CG_TOKEN" "${REPOS[0]}"

# ---------- 8. 完成信息 ----------
log "部署完成"
cat <<EOF
服务地址 : http://127.0.0.1:${PORT}/mcp   (跨机: http://${EXPOSE_IP:-<本机IP>}:${PORT}/mcp)
token    : $ENV_FILE
日志     : journalctl -u $SERVICE -f
状态     : systemctl status $SERVICE
停止     : systemctl stop $SERVICE
卸载     : systemctl disable --now $SERVICE && rm -f $UNIT $ENV_FILE && systemctl daemon-reload
测试     : $(dirname "$0")/curl-test.sh http://127.0.0.1:${PORT} "\$(cat $ENV_FILE | cut -d= -f2)" <仓库路径>
EOF
