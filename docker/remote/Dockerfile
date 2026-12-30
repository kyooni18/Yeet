# syntax=docker/dockerfile:1
# Yeet Remote with its web UI, built from this checkout. Build from the repository root:
#   docker build -f docker/remote/Dockerfile -t yeet-remote .
# Everything that must survive (config, keys, sessions, workspaces) lives in the /data volume.

FROM node:22-bookworm AS web
WORKDIR /src
COPY web/package.json web/package-lock.json web/
RUN cd web && npm ci
COPY web web
COPY frontend frontend
COPY Platforms Platforms
RUN cd web && npm run build

FROM swift:6.4-noble AS build
RUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-dev
WORKDIR /src
COPY Package.swift Package.resolved* ./
COPY Sources Sources
COPY tests Tests
COPY third_party/GenericAI third_party/GenericAI
COPY third_party/Tessera third_party/Tessera
# GenericAI does not compile on Linux, where URLError.Code(rawValue:) is optional. Patched in the image only.
RUN f=third_party/GenericAI/Sources/GenericAI/Cassette.swift \
    && sed -i 's/URLError(URLError\.Code(rawValue: \([^)]*\)))/URLError(linuxURLCode(\1))/g' "$f" \
    && printf '\nprivate func linuxURLCode(_ raw: Int) -> URLError.Code { let code: URLError.Code? = URLError.Code(rawValue: raw); return code ?? .unknown }\n' >> "$f"
RUN --mount=type=cache,target=/src/.build \
    swift build -c release --product yeet --static-swift-stdlib \
    && cp "$(swift build -c release --static-swift-stdlib --show-bin-path)/yeet" /tmp/yeet

FROM ubuntu:24.04
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates curl git libcurl4t64 libsqlite3-0 libxml2 openssh-client procps python3 ripgrep \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --uid 1000 --shell /bin/bash yeet 2>/dev/null || usermod -l yeet ubuntu
RUN mkdir -p /data/config /data/workspace && chown -R 1000:1000 /data
COPY --from=build /tmp/yeet /usr/local/bin/yeet
COPY --from=web /src/web/dist /usr/local/share/yeet/webui
COPY --chmod=755 docker/remote/serve.sh /usr/local/bin/yeet-serve
ENV YEET_CONFIG_DIR=/data/config HOME=/data/workspace LANG=C.UTF-8 TERM=xterm-256color
USER 1000:1000
WORKDIR /data/workspace
EXPOSE 7331
CMD ["yeet-serve"]
