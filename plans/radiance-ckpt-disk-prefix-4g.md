# Radiance: checkpoints to SSD, prefix cache to 4 GiB

Status: **implemented, awaiting `nyx` + verification** (2026-12-12). Three knobs in
`home/radiance.nix`: `checkpoint-dir` (linear-state snapshots off pinned RAM,
onto a sparse file), `checkpoint-slots` 24 -> 72 (same change, bigger pool —
now RAM-free), and `prefix-cache-mib` 2048 -> 4096 (the host tier that parks
finished conversations). Goal: fewer full re-prefills in pi sessions.
This file is transient work state: when it lands, move the durable behavior
into `docs/radiance.md` and delete this file.

## Problem

Agent sessions on qwen4 pay full-context re-prefills (~60 s mean, 192 s worst)
when the prefix cache loses a conversation's deep snapshot. Qwen4 is a hybrid
model: a resume needs a *linear-state checkpoint* at the divergence point
(`core/sched/scheduler.cpp`: "A hit on a hybrid model needs a checkpoint;
nothing covers a recurrent group"), so losing that one snapshot drops the
resume to the shared-head snapshot at 2048 tokens and re-prefills everything
after it. The checkpoint store and the KV blocks it indexes are exactly what
memory pressure evicts.

## Evidence (2026-12-12, all measured, nothing speculative)

- Journal, Dec 10-12 (`journalctl -t radiance`, INFO level, parsed by
  `~/temp/rd-log-grab.sh requests`): **157 of 1276 requests (12.3%) were full
  re-prefills**; miss TTFT mean **60.1 s**, max **192.5 s**; hit TTFT mean
  4.8 s; mean miss prompt 66,697 tok. CSV: `~/temp/radiance-requests-*.csv`.
  The 2048-token `cache` hits are the shared-head snapshot only
  (`kSharedHeadMin`, `core/sched/scheduler.h:639`).
- Live `/stats` (server since Dec 12 11:12, mid-session):
  `hit_cuts.no_snapshot` 9 and climbing; `ckpt_evictions`
  `{retention: 1057, store_full: 29}`; `kv_dropped.host.dead` 132k -> 260k
  tokens; `vram_to_host.reserve` 4.3M -> 6.0M tokens. The tier is churning.
- Startup ledger: `checkpoint slots: 24 linear-state snapshot(s) of 62.53 MiB
  in pinned host memory (1.47 GiB), none of it on the card` — the whole store
  is locked RAM today. (62.53 MiB is the *snapshot* size; the 122.55 MiB
  "per-sequence state" in /diagnostics includes the window and drafter parts.)
- `core/mem/prefix.cpp`, store-full victim selection: "A tip gets no
  protection beyond its recency" — when the 24-slot store fills, an idle
  conversation's *tip* is a legitimate LRU victim, and a conversation is idle
  exactly during its 30-60 s decode and while the user thinks. The eviction
  log distinguishes `its tip` vs `below its tip`.
- Host RAM: 32 GB total, ~4.1 GB available at measurement time, no swap.
- Full write-up: `~/temp/pi-radiance-qwen4-reprefill-analysis.md`.

## Chosen design

1. **`checkpoint-dir: ~/.cache/radiance/ckpt`** — slots move to a sparse file
   (`radiance-ckpt-<pid>-<N>.bin`, one per live slot; stale pids swept at
   startup by `sweep_stale_ckpt_files`). RAM cost drops from 1.47 GiB pinned
   to the 2-slot staging ring (~0.12 GiB): **frees ~1.35 GiB of pinned RAM**.
   Disk: <= ~1.5 GiB physical (sparse; 24 x 62.53 MiB), against 396 GB free.
   I/O: a hit restore reads ~62.5 MiB O_DIRECT (~10-30 ms on this NVMe —
   noise against a 60 s miss); a *full* re-prefill writes ~50 x 62.5 MiB
   (~3 GiB, ~1 s) — that cost lands on the event this change is trying to
   make rare.
2. **`prefix-cache-mib: 2048 -> 4096`** — doubles the host tier that parks
   finished conversations, so a resume restores KV from host RAM instead of
   re-prefilling. Cost: up to **+2.0 GiB** of locked host RAM, but only when
   the tier fills — and it does fill (host.dead above).
3. **`checkpoint-slots: 24 -> 72`** (3x) — rides on the disk move at zero RAM
   cost: the pinned staging ring is fixed at 2 slots (`kDefaultStagingSlots`,
   `core/mem/ckpt_store.h:39`) regardless of pool size, and the engine accepts
   any positive total (`core/config.cpp:1069`: "A total, not per sequence";
   no cap tying it to `max-num-seqs`). Cost is disk only: logical file size
   72 x ~62.53 MiB ≈ **4.4 GiB sparse** (physical = pages actually written,
   bounded by distinct slots used; a day of one-agent-thread plus side
   sessions should land ~1-3 GiB), against 396 GB free. Why bother: retention
   `geometric-backoff` caps *useful depth per session* (~log2(ctx/2048)+2 ~
   8-16) no matter how big the pool, so the win is not deeper single-session
   resume — it is that the store never *fills*, so the LRU never gets to pick
   an idle conversation's tip (the mechanism above), plus headroom for several
   parked sessions at full depth (72 slots ~ 4-9 sessions x 8-16). Side effect
   on SSD wear: mildly *negative* — a store-full LRU eviction forces the next
   resume to re-prefill and rewrite checkpoints it already had.
4. **The RAM arithmetic, precisely** (the two host-RAM moves are *close* to
   neutral, not exactly): -1.35 GiB (slots -> staging ring) + 2.0 GiB (prefix
   cap) = **net ~+0.65 GiB** of host RAM, independent of the slot count. 
   Affordable at ~4.1 GB available. If a net win is wanted instead, use 
   `prefix-cache-mib: 3072` (+1.0 GiB, net -0.35 GiB freed). The prefix tier 
   is charged to lockable host memory (`pools_still`/`lockable_room`, 
   `core/engine_bringup.cpp:568,645`), same accounting as the slots.
5. **Directory creation**: `CheckpointStore::open_disk` does *not* create the
   directory (no mkdir in `core/mem/ckpt_store.cpp`), and `~/.cache/radiance`
   does not exist yet, so the unit gets an `ExecStartPre` mkdir. No wrapper
   script; `exec` semantics of the unit are untouched.

## Deliberately NOT in this change (separate decisions, measure first)

- `checkpoint-dtype: bf16` — would halve slots (~31 MiB) and I/O; costs one
  rounding of state on resume. Keeping f32 isolates the changes above.
- `checkpoint-io: buffered` — pages-cache the slots at the price of evicting
  prefix-cache pages; keep the default `direct` so the page cache never
  competes with the tier we just doubled.

## Exact files

`home/radiance.nix` only:

```nix
# 1. in the radianceConfig yaml (models.qwen4-35b-a3b-iq4r):
        prefix-cache-mib: 2048        ->  4096
        checkpoint-slots: 24          ->  72
        # add, next to checkpoint-slots:
        checkpoint-dir: ${config.home.homeDirectory}/.cache/radiance/ckpt

# 2. in systemd.user.services.radiance-qwen4.Service:
      ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p ${config.home.homeDirectory}/.cache/radiance/ckpt";

# 3. update the comment block that says "the prefix cache
#    (`prefix-cache-mib: 2048` of host RAM) parks finished conversations"
#    and add a line for the disk-store rationale (slot size, sweep, staging,
#    why 72).
```

No changes to `pkgs/radiance.nix`, scripts, or assets. Docs update happens
when the plan lands.

## Checklist

- [x] Edit `home/radiance.nix` (yaml keys + ExecStartPre + comments)
- [x] Commit (this plan + the config change; stage only these files)
- [ ] User runs `nyx`
- [ ] User restarts between sessions: `ai off qwen4 && ai on qwen4` (config is
      baked into ExecStart; restart drops the in-flight request and the RAM
      prefix cache)
- [ ] Verify the startup ledger:
      `journalctl --user -t radiance | grep -E "checkpoint|prefix cache"` —
      expect 72 slots reported as a disk store with a pinned staging ring,
      and the prefix cache at 4096
- [ ] After a session or two: `du -sh ~/.cache/radiance/ckpt` (physical use,
      expect ~1-3 GiB, sparse) and confirm stale per-pid files are gone after
      a restart (startup sweep)
- [ ] `~/temp/rd-cache-watch.sh start 5`, normal edit loop, `stop`:
      `hit_cuts.no_snapshot`, `ckpt_evictions.store_full`,
      `kv_dropped.host.dead` should stay flat across the session
- [ ] Optional confirmation of the LRU-tip mechanism: `rd-log-grab.sh
      debug-on`, edit loop, `dump`, grep the dump for
      `store full.*its tip` / `reuses nothing`, `debug-off`
- [ ] Compare miss rate before/after with `rd-log-grab.sh requests`
- [ ] When landed: move durable behavior to `docs/radiance.md`, delete this
      plan, and `git rm` it in the same commit

## Revert

`git revert` the config commit + `nyx` + restart. Or by hand: drop the
`checkpoint-dir` line, set `prefix-cache-mib: 2048` and `checkpoint-slots: 24`. The ckpt file is
removed by the next startup's sweep once its pid is gone.