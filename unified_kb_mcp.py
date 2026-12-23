# unified_kb_mcp.py — 知识库底座统一 MCP 服务（参考实现）
#
# 形态：对外唯一 MCP endpoint（streamable-http），文档类与代码类工具共存，
#       按 kb_id 路由到对应后端；code 类内部转发到服务器 A 上的
#       codegraph serve --http（/mcp 端点），db 与服务均在 A 本机。
#
# 依赖：pip install -r requirements.txt   （mcp 2.x，FastMCP 在 2.x 中更名为 MCPServer）
# 启动：python unified_kb_mcp.py
#       或 uvicorn 部署见文末 __main__ 注释
#
# 环境变量：
#   CG_ENDPOINT   codegraph HTTP 端点（默认 http://127.0.0.1:8111/mcp）
#   CG_TOKEN      可选：反向代理（nginx）层 Bearer token，配置后随请求发送
#   MCP_HOST / MCP_PORT   本服务监听地址（默认 127.0.0.1:8000）

from __future__ import annotations

import asyncio
import json
import logging
import os
from typing import Any

import httpx
from mcp.server.mcpserver import MCPServer   # mcp 2.x（1.x 为 mcp.server.fastmcp.FastMCP）
from mcp.server.mcpserver.exceptions import ToolError  # 预期错误：agent 能看到可读消息

logging.basicConfig(level=logging.INFO,
                    format="%(asctime)s %(levelname)s [%(name)s] %(message)s")
log = logging.getLogger("kb-mcp")

# ---------------- 配置 ----------------
CG_ENDPOINT = os.environ.get("CG_ENDPOINT", "http://127.0.0.1:8111/mcp")
CG_TOKEN = os.environ.get("CG_TOKEN", "")            # nginx 反代鉴权用，可为空
CG_PROTOCOL = "2025-11-25"                           # initialize 回显的协议版本
HEALTH_INTERVAL_S = 30                               # 远端探活间隔

mcp = MCPServer(
    name="kb-platform",
    instructions=(
        "知识库底座统一检索服务。doc_* 工具检索文档类知识库，"
        "code_* 工具查询代码图谱（调用链/影响面/符号源码）。"
        "通过 kb_id 指定知识库。"
    ),
)

# ---------------- 知识库元数据（示例用 dict，生产替换为 DB 查询） ----------------
KB_STORE: dict[str, dict[str, Any]] = {
    "kb-doc-1": {"type": "document", "name": "产品文档"},
    "kb-code-1": {"type": "code", "name": "order-service",
                  # 注意：必须是服务器 A 上的绝对路径（codegraph 在 A 上运行）
                  "repo_path": "/data/repos/order-service"},
}


async def get_kb(kb_id: str, expect: str) -> dict[str, Any]:
    kb = KB_STORE.get(kb_id)
    if kb is None:
        raise ToolError(f"知识库不存在: {kb_id}")
    if kb["type"] != expect:
        raise ToolError(
            f"知识库 {kb_id} 是 {kb['type']} 类型，不能使用此工具"
            f"（需要 {expect} 类型）"
        )
    return kb


