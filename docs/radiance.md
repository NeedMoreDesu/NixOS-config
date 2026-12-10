# Radiance: Qwen4-35B-A3B on RDNA4

Radiance 2.8.0 serves the IQ4R-V4 container of Qwen4-35B-A3B (MoE, 256 experts,
MTP drafter, 19 GiB PLE n-gram table) on the RX 9070 XT. The engine is built by
[`pkgs/radiance.nix`](../pkgs/radiance.nix); the model is fetched by
[`scripts/fetch-qwen4.sh`](../scripts/fetch-qwen4.sh). The service is a plain
user unit, **not autostarted**: `ai on qwen4`, `ai off`.

The default shape is **2 sequences of 64k**, not 1 of 128k. That is a measured
decision, not a default inherited from the model card; see
[Why 2 x 64k](#why-2-x-64k).

## Model and service

| | |
| --- | --- |
| Container | `davetha/Qwen4-35B-A3B-Radiance-IQ4R-V4` rev `f661a88`, 42,733,756,416 B (39.8 GiB) |
| SHA-256 | `3e76979973a51a92bbe39a61369cee6d894073d73636d90eeea693e4591f70f5` |
| Local path | `~/models/qwen4-35b-a3b/qwen4-35b-a3b-iq4r-v4.rad` |
| Unit | `radiance-qwen4` (home-manager user service, no `[Install]`) |
| Port | 8092 (`127.0.0.1`) |
| Model id | `qwen4-35b-a3b-iq4r` |
| Config | written to the Nix store by [`home/radiance.nix`](../home/radiance.nix) |

```sh
fetch-qwen4           # pinned rev + sha256; refuses to start with < 45 GiB free
ai on qwen4           # or: ai on radiance
curl -s localhost:8092/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"model":"qwen4-35b-a3b-iq4r","messages":[{"role":"user","content":"hi"}],"max_tokens":64}'
ai off
```

Thinking follows the container's chat template (on by default). The benchmark
below sent `chat_template_kwargs: {enable_thinking: false}` because it wanted
summaries, not reasoning traces; the service does not force it.

## Why 2 x 64k

Measured 2026-12-09 on this host, Radiance 2.8.0, ROCm 7.2.4, `tp: 1`, with the
eight Oliver Twist ch01–ch08 jobs (same prompts, `temp: 0`, `max_tokens: 800`,
thinking off). Arm A is `max-num-seqs: 1` / 128k; arm B is `max-num-seqs: 2` /
64k. Both keep the same 131,072 retained tokens and the same VRAM budget
(`gpu-memory-mib: 10752`). One warmup batch per arm was discarded; the numbers
are medians of batches 1–3.

| | arm A (1 x 128k) | arm B (2 x 64k) |
| --- | --- | --- |
| Wall time, 8 jobs | 35.2 s | 27.8 s (**1.27x faster**) |
| Generated tokens | 4,438–4,490 | 4,666–4,922 (nondeterminism; ~7 % more) |
| Aggregate | 126 tok/s | 172 tok/s |
| Per-stream decode | 146.8 tok/s | 114.2 tok/s (**0.78x**) |
| Expert hit rate | 0.847 | 0.863 |
| PCIe+SSD bytes per generated token | 95.1 MB | 71.9 MB (**-24 %**) |
| Control TTFT | 127,108 tokens, 132.5 s | 63,554 tokens, 62.6 s |

The plan's rule was: adopt 2 x 64k only if wall time improves by ≥ 1.25x,
per-stream decode stays ≥ 0.60x arm A's, and expert traffic per generated token
does not worsen by > 5 %. All three hold. The 128k control also exceeds the
plan's 120 s boundary, so **128k is archival-only** (document work); 64k is the
interactive default.

The output-length difference (arm B emitted ~7 % more tokens for the same
prompts) is Radiance's own nondeterminism across placements, not a workload
change: the jobs are the same prompts and sampler. Wall time is the economic
metric; the aggregate figure still favours B after the difference.

The corpus is Gutenberg #730 converted to markdown; its token counts are
ch01 1,522 · ch02 5,593 · ch03 4,496 · ch04 3,815 · ch05 5,909 · ch06 2,531 ·
ch07 3,427 · ch08 4,484 (31,777 total, so the jobs are shorter than the plan's
8–12k estimate but identical in both arms). `/stats` showed `running` peak 2
during arm B (`waiting` peak 1 while the second prompt prefilled), so the pair
really decoded concurrently rather than being queued.

The raw driver, configs, logs, `/stats` and `/metrics` scrapes and the TSVs
are under `~/.local/share/radiance-bench/` when the benchmark is run:

```sh
radiance-bench corpus          # Gutenberg #730 -> ch01..ch08
radiance-bench configs check   # a.yaml/b.yaml; only max-num-seqs/max-model-len differ
radiance-bench start a         # foreground variant: serve a
radiance-bench tokens smoke a
radiance-bench bench a 3       # warmup + 3 measured batches
radiance-bench control a       # cold 128k TTFT
radiance-bench stop a
# same for b, then:
radiance-bench summary         # medians + the decision rule
```

### Deviations from the plan's control table

Everything below was forced by 2.8.0 or measured, and is identical in both arms:

- `state-cache-dtype: f32`, not f16: `qwen4exp_fp8` declares its recurrent
  state at f32 only. The cost is ~246 MiB/seq, so arm B's slab is ~0.24 GiB
  smaller than arm A's (inside the plan's 0.25 GiB bound).
