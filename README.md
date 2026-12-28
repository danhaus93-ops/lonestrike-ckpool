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

## Carried patch: any name will do (any-names.patch)
What a miner is called is no reason to turn it away. Upstream has several:
- SV2 names were raw bytes, and one that is not valid UTF-8 crashed the pool at
  the next stats write up to 1.9.0 (r11 carried upstream's fix as
  bad-names.patch). Since 1.9.1 only printable ASCII is taken: a worker called
  "Büro" or "矿工" would have stopped mining over SV2 with the update.
- Since 1.9.2 the same goes for what the miner says of itself when it connects
  (vendor, hardware, firmware, device), only that it gets no answer at all.
  NerdQAxe firmware sends its model as the vendor, and two models are called
  NerdOCTAXE-γ and NerdHaxe-γ.
- On both ports a slash, a comma or a control character anywhere in the name is
  refused, and a blank before or after a pasted address makes it an invalid one.

The patch takes them all. `tidy_workername()` drops the blanks around a name and
before the dot that ends the address, makes blanks of control characters and
question marks of bytes that are not valid UTF-8; the result is always safe to
write. Slash and comma are refused only in the part before the dot, which
becomes the name of a file and is an address anyway. A V1 message with broken
bytes in it is repaired and read again before the connection is closed for it.
A share is checked against the name as tidied. Without a valid address in front
a miner is still turned away: nobody would know whom it mines for. The cases are
in test/sv2_groups.c, which the image build runs. Applied by default
(LS_ANY_NAMES_PATCH=1).

## Carried patch: every template once in memory (one-template.patch)
Upstream builds a workbase from the node's block template and then keeps the
template's json beside it (`gbtdoc`) for as long as the workbase lives, ten
minutes. Only `block_update()` reads it, to copy the transactions and work out
the merkle branches and the witness commitment. On mainnet it is about 5 MB,
twenty times over. The patch takes it out of the workbase once those are done,
and frees it after the new job has gone out to the miners, so nothing waits for
it. With blocks as big as mainnet's, in a test with the settings below, the
engine then needs about half the memory. Applied by default
(LS_ONE_TEMPLATE_PATCH=1).

## Freed memory goes back (r14)
`ckpool-start` sets `MALLOC_ARENA_MAX=1`, `MALLOC_MMAP_THRESHOLD_=131072` and
`MALLOC_TRIM_THRESHOLD_=131072`, unless they are set already. glibc gives nearly
every thread of a program an arena of its own, up to eight per core, and keeps
in it what was freed; with a new template of several MB every 30 seconds the
engine held 350 MB after an hour and a half and 500 MB after a few days on a
6-core Umbrel. The time from a new block to a miner's first job stays the same.

## ckpool 1.9.2
What changed for our patches with this pin (from c6650dd, 51 commits earlier):
sv2-sharelog and sv2-ack-each-share only moved. sv2-target-grace: upstream
rewrote the line that notes a job's difficulty (work a miner declares itself
keeps its first one); ours sits after it. rental-difficulty: V1 clients now have
a history of their last 16 difficulties instead of one old one, so a rental's
start goes in through init_client_diff(). bad-names.patch is replaced by
any-names.patch.

## What the engine says of itself (r12)
At every start `ckpool-start` writes `engine.json` beside the logs, for example
`{"name":"ckpool-solo","version":"1.9.2","commit":"c7f288b..."}`. The version is read
from the source during the build. LoneStrike's dashboard shows it in its footer
(3.9.57). If the file can't be written, the engine starts all the same.
