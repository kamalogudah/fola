# Container image for the Folagem registry (registry.fola.dev).
# Build from the repository root:
#   docker build -f deploy/registry/Dockerfile -t folagem-registry .
FROM debian:bookworm-slim AS build
ARG ZIG_VERSION=0.16.0
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-$(uname -m)-linux-${ZIG_VERSION}.tar.xz" \
    | tar -xJ -C /opt && ln -s /opt/zig-*/zig /usr/local/bin/zig
WORKDIR /src
COPY build.zig build.zig.zon ./
COPY src ./src
RUN zig build-exe src/folagem_registry_server.zig -O ReleaseSafe -femit-bin=/folagem-registry

FROM debian:bookworm-slim
RUN useradd --system --home /var/lib/folagem-registry --shell /usr/sbin/nologin registry \
    && mkdir -p /var/lib/folagem-registry && chown registry /var/lib/folagem-registry
COPY --from=build /folagem-registry /usr/local/bin/folagem-registry
USER registry
VOLUME /var/lib/folagem-registry
EXPOSE 8080
HEALTHCHECK CMD ["/bin/bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /health HTTP/1.1\\r\\nHost: x\\r\\n\\r\\n' >&3 && grep -q '200 OK' <&3"]
ENTRYPOINT ["folagem-registry"]
CMD ["serve", "--root", "/var/lib/folagem-registry", "--listen", "0.0.0.0:8080"]
