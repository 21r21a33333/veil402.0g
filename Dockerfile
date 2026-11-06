# syntax=docker/dockerfile:1.7
#
# One build for the whole workspace, four images out of it.
#
# cargo-chef splits dependency compilation from source compilation, so editing
# our crates does not rebuild the dep tree; BuildKit cache mounts persist the
# registry and target directory between builds. The three binaries are cooked
# and built together in one stage — they share almost every dependency, and
# compiling them separately would pay for alloy and walletkit three times.
#
# Runtimes are distroless: no shell, no package manager, nothing to pivot to.
# The daemon spawns the gnark prover directly as an executable rather than
# through a shell, so it needs no interpreter — and the prover is built with
# CGO_ENABLED=0 so it carries its own libc.
#
# Select an image with --target: daemon, gateway, relay, console.
#
#   docker buildx build --target daemon -t veil402-daemon .

# --- rust ---------------------------------------------------------------
# Ahead of the workspace's 1.94.1 MSRV. Digest-pinned, like every base here: a
# tag is a moving target, and the enclave's PCR0 is a hash of the image it is
# built from. The KMS key gates on the signing certificate rather than on PCR0,
# so a republished base would not lock anyone out — it would do something
# worse, and quietly: the measurement a buyer checks against the registry would
# stop matching the source it claims to be.
FROM rust:1.97-bookworm@sha256:0e2bcaef56d041a486784e54104a81aebe0da44bd03019bd70bc0401e42e4a97 AS chef
RUN cargo install cargo-chef --locked
WORKDIR /app

FROM chef AS planner
COPY . .
RUN cargo chef prepare --recipe-path recipe.json

FROM chef AS builder
# Incremental artifacts are per-machine and worthless in a cache mount.
ENV CARGO_INCREMENTAL=0
COPY --from=planner /app/recipe.json recipe.json
# cook and build take identical flags, or the cooked layer misses.
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    --mount=type=cache,target=/app/target,sharing=locked \
    cargo chef cook --release --locked --recipe-path recipe.json \
      -p veil402-daemon -p veil402-gateway -p veil402-relay
