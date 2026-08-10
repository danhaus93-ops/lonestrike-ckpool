# Upstream report — SV2 shares are never written to sharelogs (--log-shares)

File on: bitbucket.org/ckolivas/ckpool (issues), or email if issues are closed.
Attach: sv2-sharelog.patch (2800 bytes, applies clean to 3e9f00b).

---

Title: SV2-accepted shares bypass --log-shares sharelog writing

Hi Con — first, thanks for shipping SV2; we've had it running in production
against real hardware (via the SRI translator) within days of the code
landing, and the protocol side has been flawless: Noise handshake, channel
setup, jobs, and share acceptance all solid.

One gap found while validating against tooling that consumes sharelogs:

**Behavior:** with --log-shares enabled, shares submitted over SV2 are
accounted correctly (user/worker stats files update — hashrates, bestshare,
lastshare) but no sharelog lines are ever written. Confirmed empirically:
30+ minutes of SV2-only mining produced zero sharelog file mtime updates
while the same stats files advanced continuously; switching the same miner
back to SV1 resumed sharelog writes immediately.

**Cause (from source at 3e9f00b):** the sharelog write (the
yyjson_mut_pack + fopen("ae") block) lives inside the V1 mining.submit
parse path in stratifier.c. The SV2 path routes through
stratifier_sv2_submit_share(), which performs best-diff tracking and
add_submit() accounting but returns without any sharelog write; sv2_strat.c
has no sharelog references.

**Impact:** anything downstream that consumes sharelogs (per-share
monitoring, share auditing, external stats pipelines) is blind to SV2
miners while their aggregate stats look healthy — a quiet divergence
that's easy to miss.

**Patch attached:** mirrors the V1 write inside
stratifier_sv2_submit_share() at the accept/dupe/low-diff exit, emitting
the same JSON fields (workinfoid, clientid, enonce1, nonce2, nonce, ntime,
diff, sdiff, hash, result, error, createdate/by/code, workername,
username, address, agent). Built with explicit yyjson_mut_obj_add_* calls
rather than a pack format string. Running in production; first lines
verified with createcode=stratifier_sv2_submit_share and sane sdiff/diff
values consumed cleanly by an existing sharelog parser.

Known limitation of the minimal patch (flagging honestly): the stale and
invalid-ntime early returns in the SV2 path still exit before the write,
so those rejects aren't logged — only accept / duplicate / low-diff are.
Happy to extend it, or defer to however you'd prefer to structure the
write (e.g. hoisting the V1 block into a shared helper both parsers call).

Thanks again — the unified serverurl[] design with per-entry SV2 flags
made downstream integration genuinely painless.
