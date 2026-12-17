# Siphon MCP adapter: one uvicorn process on port 8000, non-root, locked dependencies.
# Build context: server/. Base images are pinned by multi-arch index digest
# (linux/amd64 and linux/arm64).

FROM ghcr.io/astral-sh/uv:0.13.15@sha256:9e1afff0fa28872489c48436636abdb8b81f1a7cb4ad2052e73cb28b834f0027 AS uv

FROM python:3.12.16-slim-trixie@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 AS build
ARG SOURCE_DATE_EPOCH
COPY --from=uv /uv /usr/local/bin/uv
ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_NO_CACHE=1 \
    UV_PYTHON_DOWNLOADS=never \
    UV_PYTHON=/usr/local/bin/python3.12 \
    UV_PROJECT_ENVIRONMENT=/app/.venv
WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN uv sync --locked --no-dev --no-install-project
COPY siphon_mcp ./siphon_mcp
RUN /usr/local/bin/python3.12 -m compileall -q siphon_mcp

FROM python:3.12.16-slim-trixie@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
RUN groupadd --system --gid 65532 siphon \
    && useradd --system --uid 65532 --gid 65532 --no-create-home \
        --home-dir /nonexistent --shell /usr/sbin/nologin siphon \
    && install -d -o 65532 -g 65532 -m 0700 /var/lib/siphon-mcp
COPY --from=build /app /app
ENV PATH=/app/.venv/bin:$PATH \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    SIPHON_MCP_DATABASE=/var/lib/siphon-mcp/jobs.sqlite3
WORKDIR /app
USER 65532:65532
EXPOSE 8000
ENTRYPOINT ["/app/.venv/bin/uvicorn", "siphon_mcp.runtime:configured_app", "--factory", \
    "--app-dir", "/app", "--host", "0.0.0.0", "--port", "8000", "--workers", "1", \
    "--lifespan", "on", "--no-proxy-headers", "--no-server-header", \
    "--timeout-graceful-shutdown", "30"]