COPY . .
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    --mount=type=cache,target=/app/target,sharing=locked \
    cargo build --release --locked \
      -p veil402-daemon -p veil402-gateway -p veil402-relay \
 && mkdir -p /out \
 && cp target/release/veil402-daemon target/release/veil402-gateway \
       target/release/veil402-relay target/release/enclaved /out/ \
 && strip /out/* \
 # A directory the runtime can own, so a named volume mounted over it is
 # writable by the non-root user rather than by root alone.
 && mkdir -p /state && chown 65532:65532 /state

# --- gnark prover -------------------------------------------------------
# Static, so the distroless runtime needs nothing to run it.
FROM golang:1.24-bookworm@sha256:1a6d4452c65dea36aac2e2d606b01b4a029ec90cc1ae53890540ce6173ea77ac AS prover
WORKDIR /src
COPY prover/veil402-gnark/go.mod prover/veil402-gnark/go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download
COPY prover/veil402-gnark/ ./
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /veil402-gnark .

# --- console ------------------------------------------------------------
FROM node:22-bookworm-slim@sha256:5ec23b7c622b00547753bc6ffd78085dd868a68aeb41c8e0a1418f033e13d96d AS web
WORKDIR /web
COPY web/package.json web/package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci
COPY web/ ./
# Where the console's Playground button points. Vite inlines it at build
# time, so it is an argument rather than an environment variable.
ARG VITE_PLAYGROUND_URL
# Same origin in production: Caddy proxies /api to the daemon, so the client's
# default base is correct and no CORS grant is needed.
RUN npm run build

# --- runtimes -----------------------------------------------------------
FROM gcr.io/distroless/cc-debian12:nonroot@sha256:9dac0a79194e45a7da0158a9c6da57b217585af0786db3845d1f0ec1a0dd182f AS daemon
COPY --from=builder /out/veil402-daemon /usr/local/bin/veil402-daemon
COPY --from=prover /veil402-gnark /usr/local/bin/veil402-gnark
# Tracked in git, so a clone carries the proving key and nothing fetches it.
COPY prover/veil402-gnark/artifacts/transaction-v4 /opt/veil402/artifacts/transaction-v4
COPY --from=builder --chown=65532:65532 /state /state
ENV VEIL_WORKER=/usr/local/bin/veil402-gnark \
    VEIL_ARTIFACTS=/opt/veil402/artifacts/transaction-v4 \
    VEIL_LISTEN=0.0.0.0:8402
EXPOSE 8402
ENTRYPOINT ["/usr/local/bin/veil402-daemon"]

FROM gcr.io/distroless/cc-debian12:nonroot@sha256:9dac0a79194e45a7da0158a9c6da57b217585af0786db3845d1f0ec1a0dd182f AS gateway
COPY --from=builder /out/veil402-gateway /usr/local/bin/veil402-gateway
# The seller proves its own settlements, so it carries the worker and keys too.
COPY --from=prover /veil402-gnark /usr/local/bin/veil402-gnark
COPY prover/veil402-gnark/artifacts/transaction-v4 /opt/veil402/artifacts/transaction-v4
COPY --from=builder --chown=65532:65532 /state /state
ENV VEIL_WORKER=/usr/local/bin/veil402-gnark \
    VEIL_ARTIFACTS=/opt/veil402/artifacts/transaction-v4 \
    VEIL_GATEWAY_BIND=0.0.0.0:8401
EXPOSE 8401
ENTRYPOINT ["/usr/local/bin/veil402-gateway"]

FROM gcr.io/distroless/cc-debian12:nonroot@sha256:9dac0a79194e45a7da0158a9c6da57b217585af0786db3845d1f0ec1a0dd182f AS relay
COPY --from=builder /out/veil402-relay /usr/local/bin/veil402-relay
COPY --from=builder --chown=65532:65532 /state /state
ENV VEIL_RELAY_BIND=0.0.0.0:8403
EXPOSE 8403
ENTRYPOINT ["/usr/local/bin/veil402-relay"]

# Caddy serves the console and is the only thing the internet reaches: it
# terminates TLS, passes /v1 through for agents, and puts the operator
# surface behind a password.
# --- the enclave ------------------------------------------------------
# Converted to an EIF by nitro-cli, so this image's content is what PCR0
# measures. Everything in it is therefore part of what a buyer is told they
# are trusting, which is the argument for keeping it to the binary, the
# prover and the proving keys — and nothing that could execute besides.
#
# The seed is not here and cannot be: it is agreed with KMS at boot, against
# a point this image fixes.
FROM gcr.io/distroless/cc-debian12:nonroot@sha256:9dac0a79194e45a7da0158a9c6da57b217585af0786db3845d1f0ec1a0dd182f AS enclave
COPY --from=builder /out/enclaved /usr/local/bin/enclaved
# The enclave proves its own settlements, so the prover rides along.
COPY --from=prover /veil402-gnark /usr/local/bin/veil402-gnark
COPY prover/veil402-gnark/artifacts/transaction-v4 /opt/veil402/artifacts/transaction-v4
# Root inside the enclave is not root on the parent: the whole machine is
# the boundary, and there is nobody else in here to be protected from.
USER root
ENTRYPOINT ["/usr/local/bin/enclaved"]

FROM caddy:2-alpine@sha256:ae5e525ca6773b0a4ce579c774cb39b3147e1576084139229517bdbcfe3ed812 AS console
COPY --from=web /web/dist /srv
COPY deploy/Caddyfile /etc/caddy/Caddyfile
EXPOSE 80 443

# The demo seller, and the buyer beside it. Node because that is what they
# are written in, and the same slim base the web build already pins.
FROM node:22-bookworm-slim@sha256:5ec23b7c622b00547753bc6ffd78085dd868a68aeb41c8e0a1418f033e13d96d AS agent
# The seller builds what it sells, so the thing that builds rides along. Its
# credentials do not: they are mounted, because a token baked into a layer is
# a token in every copy of the image.
RUN npm install -g @circle-fin/arc-studio-cli@1.2.2 \
 && mkdir -p /home/node/.arc-studio && chown -R node:node /home/node/.arc-studio
COPY demo/agent-a.mjs demo/agent-b.mjs /demo/
USER node
ENTRYPOINT ["node", "/demo/agent-b.mjs"]
