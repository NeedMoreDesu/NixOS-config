# Qwen4-35B-A3B on Radiance: is 2-sequence batching worth it on a 16 GB card?

Status: **not implemented** (2026-12-09). Transient work state: when the numbers
land, the durable behavior goes into `docs/radiance.md` and this file is
deleted. Do not treat it as documentation.

## Question

One 128k sequence or two 64k sequences **at the same VRAM budget** — which
serves interactive use better on this host? Concretely: does radiance's
continuous batching buy enough aggregate throughput to pay for the per-stream
latency it costs, when the expert slab is only ~6 GiB and ~60 % of the experts
have to be read over PCIe?

This has to be measured, not argued: the batched arm amortizes both the weight
reads and the expert streaming over the batch, and nobody has published a
1×128k vs 2×64k comparison at fixed VRAM for this model.

## What is already known (evidence, all measured elsewhere)

Hardware here: RX 9070 XT 16 GB `gfx1201` (also drives the displays), Ryzen 7
9800X3D, **30 GiB RAM, no swap**, GPU on PCIe **4.0 x16 (32 GT/s)**, 453 GiB
free on `nvme0n1`.

From the Radiance docs (`codeberg.org/StillDeadcode/radiance`,
`docs/QWEN4-35B.md`, `docs/GUIDE.md`, `docs/KV-STREAMING.md`) and the two
r/LocalLLaMA threads (u/s-i-e-v-e's 2.6.0 run on the same card; the NVFP4-KV
thread):

| Quantity | Value | Source |
| --- | --- | --- |
| Container (IQ4R-V4 + df2 drafter) | 39.27 GiB | QWEN4-35B.md |
| PLE n-gram table (part of the container) | 19.07 GiB | QWEN4-35B.md |
| Routed experts (incl. MTP) | 16.25 GiB | QWEN4-35B.md |
| Static weights per rank / prefill staging | 3.27 / 0.66 GiB | OP's ledger |
| KV, i4r, 10 QSA layers | 5,461 B/token (5.33 KiB) | OP's ledger |
| GDN state (fixed per sequence) | ~123 MiB/seq | OP's ledger |
| State checkpoint slot, f32 / bf16 | ~62 / ~31 MiB | GUIDE.md §Tuning |
| Desktop VRAM already in use | ~3 GiB | `rocm-smi`/`mem_info_vram_total` |

Consequences, already decided and not under test:

- `gpu-memory-mib: 10752` — an explicit budget, **not** `gpu-headroom-mib`.
  Radiance's ledger cannot see Plasma's ~3 GiB, so headroom would silently
  overcommit the card.
- `ngram-placement: disk` — the 19 GiB PLE table must not be resident; it is
  19 of the 39 GiB and RAM is the binding constraint, not VRAM.
- `kv-cache-dtype: i4r` — the model is trained for 4-bit KV on its 10 QSA
  layers; i8 at 8×131k would need 13 GiB.
- `ttm.pages_limit` is **3,997,239 pages = 15.25 GiB** here (observed). Pinned
  host pool counts against it; ~10.6 GiB of pinned experts fits, more does not.

## The apples-to-apples control

Both arms must be identical except for the sequence shape:

| Key | Both arms |
| --- | --- |
| `gpu-memory-mib` | `10752` |
| `host-pool-mib` | `10752` |
| `placement` / `kv-cache-dtype` / `state-cache-dtype` | `expert_tiered` / `i4r` / `f16` |
| `ngram-placement` / `vision-tower-placement` | `disk` / `ram` |
| `max-num-batched-tokens` | `4096` |
| `prefix-cache-mib` / `checkpoint-slots` / `checkpoint-interval` | `2048` / `24` / `2048` |
| `num-speculative-tokens` / `draft-window` | `2` / `adaptive` |
| model file, sampler (`temp: 0`), `max_tokens: 800` | identical |

Retained tokens are equal in both arms (131,072), so KV-in-tokens is equal
(~0.70 GiB). The two arms differ by:

