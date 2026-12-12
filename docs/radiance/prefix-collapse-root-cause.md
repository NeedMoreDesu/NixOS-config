# Radiance prefix-cache collapse — root-cause analysis

**Date:** 2026-12-12
**Server:** `radiance-qwen4` user unit, pid 1530451, radiance 2.8.0, `127.0.0.1:8092`
**Model:** `qwen4-35b-a3b-iq4r` (35B MoE, hybrid linear+full attention, IQ4_R)
**Status:** RESOLVED 2026-12-12 — `host-pool-mib 10752 -> 12800`; see Resolution below. (Debug logging was on during diagnosis.)

---

## TL;DR

The full-context re-prefills are **not a prefix-cache problem**. The prefix cache is
healthy (debug emits zero cache verdicts; zero evictions; `moved.held_back = 0`).

They are an **expert-mover / VRAM-loan failure**: when a large prompt arrives, the
expert mover cannot move enough expert units back into the slab to reclaim the VRAM it
lent out (the KV-cache loan and the activation-arena loan), because those units
" gave their host copy away" and there is **no free host-pool slot** for them to move
to. The loan therefore freezes mid-reclaim, the deep prefix resume cannot get the VRAM
it needs, and the request collapses to the session-independent shared head
(`cache 4096`) and re-prefills the whole prompt. The re-prefill streams every expert
again, which keeps the mover saturated and the loan frozen — a self-sustaining cascade.

The trigger is **host-RAM pressure**: radiance pins **16.5 GiB** of a **30.5 GiB**
machine (`VmLck 17302464 kB`), leaving only **~4.2 GiB** available. The 10.5 GiB host
pool churns under that pressure, and units cannot find a stable slot when the loan has
to be reclaimed.

The collapse is **prompt-size dependent**: small prompts (post-compaction, ~29–35k)
do not saturate the mover and resume cleanly (`cache 28672, ttft 2.70s`), while large
prompts (70k–113k) collapse every time. That contrast is the confirmation.

---

## Resolution (2026-12-12, confirmed)

The binding constraint was the **host-pool size**, not raw RAM pressure. At
`host-pool-mib: 10752` the pool could not hold the active routed-expert working
set (16.65 GiB), so when a large prompt needed the VRAM loan reclaimed, the
expert units had nowhere to evacuate to — `starved_pool` ran to 43,995 and the
mover hit "no free slot to move to" and froze the loan mid-reclaim.

**Fix:** `host-pool-mib: 10752 -> 12800` (+2 GiB), funded by reverting
`prefix-cache-mib: 4096 -> 2048` (that 4 GiB tier had `prefix_evictions = 0`, so
the extra 2 GiB bought no reuse). Net pinned RAM is unchanged (~16.5 GiB VmLck);
the 2 GiB just moved from an unused cache tier into the starved pool.

**Result** (pid 1579920, restart 15:22, verified on a revived 95k->114k session):

| metric | before (10.5 GiB pool) | after (12.5 GiB pool) |
| --- | --- | --- |
| `experts/starved_pool` | 43,995 | **0** |
| `E mover` errors | every large turn | **0** |
| 100k+ turn TTFT | 50-56 s collapse (`cache 4096`) | **0.3-1.2 s resume** |
| decode | ~100-160 tok/s | **~150-204 tok/s** |
| cold prefill | ~3.3k tok/s | **~4.6k tok/s** |

