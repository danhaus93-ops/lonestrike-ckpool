# lonestrike-ckpool

SV2-enabled ckpool-solo engine image for LoneStrike. Pinned-commit builds
from upstream ckolivas/ckpool (GitHub mirror of the canonical Bitbucket).

## Why this exists
- getumbrel's docker-ckpool-solo is pinned years behind upstream
- Con's Stratum V2 landed in public source (sv2url/:3336, Noise via
  libsodium, bundled secp256k1 ellswift+schnorrsig, btcsolo supported)
- Owning the image = one auditable upstream SHA per release, bump = 1 ARG

## Validated (2026-08-10, in-container end-to-end)
- upstream commit **3e9f00b69b59c4f7e07ffa19c5286ddfd520adec** ("Include detection for derivative
  distributions."): clone --recurse-submodules -> autogen ->
  CFLAGS="-O2 -Wall" ./configure --enable-sv2 -> make = working binary
- configure summary: **SV2 (Stratum V2): yes** (libsodium found)
- --btcsolo and --log-shares (-L) both present (share-watcher contract)
- runtime libs: libzmq5 + libsodium23 only
- **donation defaults to 0** (values <0.1 clamp to 0; our conf template
  never sets it) -> "truly zero fees" preserved

## Traps this build avoids
1. src/secp256k1 is a git SUBMODULE — tarball builds silently produce a
   V1-only binary. Dockerfile clones with --recurse-submodules and
   greps the binary for sv2url before shipping.
2. --enable-sv2 is explicit, so missing deps hard-fail the build instead
   of auto-skipping SV2.
3. No yasm; explicit CFLAGS — arm64 cross-builds don't inherit QEMU CPU
   features (lessons inherited from gobrrr-ckpool).

## Release procedure
1. Actions -> "Build & Push ckpool image" -> run with:
   - ckpool_commit: exact upstream SHA (start with the validated one above)
   - image_tag: e.g. sv2-r1
2. Pin the pushed digest in compose: image@sha256:...
3. Parity harness (SV2_PLAN.md Phase 1) on the test rig BEFORE any
   community release: 24h soak, V1-only config, 13-point checklist.

## Carried patch: SV2 sharelog write (sv2-sharelog.patch)
Upstream gap (found 2026-08-10, still open in c6650dd): the SV2 share path
(stratifier_sv2_submit_share) does worker accounting but never writes
sharelog lines — the write exists only in the V1 mining.submit parser,
so --log-shares silently excludes SV2 shares. This patch writes the V1 line
(identical JSON fields, V1 error text and number) for every SV2 share that
reaches a workbase: accepted, stale, ntime out of range, duplicate, above
target. Regenerated for c6650dd for LoneStrike 3.8.0 and applied by default
(LS_SV2_SHARELOG_PATCH=1). Retire it when Con lands an equivalent fix.