| | arm A | arm B |
| --- | --- | --- |
| `max-num-seqs` | 1 | 2 |
| `max-model-len` | 131072 | 65536 |
| GDN state | ~123 MiB | ~246 MiB |
| draft windows | ~3 MiB | ~6 MiB |

→ arm B's slab is ~130 MiB smaller, i.e. ~0.7 % of the 10,240 expert units.
Do not "correct" it; **record it** in the ledger column and keep the difference
under 0.25 GiB. Checkpointing and prefix reuse are *not* under test and are held
constant (24 slots serve neither arm's full context — deliberately).

## Workload

Eight fixed chapter files from Gutenberg (Oliver Twist ch01–ch08, converted to
markdown, ~8–12k tokens each, stored once under `~/.local/share/radiance-bench/
corpus/`), one request each: *"3–6 paragraph summary, markdown, no preamble"*,
`max_tokens: 800`.

- Arm A: 8 requests **sequentially** (`max-in-flight: 1`).
- Arm B: 8 requests **2 in flight** (`max-in-flight: 2`), same order, pairs
  dispatched together.
- Economic metric is **wall time to finish the same 8 jobs**; aggregate tok/s
  follows from it. Per-request tok/s and TTFT are reported alongside.
- Plus one control request per arm: a single 128k-token prompt, TTFT only (this
  is what arm A's context length is actually for).

Repetitions: 3 batches per arm, discard the first (heat engine learning +
PAGE CACHE warming of the PLE table). Restart the server between arms (fresh
ledger, heat engine reset) and record the startup ledger line verbatim.

## Metrics (per run, from the client and from the server)

Client: wall time, per-request TTFT, prompt tok/s, decode tok/s per stream,
aggregate tok/s, tokens generated (must match across arms — a slow arm that
emits fewer tokens is a bug, not a result).

Server (`/metrics` + the JSON stats OP tabulated): expert hit rate,
promotions/demotions, `Host to device` / `Device to host` bytes, streamed
expert bytes, KV carved/used, running/waiting/preempted peaks.

## Decision rule (write it down before looking at the numbers)

Adopt `max-num-seqs: 2 / max-model-len: 65536` **only if all three hold**:

1. aggregate wall time for the same 8 jobs is ≥ 1.25× faster;
2. per-stream decode is ≥ 0.60× arm A's (interactive latency stays usable);
3. expert hit rate and host↔device bytes per generated token are not worse by
   more than 5 %.

Otherwise keep 1 × 128k and record that batching does not pay on this card.
If arm A's cold 128k TTFT exceeds 120 s, treat 128k as archival-only (keep it
for document work, set 64k as the interactive default).

Optional arm C (only if B passes): 4 × 32k — same retained tokens, 4× state
(~0.49 GiB), shows whether the curve keeps rising or plateaus.

## Prerequisites / blockers

1. **No docker or podman on this host** (checked: absent, and the repo has no
   `virtualisation.docker`). Build radiance from source as a Nix package,
   mirroring `pkgs/llama-cpp-unsloth-src.nix` (CMake + HIP targeted at
   `gfx1201`). Fallback if the build fights back: temporarily enable
   `virtualisation.docker` and run `stilldeadcode/radiance:2.8.0` (current
   `latest` as of 2026-12-09); that is a one-rebuild detour, not the design.
2. Container: `davetha/Qwen4-35B-A3B-Radiance-IQ4R-V4` (39.27 GiB) into
   `~/models/qwen4-35b-a3b/`, pinned revision + sha256, via
   `scripts/fetch-qwen4.sh` following `scripts/fetch-inkling.sh`.
3. The engine has no nixpkgs package (`nixpkgs#radiance` is an unrelated,
   removed attribute). Note that `nixpkgs.config.rocmSupport = true` must stay
   off globally (see `docs/embeddings.md`).
4. Validate before benchmarking: `radiance --config a.yaml --check` (prints
   resolved plugin options and values' provenance), `rad-info --plugins` to
   confirm the accepted values of `ngram-placement` (`ram`, `disk`, …) and
   `kv-cache-dtype` for `qwen4exp`, and one short completion to prove i4r KV
   actually loads on gfx1201.

## Files

- `pkgs/radiance.nix` — source build (new).
- `scripts/fetch-qwen4.sh` — pinned container fetch with sha256 (new).
- `scripts/radiance-bench.sh` — corpus setup, sequential/parallel driver,
  metrics scrape, results TSV (new; bash + curl + jq, like the rest of
  `scripts/`).
- Runtime state, not committed: `~/.local/share/radiance-bench/{corpus,a.log,
  b.log,batch-*.tsv}`, configs `a.yaml`/`b.yaml` in the same dir.
- Only after the decision: `home/radiance.nix` (user service, **no autostart**,
  port **8092**), a registry line in `scripts/ai.sh`, `docs/radiance.md`, and
  the `short_summary.md` ground-rules list.

## Checklist

- [ ] `pkgs/radiance.nix`: CMake, HIP `gfx1201`, plugins (libr4d, libquant,
      libavx), `RADIANCE_HOME` set; `cmake --build --target radiance
      rad-convert` then `ninja -k 0` (upstream's own order).
- [ ] `scripts/fetch-qwen4.sh`; verify size/sha256; free space ≥ 45 GiB.
- [ ] Corpus: Oliver Twist ch01–ch08 as markdown; record token counts.
- [ ] Write `a.yaml` / `b.yaml` exactly per the control table; run `--check` on
      both and diff the resolved output — only the two intended keys may differ.
- [ ] Smoke: one 2k-token completion per arm; confirm i4r KV, PLE on disk,
      ledger slab ≥ 5.4 GiB (A) / ≥ 5.3 GiB (B), expert hit rate non-zero.
- [ ] Arm A: 1 warmup batch + 3 measured; save logs, ledger, metrics.
- [ ] Arm B: same, after a server restart.
- [ ] 128k single-prompt TTFT for arm A (and B at 64k) as the control row.
- [ ] Fill the result table; apply the decision rule.
- [ ] Adopt or reject. If adopted: `home/radiance.nix` + `ai` registry entry +
      `docs/radiance.md` with config, budgets, and the measured numbers.
      If rejected: one paragraph in `docs/radiance.md` (or `docs/history/`)
      saying why, plus the ledger, so the question is not re-litigated.
- [ ] Update `docs/layout.md` + `short_summary.md`; delete this plan; commit.

## Risks / gotchas

- **KFD queue eviction** on a display card: oversized pinned pools or big
  `checkpoint-slots` stall decode for tens of seconds (GUIDE.md §Long Context).
  Keep `checkpoint-slots: 24`, restart after a stall instead of tuning blind.
- **Host-pin failure** → `ttm.pages_limit` (15.25 GiB now) is the limit, not the
  amdgpu formula (~28 GiB). Only if the ledger refuses: add the kernel param,
  do not pre-emptively raise it.
- **Heat engine learning** makes the first batch of any arm unrepresentative
  and makes bit-identical output impossible (`Deterministic: False`). Compare
  medians of runs 2–3, never run 1.
- **PLE from NVMe** means arm timings include disk reads: ensure the NVMe is
  not also holding a concurrent build or `nixos-rebuild`.
- Output length is the silent confounder — assert equal generated-token counts
  before comparing any speed number.
- Arm B amortizes expert streaming only if the two requests really are
  concurrent; verify `avg decode streams ≈ 2` in the stats, not just the
  dispatch pattern.

## Out of scope

- No 512k hero runs, no `kv-resident` streaming (a separate experiment: 0.77 GiB
  host mirror per 128k conversation, prefill +3–5 %).
- No CPU tail (`RADIANCE_CPU_TAIL` requires int8-rotated experts; IQ4R is
  trellis), no vision/PDF path, no multi-model fleet.
- No autostart, no Alpha-quality docs page before the numbers exist.

## Rollback

Remove `pkgs/radiance.nix`, `scripts/fetch-qwen4.sh`,
`scripts/radiance-bench.sh`, `~/models/qwen4-35b-a3b` (39 GiB) and
`~/.local/share/radiance-bench`. No system state is touched until
`home/radiance.nix` lands, and that service is a plain user unit with no
enablement.
