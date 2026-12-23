# codegraph-mcp — 官方 codegraph(stdio) + supergateway 桥接为 Streamable HTTP
# 构建: docker build -t codegraph-mcp .
# 运行: docker run -d -p 8111:8111 -e CG_TOKEN=<token> -v <仓库目录>:/data/repos codegraph-mcp

FROM node:22-slim

# 构建期预装，运行期零网络依赖
RUN npm install -g @colbymchenry/codegraph supergateway

# 非 root 用户
RUN useradd -m -u 10001 cg \
    && mkdir -p /data/repos \
    && chown -R cg:cg /data

COPY --chown=cg:cg entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

USER cg
WORKDIR /data

# CG_TOKEN 不写入镜像，运行时传入: -e CG_TOKEN=<token>
EXPOSE 8111

# 日志直出 stdout/stderr（docker logs 可见）
ENTRYPOINT ["/entrypoint.sh"]
