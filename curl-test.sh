#!/usr/bin/env bash
# curl-test.sh — codegraph MCP HTTP 服务冒烟测试（supergateway 桥接）
#
# 用法:
#   ./curl-test.sh http://127.0.0.1:8111 <token> [projectPath]
#
# 验证: initialize 握手 → session 通知 → tools/call codegraph_status → 无 token 401
# 退出码: 0=全部通过, 1=有失败项

set -u

BASE="${1:-http://127.0.0.1:8111}"
TOKEN="${2:?用法: curl-test.sh <base-url> <token> [projectPath]}"
PROJ="${3:-}"

PASS=0; FAIL=0
ok()   { echo "  [PASS] $*"; PASS=$((PASS+1)); }
bad()  { echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }

HDRS=$(mktemp)
trap 'rm -f "$HDRS"' EXIT

# ---------- ① initialize ----------
echo "① initialize 握手"
INIT_BODY=$(curl -s -D "$HDRS" -X POST "${BASE}/mcp" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -H "Authorization: Bearer ${TOKEN}" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl-test","version":"1.0"}}}')

SID=$(grep -i '^mcp-session-id:' "$HDRS" | awk '{print $2}' | tr -d '\r')
if echo "$INIT_BODY" | grep -q '"result"'; then
  ok "initialize 返回 result"
else
  bad "initialize 异常: $(echo "$INIT_BODY" | head -c 300)"
fi
if [[ -n "$SID" ]]; then
  ok "拿到 mcp-session-id: ${SID:0:16}..."
else
  bad "响应头无 mcp-session-id（内容: $(head -c 200 "$HDRS")）"
  echo; echo "结果: PASS=$PASS FAIL=$FAIL"; exit 1
fi

# ---------- ② notifications/initialized ----------
echo "② 发送 initialized 通知"
CODE=$(curl -s -o /dev/null -w '%{http_code}' -X POST "${BASE}/mcp" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Mcp-Session-Id: ${SID}" \
  -d '{"jsonrpc":"2.0","method":"notifications/initialized"}')
[[ "$CODE" =~ ^2 ]] && ok "HTTP $CODE" || bad "HTTP $CODE"

# ---------- ③ tools/call codegraph_status ----------
echo "③ tools/call codegraph_status"
if [[ -z "$PROJ" ]]; then
  ARGS='{}'
else
  # projectPath 用正斜杠（跨平台安全）
  PROJ_FWD=${PROJ//\\//}
  ARGS=$(printf '{"projectPath":"%s"}' "$PROJ_FWD")
fi
CALL_BODY=$(curl -s -X POST "${BASE}/mcp" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Mcp-Session-Id: ${SID}" \
  -d "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"codegraph_status\",\"arguments\":${ARGS}}}")

# 响应可能是 application/json 或 text/event-stream（取 data: 行）
PLAIN=$(echo "$CALL_BODY" | sed -n 's/^data: //p')
[[ -z "$PLAIN" ]] && PLAIN="$CALL_BODY"

if echo "$PLAIN" | grep -q '"result"'; then
  ok "codegraph_status 返回 result"
  echo "  ---- 结果摘要 ----"
  echo "$PLAIN" | head -c 600; echo; echo "  ------------------"
elif echo "$PLAIN" | grep -q '"error"'; then
  bad "JSON-RPC error: $(echo "$PLAIN" | head -c 300)"
else
  bad "响应异常: $(echo "$CALL_BODY" | head -c 300)"
fi

# ---------- ④ 无 token 应 401 ----------
echo "④ 无 token 访问（预期拒绝）"
CODE=$(curl -s -o /dev/null -w '%{http_code}' -X POST "${BASE}/mcp" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":9,"method":"tools/list"}')
[[ "$CODE" == "401" || "$CODE" == "403" ]] \
  && ok "无 token 被拒: HTTP $CODE" \
  || bad "无 token 未被拒: HTTP $CODE（预期 401/403）"

echo
echo "结果: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
