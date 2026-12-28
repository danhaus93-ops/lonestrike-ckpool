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
# parser). sv2-sharelog.patch writes the same line, with the same fields and
# the V1 error text and number, for every SV2 share that reaches a workbase:
# accepted, stale, ntime out of range, duplicate and above target, so
# --log-shares covers both protocols. sha256-guarded; a corrupted or stale
# patch fails the build instead of shipping a silent unpatched engine.
#
# Regenerated for c6650dd (LoneStrike 3.8.0, which turns SV2 on); the 3e9f00b
# version no longer applied. ON by default: building without it
# (LS_SV2_SHARELOG_PATCH=0) gives an engine whose SV2 miners are invisible to
# everything that reads the share log.
ARG LS_SV2_SHARELOG_PATCH=1
COPY sv2-sharelog.patch /tmp/sv2-sharelog.patch
RUN touch /opt/lonestrike-patches \
    && if [ "$LS_SV2_SHARELOG_PATCH" = "1" ]; then \
      echo "358e3fe7caacd134a57f8b26f1513265521e970c73725d04ec033fdb4b993662  /tmp/sv2-sharelog.patch" | sha256sum -c - \
      && git apply /tmp/sv2-sharelog.patch \
      && grep -q "ls_sv2_write_sharelog" src/stratifier.c \
      && echo "sv2-sharelog.patch" >> /opt/lonestrike-patches; \
    fi \
    # the fixes this build exists for (fail the build if a pin ever lacks them):
    # c6c7d05 escapes the validateaddress username (crafted usernames crashed pools),
    # 1bc9ee2 appends to share logs instead of truncating them
    && grep -q 'yyjson_mut_pack("{ss,s\[s\]}", "method", "validateaddress"' src/bitcoin.c \
    && ! grep -q 'snprintf(rpc_req, 128' src/bitcoin.c \
    && ! grep -q 'yyjson_mut_write_file(fname' src/stratifier.c

# LoneStrike patch: an SV2 share needs to meet the lower of its job's target
# and the channel's current one. Upstream already takes V1 shares this way
# after a retarget (parse_submit: "very few clients do this properly"), but
# its SV2 path holds each job to the target it was sent with. NerdQAxe
# firmware applies SetTarget to the job it is already mining, so every time
# vardiff eased its target, the shares between the two came back "Above
# target" (~0.3% of its shares on LoneStrike 3.8.3). r5 also keeps the target
# before the current one for jobs sent before the last change, like V1's
# old_diff: an eased-then-raised target still rejected shares found in
# between (1 in 4,633 on 3.8.4). Blocks were never at risk: submission_diff()
# tests every share against the network first.
# sha256-guarded like the patch above; the build fails if it stops applying.
ARG LS_SV2_TARGET_GRACE_PATCH=1
COPY sv2-target-grace.patch /tmp/sv2-target-grace.patch
RUN if [ "$LS_SV2_TARGET_GRACE_PATCH" = "1" ]; then \
      echo "f477ccceb2d18e245aee6ab13b03be20662be5e38406330f6c9f17209991d104  /tmp/sv2-target-grace.patch" | sha256sum -c - \
      && git apply /tmp/sv2-target-grace.patch \
      && grep -q "LoneStrike: accept the lower" src/sv2_strat.c \
      && grep -q "as V1's diff_changes do" src/sv2_strat.c \
      && echo "sv2-target-grace.patch" >> /opt/lonestrike-patches; \
    fi

# LoneStrike patch: each accepted SV2 share gets its own SubmitShares.Success
# as soon as it is accepted. Upstream batches successes (up to 10, spec
# 5.3.13) and sends a lone share's from a one-second tick, so miners that time
# a share from submit to Success (AxeOS, HashWatcher) read 1-2 s of latency on
# a LAN. A home miner sends a share every few seconds, so batching saves next
# to nothing here. sv2_success_batch_max is 1; above 1 upstream's batching runs
# unchanged. Errors were always sent at once. Its case in test/sv2_groups.c
# (run below) builds on the grace patch's helpers, so it needs that patch.
# sha256-guarded like the patches above.
ARG LS_SV2_ACK_EACH_SHARE_PATCH=1
COPY sv2-ack-each-share.patch /tmp/sv2-ack-each-share.patch
RUN if [ "$LS_SV2_ACK_EACH_SHARE_PATCH" = "1" ]; then \
      echo "4d0cab51835e72db1d5370ecaa6ca046805b4661d87b0852868869031a311c5c  /tmp/sv2-ack-each-share.patch" | sha256sum -c - \
      && git apply /tmp/sv2-ack-each-share.patch \
      && grep -q "static unsigned int sv2_success_batch_max = 1;" src/sv2_strat.c \
      && grep -q "check_ls_ack_each_share();" test/sv2_groups.c \
      && echo "sv2-ack-each-share.patch" >> /opt/lonestrike-patches; \
    fi

