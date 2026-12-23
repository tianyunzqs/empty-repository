#!/bin/bash
# entrypoint.sh — 容器入口：自动建索引（幂等）→ 启动 supergateway 桥接
set -euo pipefail

: "${CG_TOKEN:?错误: 必须设置环境变量 CG_TOKEN（如 -e CG_TOKEN=\$(openssl rand -hex 24)）}"

PORT="${CG_PORT:-8111}"
HOST="${CG_HOST:-0.0.0.0}"   # 容器内必须 0.0.0.0，宿主才可达

# ---- 1. 对挂载的每个仓库自动建索引（幂等：已有 .codegraph 则跳过）----
shopt -s nullglob
for repo in /data/repos/*/; do
  repo="${repo%/}"
  [[ -d "$repo" ]] || continue
  if [[ -d "$repo/.codegraph" ]]; then
    echo "[entrypoint] 索引已存在，跳过: $repo"
  else
    echo "[entrypoint] 首次建索引: $repo （大仓库可能需要数分钟）"
    if ! codegraph init "$repo"; then
      echo "[entrypoint] 警告: init 失败（继续启动，该仓库查询会报错）: $repo"
    fi
  fi
done
shopt -u nullglob

# ---- 2. 启动 MCP HTTP 网关（exec 让 codegraph 成为容器主进程链的一部分）----
echo "[entrypoint] listening on ${HOST}:${PORT}/mcp  (stateful, apiKey auth)"
exec supergateway \
  --stdio "codegraph serve --mcp" \
  --outputTransport streamableHttp \
  --host "$HOST" --port "$PORT" \
  --streamableHttpPath /mcp \
  --stateful \
  --apiKey "$CG_TOKEN"