# =====================================================================
# M2: CodeGraph MCP HTTP 转发客户端
# 协议要点（codegraph-rust MCP Reference）：
#   - POST /mcp，完全无状态：无 Mcp-Session-Id、无 GET 流
#   - SEP-2243 强制头：MCP-Protocol-Version / Mcp-Method / Mcp-Name，
#     缺失或与 body 不一致 → HTTP 400 + JSON-RPC -32020
#   - 响应可能是 application/json 或 text/event-stream(SSE)，都要处理
# =====================================================================
class CodegraphClient:
    def __init__(self) -> None:
        limits = httpx.Limits(max_connections=20, max_keepalive_connections=10)
        # trust_env=False：忽略 HTTP_PROXY 等环境变量，本地/内网服务不走系统代理
        self.http = httpx.AsyncClient(timeout=30.0, limits=limits, trust_env=False)
        self._id = 0
        self._ready = False
        self._lock = asyncio.Lock()

    def _headers(self, method: str, tool: str | None) -> dict[str, str]:
        headers = {
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            "MCP-Protocol-Version": CG_PROTOCOL,     # 必填
            "Mcp-Method": method,                    # 必须与 body 一致
        }
        if tool:
            headers["Mcp-Name"] = tool
        if CG_TOKEN:
            headers["Authorization"] = f"Bearer {CG_TOKEN}"
        return headers

    async def _post(self, body: dict, method: str,
                    tool: str | None = None) -> dict:
        self._id += 1
        body["id"] = self._id
        r = await self.http.post(CG_ENDPOINT, json=body,
                                 headers=self._headers(method, tool))
        r.raise_for_status()
        ctype = r.headers.get("content-type", "")
        if "text/event-stream" in ctype:             # SSE：取 data: 行
            data = next((line[5:] for line in r.text.splitlines()
                         if line.startswith("data:")), None)
            if data is None:
                raise ToolError("codegraph SSE 响应中没有 data 行")
            return json.loads(data)
        return r.json()

    async def ensure_init(self) -> None:
        """握手一次即可（服务端回显协议版本），进程存活期内复用。"""
        if self._ready:
            return
        async with self._lock:
            if self._ready:
                return
            resp = await self._post({
                "jsonrpc": "2.0",
                "method": "initialize",
                "params": {
                    "protocolVersion": CG_PROTOCOL,
                    "capabilities": {},
                    "clientInfo": {"name": "kb-platform", "version": "1.0"},
                },
            }, method="initialize")
            if "error" in resp:
                raise ToolError(f"codegraph initialize 失败: {resp['error']}")
            log.info("codegraph MCP handshake ok: %s", CG_ENDPOINT)
            self._ready = True

    async def call_tool(self, name: str, arguments: dict[str, Any]) -> str:
        await self.ensure_init()
        resp = await self._post({
            "jsonrpc": "2.0",
            "method": "tools/call",
            # arguments 必须是 JSON 对象；传 None/字符串会被 -32602 拒绝
            "params": {"name": name, "arguments": arguments},
        }, method="tools/call", tool=name)
        if "error" in resp:
            err = resp["error"]
            raise ToolError(f"codegraph {name} 调用失败: "
                            f"[{err.get('code')}] {err.get('message')}")
        content = resp.get("result", {}).get("content", [])
        return "".join(c.get("text", "") for c in content
                       if c.get("type") == "text")


cg = CodegraphClient()


async def call_codegraph(kb_id: str, tool: str, **kwargs: Any) -> str:
    """统一入口：类型/权限校验 → 服务端注入 projectPath → 转发 → 降级重试。"""
    kb = await get_kb(kb_id, expect="code")
    # 生产：在此处调用你的权限校验（复用文档知识库权限模型）
    # projectPath 由服务端从元数据注入，绝不暴露给 agent（防越权查询）
    arguments: dict[str, Any] = {**kwargs, "projectPath": kb["repo_path"]}
    retryable = (httpx.ConnectError, httpx.ConnectTimeout, httpx.HTTPError)
    try:
        text = await cg.call_tool(tool, arguments)
    except retryable as e:
        # 连接失败/5xx/超时：服务器 A 不可达或异常，重试一次
        log.warning("codegraph 调用失败(%s)，5s 后重试一次: %s", type(e).__name__, e)
        await asyncio.sleep(5)
        try:
            text = await cg.call_tool(tool, arguments)
        except retryable as e2:
            raise ToolError(
                f"代码图谱服务不可达（{type(e2).__name__}: {e2}），"
                "请联系管理员检查服务器上的 codegraph 服务"
                "（文档类知识库不受影响）"
            ) from None
    # 统一响应包装，方便 agent / SDK 侧一致解析
    return json.dumps({"source": "codegraph", "kb_id": kb_id,
                       "project": kb["name"], "text": text},
                      ensure_ascii=False)


# =====================================================================
# M1: 远端探活（服务在服务器 A，由 A 上的 systemd 托管，本进程只探测）
# =====================================================================
_health_state = {"codegraph": "unknown", "last_ok": None}
_bg_started = False


async def health_loop() -> None:
    while True:
        try:
            await cg.call_tool("codegraph_status", {})
            if _health_state["codegraph"] != "ok":
                log.info("codegraph 健康检查恢复")
            _health_state["codegraph"] = "ok"
        except Exception as e:                       # noqa: BLE001
            _health_state["codegraph"] = "down"
            log.warning("codegraph 健康检查失败: %s", e)
        await asyncio.sleep(HEALTH_INTERVAL_S)


def ensure_background() -> None:
    """首个工具调用时懒启动后台探活任务（避免依赖 lifespan API 版本差异）。"""
    global _bg_started
    if not _bg_started:
        _bg_started = True
        asyncio.get_running_loop().create_task(health_loop())