The 95k->114k session resumed on eight consecutive turns (only the first was a
legitimate cold start — the old session's checkpoint had been swept at restart).
With the pool holding the working set, `starved_pool` is 0 and the mover has the
slots it needs to drain the loan, so heavy turns no longer collapse.

Committed as `abac63d` (config) + `5f7e97c` (docs). Trade accepted: MemAvailable
is back to ~3.9 GiB (the 2 GiB went to the pool, not back to apps).

---

## Symptom

Every large-prompt request in an active pi session collapses to the shared head and
re-prefills the full prompt, with a 30–52 s time-to-first-token:

```
13:41:38  prompt=70716   cache=4096  ttft=29.96s   + E mover (142 units, loan stops at 51972)
13:42:32  prompt=73483   cache=4096  ttft=30.73s   + E mover (143 units, loan stops at 49772)
13:43:26  prompt=77683   cache=4096  ttft=32.23s   + E mover (137 units, loan stops at 45860)
13:44:17  prompt=81454   cache=4096  ttft=34.09s   + E mover ( 83 units, loan stops at 42804)
13:45:16  prompt=85067   cache=4096  ttft=36.52s   + E mover (100 units, loan stops at 36692)
13:46:43  prompt=96497   cache=4096  ttft=41.77s
...
~13:5x    prompt=113011  cache=4096  ttft=51.85s   + E mover ( 33 units, loan stops at 12244)
```

The mover error lands on **the same second** as every collapsing request — 100 %
correlation, live and sustained. Neighbouring healthy requests in the same window
resume at 28k–92k with 2–5 s TTFT, so the server is not globally broken; it is the
large-prompt path that fails.

The contrast that pins the mechanism (same client, same minute):

```
fe458e08  prompt=113011  cache=4096   ttft=51.85s   <- collapses (mover error)
5fcf9f70  prompt= 29298  cache=2048   ttft=12.78s   <- post-compaction, cold (new history)
5c94d82a  prompt= 35213  cache=28672  ttft= 2.70s   <- resumes cleanly
```

Once pi compacted the session down to ~35k tokens, resumes worked again. The collapse
is a function of prompt size, not of session identity or cache state.

---

## Evidence

### 1. The prefix cache is healthy (decisive negative result)

With `RADIANCE_LOG=debug` on, the journal contains **zero** prefix-cache verdict lines
over many collapsing requests:

- no `reuses nothing` (a resume that found no usable snapshot)
- no `store full` / `evicted as the least recently used`
- no `no snapshot at` (a missing linear-state checkpoint)
- no retention releases

And the counters confirm it: `moved.held_back = 0`, `steps_held = 0`, retention
evictions = 0, store-full evictions = 0, KV churn = 0. The cache holds its snapshots;
nothing is being evicted or missed. The collapse therefore happens **downstream of the
cache** — the resume is abandoned for a reason other than "no cache".

### 2. The mover error is the only thing that correlates

```
E mover: %d unit(s) that gave their host copy away found no free slot to move to;
         the KV cache loan stops at %lld instead of %lld until they move
```

fires on every collapsing request and never on a healthy one. The "loan stops at X
instead of 0" tail shows tens of thousands of tokens of lent VRAM that the engine could
**not** take back.

### 3. Host RAM is the binding constraint

```
MemTotal      31977916 kB   (~30.5 GiB)
MemFree        4194628 kB   (~4.0 GiB)
MemAvailable   4434028 kB   (~4.2 GiB)
Swap                  0
radiance VmLck     16.5 GiB   (mlocked: host pool + prefix tier + ckpt staging + weights staging)
```

radiance locks 16.5 GiB of a 30.5 GiB machine. The engine's own startup warning already
flags the pressure:

```
W startup report: weights-from-disk: 1.92 GiB of weights a rank are read from the
  container on disk as they are needed. Fix: a larger --host-pool-mib (if RAM allows)
  or more VRAM for the weights
```

"if RAM allows" is doing a lot of work here — it does not.

### 4. The VRAM that has to be reclaimed

From the startup ledger and `/diagnostics`:

- **Activation arena:** 1.88 GiB, of which **1.69 GiB is lent to the expert slab** while
  steps are small ("lends 1.69 GiB while steps are at most 256 tokens, 1.44 GiB while
  steps are at most 1024 tokens").
- **KV cache:** 925.96 MiB, of which **up to 783.58 MiB is lent to the experts** while
  no request holds it.
- **Expert slab:** 4.01 GiB of VRAM (74 % of the elastic budget) — a large slab holding
  many expert units, all of which must move out when the loan is reclaimed.

A big prefill step ("taking the arena back from the expert slab for a %lld-token step")
requires those lent slots back. Reclaiming them requires the resident expert units to
move — and the units that "gave their host copy away" need a **free host-pool slot** to
move to. When the pool is full, they cannot move, the loan freezes, and the step (and
with it the deep resume) cannot run.

---

## Mechanism

1. **Idle / small-step phase.** The expert slab borrows VRAM it does not immediately
   need: up to 783 MiB of the KV cache and 1.69 GiB of the activation arena. Expert
   units live in the slab; their host copies sit in the 10.5 GiB host pool.

2. **A large prompt arrives (70k–113k tokens).** The prefill runs as 2048-token steps.
   Each step needs the activation arena back ("taking the arena back from the expert
   slab for a 2048-token step"), and the KV cache needs its lent slots back to hold the
   growing prompt's KV.

3. **The mover must relocate expert units to free those slots.** Units that previously
   "gave their host copy away" (their host-pool copy was freed under RAM pressure) must
   move back — but they need a **free host-pool slot** to move to.

4. **The host pool is full.** Under 16.5 GiB of pinned RAM on a 30.5 GiB machine, the
   pool churns; there is no free slot. The mover gives up:
   `N unit(s) ... found no free slot to move to; the KV cache loan stops at X instead of 0`.

5. **The loan freezes.** Tens of thousands of tokens of lent VRAM cannot be reclaimed.
   The deep prefix resume — which needs the arena / KV slots to recompute the tail from
   the linear-state checkpoint — cannot run.

6. **Collapse to the shared head.** The engine falls back to the session-independent
   shared head (`cache 4096`, the system prompt + common prefix that every session
   shares) and cold-prefills the rest of the prompt in 2048-token chunks. That re-prefill
   **streams every routed expert again**, which is exactly what keeps the host pool
   churned and the mover saturated.

7. **Cascade.** The next request arrives, the mover is still saturated, the loan is
   still frozen, and it collapses too. The loop sustains itself for as long as the
   prompts stay large.

### Why small prompts escape it

A ~35k-token prompt streams far fewer expert units per step, so the mover can keep up:
it reclaims the loan between steps, the resume runs, and the request answers from cache
(`cache 28672, ttft 2.70s`). The failure is a **threshold on prompt size / expert-stream
volume**, not a binary server state. Compaction (which pi does automatically when the
session grows) temporarily shrinks the prompt below the threshold, which is why the
post-compaction requests resumed cleanly.

---

## Root cause

**Host-RAM over-commitment starving the expert mover's slot table.** radiance pins
16.5 GiB (host pool 10.5 GiB + prefix tier 4 GiB + checkpoint staging + weights
staging) on a 30.5 GiB machine with no swap and only ~4.2 GiB available. The expert slab
borrows a large slice of VRAM (4.01 GiB slab; 1.69 GiB arena loan + 783 MiB KV loan);
reclaiming that loan on a large prefill requires moving many expert units through a host
pool that is full and churning. The mover fails, the loan freezes, and the prefix resume
is abandoned in favour of a full re-prefill that re-saturates the mover.

This is the **pre-existing** engine behaviour documented in `docs/radiance.md` as the
2026-12-11 expert-mover gotcha (same signature, 6 occurrences then, fatal then, now
degrading to prefix collapse instead of a hard stop). It was already present before the
disk-store change (73 mover errors since 00:00 on the old pid; 68 of 78 large-prompt
collapses correlated with a mover error).

---

## What the disk-store / prefix-cache plan did and did not fix

The plan (`plans/radiance-ckpt-disk-prefix-4g.md`) targeted the **eviction-driven**
re-prefill path, and it fixed that:

- retention evictions: **1057 → 0**
- store-full evictions: **29 → 0**
- KV churn (`kv_dropped.host`): **dead → 0**
- checkpoints now persist across restarts in `~/.cache/radiance/ckpt` (72 slots, O_DIRECT)

But the collapses the user is seeing are **mover-driven**, a separate mechanism the plan
did not address. Hence "it didn't improve a thing" from the user's perspective: the
re-prefills continue, just for a different reason.

One caveat: moving the prefix tier from 2 GiB to 4 GiB added **2 GiB of pinned host
RAM** (net ~+0.65 GiB after the checkpoint slots went to disk). On a machine that is
already RAM-bound, that increase in pinned RAM **may have worsened** the host-pool
pressure that triggers the mover failure. It did not cause the mechanism (which predates
the change), but it did not help, and it likely tightened the binding constraint.

---

## Mitigations (in rough order of leverage)

1. **Reduce pinned host RAM.** The binding constraint is host RAM, not VRAM or cache.
   Candidates, largest first:
   - `prefix-cache-mib`: 4096 → 2048 (give back the 2 GiB added by the plan; the cache
     was healthy at 2 GiB and the extra 2 GiB is pure RAM pressure here).
   - `host-pool-mib`: this is the pool the mover needs free slots in. Counter-intuitively
     it may need to go **down** if RAM is the constraint (a smaller pool churns less and
     may give the mover more stable slots), or **up** only if RAM can be found. Test both
     directions; the engine's own advice ("larger --host-pool-mib if RAM allows") assumes
     RAM allows, which it does not.
   - `gpu-headroom-mib` (3072): raising it shrinks the elastic/VRAM budget, which can
     shrink the expert slab and thus the loan that must be reclaimed. Trade-off: less
     expert capacity on the card.

2. **Keep prompts below the mover-saturation threshold.** Compaction already helps
   (post-compaction resumes worked). Capping reasoning bursts / serialising heavy turns
   so the mover can drain its loan between requests would reduce collapses. This is a
   client-side (pi) lever, not a server lever.

3. **Upstream fix.** The mover/loan/prefix-resume interaction is an engine limitation:
   a frozen loan should not silently degrade the resume to the shared head without
   surfacing a distinct diagnostic, and the "no free slot" condition should be reported
   with the pool occupancy that caused it. Worth an upstream report (the mechanism
   strings are enumerated below).

4. **More physical RAM / swap.** The machine has no swap and 4.2 GiB available. Any
   additional host RAM directly relieves the binding constraint.

---

## Engine mechanism strings (radiance 2.8.0) that pin this down

```
mover: %d unit(s) that gave their host copy away found no free slot to move to;
      the %s loan stops at %lld instead of %lld until they move
rank %d: taking the arena back from the expert slab for a %lld-token step: %s
kv loan: the cache refused a loan of %lld tokens it said it could spare; lending stops
activation arena: %s of %s (the fixed region is %s); the rest is lent to the expert
      slab while the steps are that small
kv tiers: %lld entries (%lld tokens of context) got no host copy: the host tier
      (--prefix-cache-mib ...) is full ... Counted in /sessions moved.held_back
```

The last is the discriminator that was **ruled out**: `moved.held_back = 0` and
`steps_held = 0`, so the host *prefix* tier is not full — the failure is in the expert
mover's slot table, not the prefix cache.

---

## Open questions (would need engine source to close)

- Exact slot accounting: is "no free slot" the host-pool slot table, the slab slot
  table, or both? The error says "move to", implying a destination slot in the host pool.
- Why the cold re-prefill proceeds (in 2048-token chunks) while the deep resume does not
  — presumably the resume needs a larger contiguous reclaim than any single chunk.
- Whether `kSharedHeadMin` (`core/sched/scheduler.h:639`) is the 2048-token floor seen
  in `cache 2048` hits, and why some collapses land on 2048 and others on 4096.

These do not change the diagnosis or the mitigations; they would only sharpen the
upstream report.

---

## Reproduction / verification commands

```bash
# debug is on via a drop-in; confirm:
tr '\0' '\n' < /proc/$(systemctl --user show -p MainPID --value radiance-qwen4)/environ | grep RADIANCE_LOG

# live collapse + mover correlation:
journalctl --user -t radiance -f -o cat | grep -E 'req chatcmpl.*done|E mover'

# prefix-cache health (should be empty during a collapse):
journalctl --user -t radiance -o cat | grep -E 'reuses nothing|store full|released by retention|no snapshot at'

# host-RAM pressure:
grep -E 'MemTotal|MemAvailable' /proc/meminfo
grep VmLck /proc/$(systemctl --user show -p MainPID --value radiance-qwen4)/status
```