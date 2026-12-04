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
ARG BASE=debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
FROM ${BASE} AS build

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
#
# OFF by default since the v1.2.0-216 (c6650dd) rebuild: the patch targets
# 3e9f00b and upstream has since fixed the sharelog truncation itself
# (1bc9ee2, "Append to logshares rather than overwriting"). Only the SV2
# share-path write is still missing upstream, and LoneStrike 3.7.x runs V1
# only, so the V1 engine ships unpatched. Regenerate the SV2 half against the
# new base before turning SV2 on (v3.8.0) and build with LS_SV2_SHARELOG_PATCH=1.
ARG LS_SV2_SHARELOG_PATCH=0
COPY sv2-sharelog.patch /tmp/sv2-sharelog.patch
RUN if [ "$LS_SV2_SHARELOG_PATCH" = "1" ]; then \
      echo "cea32f923edc5ee70385a83ec9351b22429b6c508c92e76b2adf7bde4044df14  /tmp/sv2-sharelog.patch" | sha256sum -c - \
      && git apply /tmp/sv2-sharelog.patch \
      && grep -q "ls_sv2_write_sharelog" src/stratifier.c; \
    fi \
    # the fixes this build exists for (fail the build if a pin ever lacks them):
    # c6c7d05 escapes the validateaddress username (crafted usernames crashed pools),
    # 1bc9ee2 appends to share logs instead of truncating them
    && grep -q 'yyjson_mut_pack("{ss,s\[s\]}", "method", "validateaddress"' src/bitcoin.c \
    && ! grep -q 'snprintf(rpc_req, 128' src/bitcoin.c \
    && ! grep -q 'yyjson_mut_write_file(fname' src/stratifier.c

# Portable binary. ckpool's configure reads the BUILD machine's /proc/cpuinfo
# and compiles in SHA-NI (x86, now C intrinsics: leaving out yasm no longer
# stops it), AVX/SSE4 asm or ARMv8 crypto, chosen at build time with no runtime
# check. Built on a GitHub runner, the c6650dd image used SHA-NI and crashed with
# an illegal instruction on CPUs without it (an i5-8500T, Dec 4). Turn the
# detection off (the same switch getumbrel's docker-ckpool-solo build uses) and
# pass explicit CFLAGS/CXXFLAGS so configure doesn't add -march=native: the
# binary targets baseline x86-64 / armv8-a and runs on any CPU of either.
RUN sed -i "s/host_cpu = 'x86_64'/host_cpu = 'x86_64-disabled'/; s/host_cpu = 'aarch64'/host_cpu = 'aarch64-disabled'/" configure.ac \
    && ! grep -qE "host_cpu = '(x86_64|aarch64)'" configure.ac
RUN ./autogen.sh \
    && CFLAGS="-O2 -Wall" CXXFLAGS="-O2 -Wall" ./configure --enable-sv2 \
    && make -j"$(nproc)" \
    # refuse to ship CPU-specific instructions: SHA/AES extensions (x86 and ARM)
    # and AVX/AVX-512 registers
    && if objdump -d src/ckpool | grep -qE '[[:space:]](sha1rnds4|sha1nexte|sha1msg[12]|sha256rnds2|sha256msg[12]|sha256h2?|sha256su[01]|sha1[cmph]|sha1su[01]|aes(enc|dec|imc|keygenassist|e|d|mc|imc)[a-z]*)[[:space:]]|%[yz]mm'; then \
         echo "ERROR: ckpool contains CPU-specific instructions" >&2; exit 1; \
       fi \
    # belt-and-suspenders: refuse to ship a binary without SV2 wired in
    && strings src/ckpool | grep -q sv2url \
    && src/ckpool --help | grep -q -- --btcsolo \
    && src/ckpool --help | grep -q -- --log-shares

# ── runtime stage ───────────────────────────────────────────────────────
FROM ${BASE}
ARG CKPOOL_COMMIT

RUN apt-get update && apt-get install -y --no-install-recommends \
    libzmq5 libsodium23 \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /etc/ckpool /var/log/ckpool \
    && chown -R 1000:1000 /etc/ckpool /var/log/ckpool

COPY --from=build /opt/ckpool/src/ckpool /usr/local/bin/ckpool
COPY --from=build /opt/ckpool/src/ckpmsg /usr/local/bin/ckpmsg
# ckpool is GPLv3: ship its licence and say exactly which source this is.
COPY --from=build /opt/ckpool/COPYING /usr/share/doc/ckpool/COPYING
RUN printf 'ckpool built from https://github.com/ckolivas/ckpool commit %s\n' "$CKPOOL_COMMIT" > /usr/share/doc/ckpool/SOURCE

# A crash leaves /tmp/ckpool (pid files, sockets) in the container. Started
# again as PID 1, ckpool reads its own pid in main.pid, decides another
# instance is running and quits ("Process main pid 1 still exists"), on every
# restart, forever. The directory belongs to this container alone, so clear it
# before starting.
RUN printf '%s\n' '#!/bin/sh' 'rm -rf /tmp/ckpool' 'exec /usr/local/bin/ckpool "$@"' > /usr/local/bin/ckpool-start \
    && chmod 755 /usr/local/bin/ckpool-start

USER 1000:1000
ENTRYPOINT ["/usr/local/bin/ckpool-start"]
CMD ["--btcsolo", "--log-shares", "--config", "/etc/ckpool/ckpool.conf"]