- `vision-tower-placement` is omitted: the build is text-only
  (`RAD_WITH_FFMPEG=OFF`), so there is no encoder tower to place.
- `weights-disk-tier: true`: the planned VRAM + host budgets hold only
  ~12.99 GiB of the 16.25 GiB of routed experts (2.51 GiB VRAM slab + 10.48 GiB
  pinned). 3.98–4.18 GiB park on the SSD tier and stream from the container,
  in both arms.
- `chat_template_kwargs: {enable_thinking: false}` (benchmark only).
- Optional arm C (4 x 32k) was not run.

## Budgets and placement

The service uses the arm B config. The engine's own startup ledger is the
source of truth; this is its shape on this host:

| Item | Value | Why |
| --- | --- | --- |
| `gpu-memory-mib` | 10752 | Explicit, not `gpu-headroom-mib`: the ledger cannot see Plasma's ~3.1 GiB. |
| `host-pool-mib` | 10752 | Pinned expert pool plus the 970 MiB token embedding are read over PCIe. |
| `weights-disk-tier` | true | Covers the experts the two pools do not hold (~4 GiB). |
| `ngram-placement` | disk | 19.07 GiB PLE table stays in the container mapping; RAM is the binding constraint. |
| `kv-cache-dtype` | i4r | Trained 4-bit KV on the 10 QSA layers; i8 at this context would need ~2x the VRAM. |
| `state-cache-dtype` | f32 | f16 is refused by the qwen4exp plugin. |
| `checkpoint-slots` / `checkpoint-interval` | 24 / 2048 | Hybrid recurrent snapshots; keep small to avoid KFD queue stalls. |
| `num-speculative-tokens` / `draft-window` | 2 / adaptive | The container ships an MTP drafter; 2 was fastest on the R9700. |
| `max-num-batched-tokens` | 4096 | Prefill chunk; the activation arena is ~1.35 GiB at this size. |

`ttm.pages_limit` is 3,997,239 pages = **15.25 GiB** here, and it is the real
limit on pinned memory (the amdgpu formula would allow more). The pinned host
pool (10.5 GiB), the embedding (0.97 GiB) and checkpoint snapshots must fit
under it. Do not raise `host-pool-mib` to cover the SSD shortfall; the earlier
startup attempt failed with "out of memory" doing exactly that.

### 128k, archival only

A one-sequence 128k config still works (it was the benchmark's arm A). Keep it
for document work, not as the interactive default: a cold 127k prompt took
132.5 s to its first token on this card. It also cannot use the same budgets
without `weights-disk-tier`.

## Building the engine

`pkgs/radiance.nix` builds the upstream commit `ac71a05` (2.8.0) against
nixpkgs' ROCm 7.2.4, HIP kernels for `gfx1201` only:

- Host C++ uses the stdenv gcc. ROCm clang 22's `mm_malloc.h` declares
  `posix_memalign` without `noexcept` and glibc 2.44 declares it with, so
  `<immintrin.h>` C++ TUs cannot use that clang as the host compiler.
- HIP uses ROCm clang with `--rocm-path` (without it the driver does not add
  clang's `cuda_wrappers` and its own CUDA-compat headers fail on `::max`) and
  `--no-offload-compress`. ROCm 7.2 compresses fat binaries by default; the
  engine extracts code objects itself and refuses a compressed bundle. The
  tree asks for no compression only in `rad_hipify`, which does not cover the
  core HIP TUs in the executable.
- `format` hardening is disabled: gcc 16 with `-Werror=format-security` rejects
  a few `rad_decl_kv_group(name)` calls in arch plugins unrelated to Qwen4.
- Build jobs are capped at 8: each device TU takes 2–3 GB and the host has
  30 GiB.

```sh
nix build --impure --expr \
  'let f = builtins.getFlake "/home/mika/nixos_config";
       pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
   in pkgs.callPackage ./pkgs/radiance.nix { }'
```

`nyx` builds it through `home/radiance.nix`. It is not in `systemPackages`.

## Gotchas

- The card also drives the display (~3.1 GiB held). `radiance` sees 15.92 GiB,
  and its ledger charges only what it allocates.
- The PLE table is read from the NVMe container mapping. Do not run a build or
  `nixos-rebuild` alongside a benchmark; it is part of the timing.
- KFD queue eviction with big pinned pools or `checkpoint-slots` shows up as
  tens of seconds of decode stall. Restart the unit instead of tuning blind.
- `memlock` is unlimited through `user@.service` (`hosts/nixos/default.nix`),
  which the pinned pools need.
- A failed start writes the whole resolved ledger into the unit log
  (`journalctl --user -u radiance-qwen4`), including the exact reason.
