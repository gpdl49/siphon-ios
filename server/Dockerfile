# Siphon MCP adapter: one uvicorn process on port 8000, non-root, locked dependencies.
# Build context: server/. Base images are pinned by multi-arch index digest
# (linux/amd64 and linux/arm64).

FROM ghcr.io/astral-sh/uv:0.13.15@sha256:9e1afff0fa28872489c48436636abdb8b81f1a7cb4ad2052e73cb28b834f0027 AS uv

FROM python:3.12.16-slim-trixie@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 AS whisper-build
RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential ca-certificates cmake curl \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /tmp/whisper
# Build for the image architecture without specializing for the builder's CPU.
RUN curl --fail --silent --show-error --location --retry 3 --max-time 180 \
        https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/refs/tags/v1.8.2 -o source.tar.gz \
    && echo 'bcee25589bb8052d9e155369f6759a05729a2022d2a8085c1aa4345108523077  source.tar.gz' | sha256sum --check --strict \
    && tar -xzf source.tar.gz --strip-components=1 \
    && cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
        -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
    && cmake --build build --target whisper-cli --parallel 2
RUN curl --fail --silent --show-error --location --retry 3 --max-time 180 \
        https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-tiny.bin -o ggml-tiny.bin \
    && echo 'be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21  ggml-tiny.bin' | sha256sum --check --strict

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

FROM python:3.12.16-slim-trixie@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 AS media
RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg libass9 fonts-dejavu-core libstdc++6 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --system --gid 65532 siphon \
    && useradd --system --uid 65532 --gid 65532 --no-create-home \
        --home-dir /nonexistent --shell /usr/sbin/nologin siphon \
    && install -d -o 65532 -g 65532 -m 0700 /var/lib/siphon-mcp

FROM media AS test
COPY --from=uv /uv /usr/local/bin/uv
WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN uv sync --locked --no-install-project --no-cache
COPY siphon_mcp ./siphon_mcp
COPY tests ./tests
USER 65532:65532
RUN .venv/bin/python -B -m pytest -p no:cacheprovider -q

FROM media AS runtime
COPY --from=whisper-build /tmp/whisper/build/bin/whisper-cli /usr/local/bin/whisper-cli
COPY --from=whisper-build /tmp/whisper/ggml-tiny.bin /usr/local/share/whisper/ggml-tiny.bin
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