# LoneStrike patch: rented hashrate gets the highdiff port's start and floor
# (500,000 in LoneStrike) on whichever port it connects to: by its software's
# name (NiceHash) or a tag in its worker name (.braiins, .nicehash, .rental,
# .hashpower, .mrr). A named one's difficulty goes out before its first job.
# Every other miner is untouched. sha256-guarded like the patches above.
ARG LS_RENTAL_DIFF_PATCH=1
COPY rental-difficulty.patch /tmp/rental-difficulty.patch
RUN if [ "$LS_RENTAL_DIFF_PATCH" = "1" ]; then \
      echo "442e60a4dc53a5cac6e146c8d7e665029908843a6025750dbd4e40f348da8f15  /tmp/rental-difficulty.patch" | sha256sum -c - \
      && git apply /tmp/rental-difficulty.patch \
      && test "$(grep -c "client_apply_rental_diff(client)" src/stratifier.c)" = 2 \
      && echo "rental-difficulty.patch" >> /opt/lonestrike-patches; \
    fi

# LoneStrike patch: one stratum sender thread, so a client's difficulty can't be
# overtaken by its first job (with several, up to 1 in 100 rentals mined their
# first job at a difficulty of 1). sha256-guarded like the patches above; its
# context has rental-difficulty.patch before it, so it needs that patch.
ARG LS_ONE_SENDER_PATCH=1
COPY one-sender.patch /tmp/one-sender.patch
RUN if [ "$LS_ONE_SENDER_PATCH" = "1" ]; then \
      echo "8237075ce5804fee80dd871ffc329d6fdc04426df886d913da8dc1f39a3fba4e  /tmp/one-sender.patch" | sha256sum -c - \
      && git apply /tmp/one-sender.patch \
      && grep -q 'create_ckmsgqs("ssender", &ssend_process, 1)' src/stratifier.c \
      && echo "one-sender.patch" >> /opt/lonestrike-patches; \
    fi

# LoneStrike patch: the status files write a hashrate with five digits instead
# of three, so the dashboard's two digits after the point are real ones at any
# size (100.11T was 100T, 65.14T was 65.1T). One number format in one function;
# nothing about shares or blocks. sha256-guarded like the patches above.
ARG LS_FINER_RATES_PATCH=1
COPY finer-rates.patch /tmp/finer-rates.patch
RUN if [ "$LS_FINER_RATES_PATCH" = "1" ]; then \
      echo "1541d1b9e3eda3396e155877493cb85f3f8aa607d1835af3024ba3b2176ee7f6  /tmp/finer-rates.patch" | sha256sum -c - \
      && git apply /tmp/finer-rates.patch \
      && grep -q '"%.5g%s", dval, suffix' src/libckpool.c \
      && echo "finer-rates.patch" >> /opt/lonestrike-patches; \
    fi

# LoneStrike patch: any name will do, a worker's and what a miner calls itself.
# Upstream takes only plain ASCII from an SV2 miner since 1.9.1, and since 1.9.2
# gives no answer at all to one whose vendor or model has another letter in it:
# two models of the NerdQAxe family have a Greek gamma in their names
# (NerdOCTAXE-γ, NerdHaxe-γ) and could not connect. On both ports it also turns
# away a slash, a comma or a stray blank or newline in the worker's name. This
# takes them all: a worker's own part may hold anything, blanks around a name
# go, and what is no valid text is repaired, so it can't break the stats files.
# sha256-guarded like the patches above; it goes on top of all of them.
ARG LS_ANY_NAMES_PATCH=1
COPY any-names.patch /tmp/any-names.patch
RUN if [ "$LS_ANY_NAMES_PATCH" = "1" ]; then \
      echo "ed743875805f5bc99794f53f54a943333883845f3dfb6559d648db8372f48fb1  /tmp/any-names.patch" | sha256sum -c - \
      && git apply /tmp/any-names.patch \
      && grep -q "LoneStrike: any name will do" src/libckpool.c \
      && test "$(grep -c '!read_name(&p, end, out->' src/sv2_codec.c)" = 7 \
      && grep -q "buf = tidy_workername(strdupa(buf));" src/stratifier.c \
      && echo "any-names.patch" >> /opt/lonestrike-patches; \
    fi

