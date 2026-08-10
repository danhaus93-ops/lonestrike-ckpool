# lonestrike-ckpool — SV2-enabled ckpool-solo engine image
#
# Recipe validated empirically 2026-08-10: clone --recurse-submodules →
# autogen → configure --enable-sv2 → make produced a working binary with
# configure reporting "SV2 (Stratum V2).....: yes", --btcsolo and
# --log-shares present, and `donation` defaulting to 0 (zero-fee claim
# preserved; values <0.1 clamp to 0 in source).
#
# CRITICAL: src/secp256k1 is a git SUBMODULE (bitcoin-core/secp256k1).
# Tarball builds produce a NON-SV2 binary silently — always clone with
# --recurse-submodules. --enable-sv2 (explicit, not auto) makes configure
# hard-fail if SV2 deps are missing, so a dep regression can never ship
# a silent V1-only image.
#
# Drop-in for the existing compose contract:
#   user: "1000:1000"
#   command: ["--btcsolo","--log-shares","--config","/etc/ckpool/ckpool.conf"]
#   volumes: /etc/ckpool (conf), /var/log/ckpool (logs + sharelogs)

# ── build stage ─────────────────────────────────────────────────────────
FROM debian:bookworm-slim AS build

ARG CKPOOL_REPO=https://github.com/ckolivas/ckpool.git
# Pin to an exact upstream commit at build time (workflow input).
# "master" only for local experiments — never for a published image.
ARG CKPOOL_COMMIT=master

# NOTE: yasm intentionally omitted (GoBrrr lesson) — prevents SHA-NI/AVX
# assembly paths that break older/non-standard CPUs.
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential autoconf automake libtool pkgconf git ca-certificates \
    libzmq3-dev libsodium-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /opt
RUN git clone --recurse-submodules "$CKPOOL_REPO" ckpool \
    && cd ckpool \
    && git checkout "$CKPOOL_COMMIT" \
    && git submodule update --init --recursive

WORKDIR /opt/ckpool
# LoneStrike patch: upstream's SV2 share path accounts shares but never
# writes sharelog lines (the write lives only in the V1 mining.submit
# parser) — this mirrors the V1 write inside stratifier_sv2_submit_share
# so --log-shares covers both families. sha256-guarded; a corrupted patch
# fails the build instead of shipping a silent unpatched engine.
COPY sv2-sharelog.patch /tmp/sv2-sharelog.patch
RUN echo "214b8dd1ce0f306c83c505821a57012b32a718f89ae5f364d74cb8a334ae5de7  /tmp/sv2-sharelog.patch" | sha256sum -c - \
    && git apply /tmp/sv2-sharelog.patch \
    && grep -q "LoneStrike patch: SV2 shares" src/stratifier.c

# Explicit CFLAGS (GoBrrr lesson): stops -march=native leaking QEMU CPU
# features into arm64 cross-builds; configure adds -march=armv8-a itself.
RUN ./autogen.sh \
    && CFLAGS="-O2 -Wall" ./configure --enable-sv2 \
    && make -j"$(nproc)" \
    # belt-and-suspenders: refuse to ship a binary without SV2 wired in
    && strings src/ckpool | grep -q sv2url \
    && src/ckpool --help | grep -q -- --btcsolo \
    && src/ckpool --help | grep -q -- --log-shares

# ── runtime stage ───────────────────────────────────────────────────────
FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    libzmq5 libsodium23 \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /etc/ckpool /var/log/ckpool \
    && chown -R 1000:1000 /etc/ckpool /var/log/ckpool

COPY --from=build /opt/ckpool/src/ckpool /usr/local/bin/ckpool
COPY --from=build /opt/ckpool/src/ckpmsg /usr/local/bin/ckpmsg

USER 1000:1000
ENTRYPOINT ["/usr/local/bin/ckpool"]
CMD ["--btcsolo", "--log-shares", "--config", "/etc/ckpool/ckpool.conf"]