# =====================================================================
# 文档类工具（占位：替换为你现有的检索实现）
# =====================================================================
@mcp.tool()
async def doc_search(kb_id: str, query: str, top_k: int = 5) -> str:
    """语义检索文档类知识库，返回最相关的文档片段列表。
    仅 document 类知识库可用。"""
    ensure_background()
    kb = await get_kb(kb_id, expect="document")
    # --- 替换点：接你现有的向量检索 / ES 检索 ---
    # hits = await doc_retriever.search(kb["id"], query, top_k=top_k)
    hits = [{"title": f"[{kb['name']}] 关于「{query}」的片段",
             "content": "……（示例）", "score": 0.9}]
    return json.dumps({"source": "document", "kb_id": kb_id, "hits": hits},
                      ensure_ascii=False)


# =====================================================================
# 代码类工具（路由到服务器 A 上的 codegraph）
# =====================================================================
@mcp.tool()
async def code_explore(kb_id: str, query: str, max_files: int | None = None) -> str:
    """代码图谱一步探索：返回相关符号的带行号源码、符号间调用链与影响面。
    适合「X 怎么工作 / 请求如何到达数据库 / 谁调用了它」一类问题，
    一次调用通常即可作答，无需再逐个读文件。仅 code 类知识库可用。"""
    ensure_background()
    args: dict[str, Any] = {"query": query}
    if max_files is not None:
        args["maxFiles"] = max_files
    return await call_codegraph(kb_id, "codegraph_explore", **args)


@mcp.tool()
async def code_search(kb_id: str, symbol: str) -> str:
    """按名称在代码库中定位符号（定义位置）。仅 code 类知识库可用。"""
    ensure_background()
    return await call_codegraph(kb_id, "codegraph_search", name=symbol)


@mcp.tool()
async def code_node(kb_id: str, symbol: str) -> str:
    """查看单个符号的源码及其调用方/被调方链路。仅 code 类知识库可用。"""
    ensure_background()
    return await call_codegraph(kb_id, "codegraph_node", symbol=symbol)


@mcp.tool()
async def code_callers(kb_id: str, symbol: str) -> str:
    """查询谁调用了某函数/方法（列出每处调用所在行）。仅 code 类知识库可用。"""
    ensure_background()
    return await call_codegraph(kb_id, "codegraph_callers", symbol=symbol)


@mcp.tool()
async def code_callees(kb_id: str, symbol: str) -> str:
    """查询某函数/方法调用了哪些下游函数。仅 code 类知识库可用。"""
    ensure_background()
    return await call_codegraph(kb_id, "codegraph_callees", symbol=symbol)


@mcp.tool()
async def code_impact(kb_id: str, symbol: str) -> str:
    """评估修改某符号的影响范围（爆炸半径），改代码前用。仅 code 类知识库可用。"""
    ensure_background()
    return await call_codegraph(kb_id, "codegraph_impact", symbol=symbol)


@mcp.tool()
async def code_status(kb_id: str) -> str:
    """查看代码图谱索引健康度：文件/节点/边数量、索引是否过期。仅 code 类知识库可用。"""
    ensure_background()
    return await call_codegraph(kb_id, "codegraph_status")


# =====================================================================
# 平台自身健康（聚合状态，供网关/运维探活）
# =====================================================================
@mcp.tool()
async def kb_health() -> str:
    """查看本服务及后端依赖（文档检索、代码图谱）的健康状态。"""
    ensure_background()
    return json.dumps({
        "service": "kb-platform-mcp",
        "codegraph": {
            "endpoint": CG_ENDPOINT,
            "status": _health_state["codegraph"],    # ok / down / unknown
        },
    }, ensure_ascii=False)


if __name__ == "__main__":
    # 本地开发：
    #   python unified_kb_mcp.py
    #   → http://127.0.0.1:8000/mcp
    #
    # 生产（推荐 uvicorn，多 worker 时每个 worker 各有一份客户端/探活）：
    #   uvicorn unified_kb_mcp:mcp.streamable_http_app --factory \
    #           --host 0.0.0.0 --port 8000
    #
    # 服务器 A 上需已运行（systemd 托管）：
    #   codegraph serve --http --http-addr 127.0.0.1:8111
    #   平台经 nginx 反代 + 防火墙白名单访问 http://A:8111/mcp
    mcp.run(
        transport="streamable-http",
        host=os.environ.get("MCP_HOST", "127.0.0.1"),
        port=int(os.environ.get("MCP_PORT", "8000")),
    )