# LoneStrike patch: every block template once in memory, not twice. Upstream keeps
# the node's whole answer (json) beside the workbase that it built from it, and
# with it as long as a job can still be mined on, ten minutes: some 20 of them at
# 5 MB each on mainnet, which nothing reads again. It is let go of as soon as the
# new job is out. sha256-guarded like the patches above.
ARG LS_ONE_TEMPLATE_PATCH=1
COPY one-template.patch /tmp/one-template.patch
RUN if [ "$LS_ONE_TEMPLATE_PATCH" = "1" ]; then \
      echo "72dde6deece2a6a3b0d109d713b004cec051567e708d797292a880138b31e880  /tmp/one-template.patch" | sha256sum -c - \
      && git apply /tmp/one-template.patch \
      && test "$(grep -c 'wb->gbtdoc = NULL;' src/stratifier.c)" = 1 \
      && test "$(grep -c 'yyjson_doc_free(gbtdoc);' src/stratifier.c)" = 1 \
      && echo "one-template.patch" >> /opt/lonestrike-patches; \
    fi

# r12: what this engine calls itself, for the dashboard's footer. It is read out of
# the source that is built, so it can't say anything else than what runs.
RUN sed -n 's/^AC_INIT(\[ckpool\],\[\([0-9][0-9.]*\)\].*/\1/p' configure.ac > /opt/ckpool-version \
    && grep -qE '^[0-9]+(\.[0-9]+)+$' /opt/ckpool-version && cat /opt/ckpool-version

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
    && src/ckpool --help | grep -q -- --log-shares \
    # the retarget grace and ack-each-share patches carry their own cases in
    # test/sv2_groups.c: run them, so a pin where a patch still applies but no
    # longer works fails here
    && if grep -qxE "sv2-(target-grace|ack-each-share)\.patch" /opt/lonestrike-patches; then \
         make -C test sv2_groups && test/sv2_groups; \
       fi \
    # and upstream's own cases for the stats files, for each job's difficulty and for names
    && make -C test api_handlers reject_stats base64 && test/api_handlers && test/reject_stats && test/base64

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
COPY --from=build /opt/ckpool-version /usr/share/doc/ckpool/VERSION
# ...and that LoneStrike modified it, with which patches (GPLv3 section 5a).
COPY --from=build /opt/lonestrike-patches /tmp/lonestrike-patches
RUN printf 'ckpool built from https://github.com/ckolivas/ckpool commit %s\n' "$CKPOOL_COMMIT" > /usr/share/doc/ckpool/SOURCE \
    && if [ -s /tmp/lonestrike-patches ]; then \
         printf 'modified by LoneStrike with these patches, from https://github.com/danhaus93-ops/lonestrike-ckpool:\n' >> /usr/share/doc/ckpool/SOURCE \
         && sed 's/^/  /' /tmp/lonestrike-patches >> /usr/share/doc/ckpool/SOURCE; \
       fi \
    && rm -f /tmp/lonestrike-patches

# A crash leaves /tmp/ckpool (pid files, sockets) in the container. Started
# again as PID 1, ckpool reads its own pid in main.pid, decides another
# instance is running and quits ("Process main pid 1 still exists"), on every
# restart, forever. The directory belongs to this container alone, so clear it
# before starting. And say which engine this is: engine.json beside the logs,
# where LoneStrike's dashboard reads it (r12). No engine waits for that, or
# stops because of it.
COPY ckpool-start /usr/local/bin/ckpool-start
RUN sed -i "s/@COMMIT@/$CKPOOL_COMMIT/" /usr/local/bin/ckpool-start \
    && chmod 755 /usr/local/bin/ckpool-start \
    && ! grep -q '@COMMIT@' /usr/local/bin/ckpool-start

USER 1000:1000
ENTRYPOINT ["/usr/local/bin/ckpool-start"]
CMD ["--btcsolo", "--log-shares", "--config", "/etc/ckpool/ckpool.conf"]
