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

## Carried patch: SV2 retarget grace (sv2-target-grace.patch)
Upstream gap (found 2026-12-08 in c6650dd): after a retarget, V1 shares on
older jobs only need the lower of the old and new difficulty (parse_submit:
"very few clients do this properly"), but the SV2 path holds every job to the
target it was sent with (sv2_strat.c, channel_lookup_job_locked). NerdQAxe
firmware applies SetTarget to the job it is already mining (extended channels:
create_job_sv2_set_difficulty), so each time vardiff eased its target, its
shares between the two targets were rejected "Above target", about 0.3% of its
shares on LoneStrike 3.8.3, while the same miner on V1 had none. The patch
gives SV2 shares the V1 rule: the lower of the job's target and the one the
channel advertises when the share arrives, credited at that difficulty.
Since r5 (LoneStrike 3.8.5) it also keeps the target before the current one,
like V1's old_diff, for jobs sent before the last change: when vardiff eased
the target and raised it again while a job was still being mined, the shares
found at the eased target were still rejected (1 in 4,633 on 3.8.4). The
patch carries its own cases in test/sv2_groups.c, and the image build runs
them. Blocks were never at risk either way: submission_diff() tests every
share against the network before the share target. Applied by default
(LS_SV2_TARGET_GRACE_PATCH=1). Retire it when upstream does the same.

## Carried patch: SV2 share confirmations (sv2-ack-each-share.patch)
Upstream (c6650dd) batches SubmitShares.Success messages, as spec 5.3.13
allows: up to 10 shares, or whatever has waited when the connector's
one-second tick finds the batch a second old. AxeOS and HashWatcher time
each share from submit to its Success, so a Bitaxe sending a share every few
seconds read 1,000-2,000 ms of "response time" on a LAN round trip of
milliseconds, and the number stopped showing real network trouble. The patch
makes the batch size a variable, sv2_success_batch_max, set to 1: each
accepted share is confirmed as soon as it is accepted. Above 1, upstream's
batching runs unchanged, and upstream's own batching cases in
test/sv2_groups.c still run at its size of 10. Its own case checks that a
lone share is confirmed at once with nothing left for the age flush, and that
the shipped value is 1; it builds on the grace patch's test helpers, so it
needs that patch. Errors were always sent at once, and block submission never
waited on the Success. Applied by default (LS_SV2_ACK_EACH_SHARE_PATCH=1).
Retire it when upstream makes the batch size configurable.

## Carried patch: rentals on any port (rental-difficulty.patch)
NiceHash refuses a pool that starts it below a difficulty of 500,000, and
several PH/s at a home miner's start (10,000) is hundreds of shares a second.
Upstream's answer is a highdiff port (above 4000: LoneStrike's 4334), where
`highdiff` is everyone's start and floor. Since r7 (LoneStrike 3.9.32) a client
on any other port gets the same if it is rented hashrate: its software calls
itself NiceHash, or its worker name has a tag the renter chose (.braiins,
.nicehash, .rental, .hashpower, .mrr). A named one's `mining.set_difficulty`
goes out before its first job. Since r9 (LoneStrike 3.9.46) a letter after
.mrr makes it another name: a home miner called .MrRobot used to start at
500,000, too. Nothing changes for any other client, or on the
highdiff port, or for SV2 (a channel's difficulty comes from the hashrate it
declares). The dashboard's rental card goes by the same tags
(danhaus93-solostrike: api/src/rentals.js): keep them alike.
Blocks are not involved: submission_diff() tests every share against the
network first. Applied by default (LS_RENTAL_DIFF_PATCH=1).

## Carried patch: one stratum sender (one-sender.patch)
Upstream starts half as many sender threads as there are CPUs, all taking from
one queue. A client is sent its difficulty, then its first job; with two senders
the job can overtake the difficulty, and is then mined at 1. For a home miner
that is over with its next job. A rental of several PH/s sends thousands of
shares a second until then (up to 30 s). Measured on 8 CPUs with rentals
connecting 8 to 40 at a time: up to 1 in 100 in the wrong order, and none of
30,000 with one sender. Since r8 (LoneStrike 3.9.32) there is one. It only adds the
client to a message and hands it to the connector, which was always one thread;
shares and blocks don't pass through it. Applied by default
(LS_ONE_SENDER_PATCH=1); it needs rental-difficulty.patch before it. Retire it
if upstream keeps each client's messages in order.

## Carried patch: hashrates with five digits (finer-rates.patch)
Upstream writes the hashrates in its status files with three digits ("%.3g").
LoneStrike shows two digits after the point, so 100.11 TH/s read 100, and
between 10 and 100 TH/s the second digit was always a 0. Since r10 (LoneStrike
3.9.47) there are five, which cover every size. It is one number format in one
function; shares, difficulty and blocks don't pass through it, and the engine
reads the files back with strtod, so either form loads. Applied by default
(LS_FINER_RATES_PATCH=1).

## Carried patch: broken worker names (bad-names.patch)
SV2 carries a miner's name as raw bytes, and up to ckpool 1.9.0 the pool took
any of them. A name that is not valid UTF-8 can't be written into the stats
files: the JSON writer refuses the whole document, and the pool then emptied
the file it was about to replace and crashed on the missing text. One share from
such a miner was enough, at the next stats write (once a minute); every miner on
that address lost its saved hashrates, share counts and best share with the
file. Shown on r10 on December 25th 2026: segmentation fault, user file 0 bytes.
V1 names come out of JSON, which is always valid UTF-8, so only the SV2 port was
open to it. Blocks already submitted were never at risk.

The fix is upstream's own, from 1.9.1: b4d8ce97 (a failed write leaves the old
file alone, and stats are written so that they can always be read back),
2b1d5acd (the same for the block, share and pool.status lines) and 25c31848
(a long name is never cut in the middle of a character). There is one
difference. Upstream now takes only printable ASCII as an SV2 name, as the spec
says; ours takes every name that is valid UTF-8 and refuses the rest, so a miner
called "Büro" or "矿工" that mines today still does after the update. The SV2
share log line of sv2-sharelog.patch is written the same tolerant way.

Its cases are in test/sv2_groups.c (names over SV2) and test/api_handlers.c
(stats files); the image build runs both. Since r11. Applied by default
(LS_BAD_NAMES_PATCH=1), on top of the others. With a pin of 1.9.1 or later only
the UTF-8 part is left to carry.
