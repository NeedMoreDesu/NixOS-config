# Muse-Glimmer-1.5-30B (uncensored, IQ3_S_RCO) — local llama.cpp sidecar

Status: planned 2026-12-23; wired up, **text-only**. Host-side steps (nyx,
fetch, `ai on`) are for the user — the agent box cannot write `~/models`
(read-only bind) and cannot stop `radiance-qwen4` without killing the session
it is serving. **Vision (mmproj) deferred 2026-12-23:** the mmproj declares
projector type `muse-glimmer-1.5`, which needs llama.cpp >= `b4db4ebf88`
(2026-12-18); no release carries it yet (latest 1.2.0, 2026-12-16), so loading
it crashes the server. Re-enable once nixpkgs ships a new-enough llama.cpp.

## Problem / why

Try `AtomicChat/Muse-Glimmer-1.5-30B-Uncensored-GGUF` on this box, specifically
`Muse-Glimmer-1.5-30B-Uncensored-RCO-10650M-IQ3_S_RCO.gguf` (10.65 GB), at
**128k context**, as an `ai`-managed sidecar alongside `radiance-qwen4`.

What it is: the GGUF edition of `meta-models/Muse-Glimmer-1.5-30B` with a
rank-1 refusal-direction edit (strength 1.1, baked into 105 tensors — the repo
ships a separate LoRA that must **not** be applied on top). The model is
multimodal, but **vision is deferred** (see evidence item 7): its mmproj needs
a newer llama.cpp than any release ships. The chat template is
reasoning-only: `reasoning_effort` selects
the token cap (low=8, medium=32, high=256, xhigh=512 default; no "off" mode).

Tradeoff accepted up front: the model is **dense** 30B, so decode is roughly
4–5× slower than Qwen4-35B-A3B (MoE, ~3B active, ~196 tok/s via Radiance).
Expect **~35–50 tok/s** decode and ~1–2k tok/s prefill on this card. It is a
specialized sidecar (uncensored / reasoning-effort control), not a replacement;
`ai on -l` must still pick qwen4 (rank ordering enforces this).

## Evidence (verified 2026-12-23)

1. **Repo metadata** (rev `e7a89419e5ef0e888720dd2eca9c7e76fdbfb9a2`):
   `general.architecture = muse-glimmer`, `general.size_label = 28B`,
   context_length 1048576, sampling metadata temp 1.0 / top-p 0.95 / top-k 64.
   Target file SHA256 `4f6695bf45e374ca2115ba8c8c2989314474f6d72f16bd2af273a53f2ddf69f8`
   (from the repo's SHA256SUMS, same rev).
2. **GGUF header parse** of the target file: 52 blocks, embedding 6656,
   ffn 19968, 32 q heads / **2 kv heads**, head_dim 128, sliding_window 2048,
   vocab 202048, 731 tensors.
3. **Quant layout** (`measurements/*-10650M.types.json` in the standard repo):
   RCO/GSQ are quantization-*time* techniques; the file stores ordinary mixed
   types — IQ2_XXS ×65, IQ2_XS ×34, IQ2_S ×40, IQ3_XXS ×46, IQ3_S ×102,
   IQ4_XS ×76, Q5_K ×43, Q2_K ×2, Q4_K ×10. No custom runtime types.
4. **Runtime support — already present, no llama.cpp update needed.** The
   active `llama-server` (nixpkgs llama.cpp 1.1.1, build 12977, commit
   `1579b02`, ROCm/gfx1201 build — same override as llama-vl/llama-embed):
   - `libllama.so` contains `src/models/muse-glimmer.cpp`,
     `llama_model_muse_glimmer` graph, plus `dflash2`/`muse-spark` sources.
   - `libggml-hip.so` has dequantize/mul-mat kernels for every type in the
     file: iq2_s/iq2_xs/iq2_xxs, iq3_s/iq3_xxs, iq4_xs, q2_k/q3_k/q4_k/q5_k/
     q6_k/q8_0 (`mul_mat_q` family). Earlier "rco"/"gsq" string hits were
     false positives (starcoder symbols, unrelated byte sequences).
   - Upstream was tested against commit `af0cdb0a1e50`; this build contains
     all the model sources, so it is at/after support introduction. Only bump
     nixpkgs if the runtime hits a gap.
5. **Hardware budget.** RX 9070 XT (gfx1201): 17,095,983,104 B = 15.92 GiB
   VRAM, ~644 GB/s. Desktop/KDE holds ~3.1 GiB → **~12.8 GiB usable**.
   `radiance-qwen4` currently holds ~13.4 GiB VRAM + a 12.8 GiB pinned host
   pool → must be stopped first. RAM 30 GiB, disk ~400 GB free. `~/models` is
   a read-only bind in the agent box → the fetch runs on the host.
6. **VRAM math at 128k** (all layers on GPU, `-ngl 99`):
   - weights: 10.65 GB (decimal) = **9.92 GiB**
   - KV cache, f16: 13 full-attn layers × 131072 tok × 1 KiB/tok = 1.75 GiB,
     plus 39 sliding-window layers × 2048 × 1 KiB = 78 MiB → **~1.83 GiB**
   - compute buffers (FA, `-b 2048 -ub 512`): ~0.4–0.8 GiB
   - f16-KV total ≈ 12.2–12.6 GiB vs ~12.6–12.8 GiB usable (desktop hold
     fluctuates 3.14–3.33 GiB) → **no margin, OOM-prone**.
   - **q8_0 K+V KV** ≈ 0.91 GiB → total ≈ **11.4 GiB, ~1 GiB margin** →
     chosen default. Quality impact at q8_0 is negligible; this is the lever
     that makes 128k fit.
7. **Vision deferred — llama.cpp version gap (found 2026-12-23).** The mmproj
   declares `clip.vision.projector_type = muse-glimmer-1.5`; the installed
   mtmd (and every llama.cpp release to date) only knows `muse-glimmer`.
   Loading it fails with `unknown projector type: muse-glimmer-1.5` and kills
   the server (the main 30B weights load fine — the ~11.4 GiB VRAM spike is
   the weights, then the process exits). Glimmer **1.5** vision landed
   upstream 2026-12-18 (`b4db4ebf88` "support Glimmer 1.5 vision and video"),
   which is **after** the latest release v1.2.0 (2026-12-16) and after the
   installed 1.1.1 (2026-12-04); the model card was tested against master
   `af0cdb0a1e50` (2026-12-18). So a nixpkgs bump does **not** fix it — vision
   needs a master pin (>= `b4db4ebf88`) with ROCm, which would also change
   llama.cpp for qwen4/llama-vl/llama-embed. Deferred; revisit when nixpkgs
   ships a llama.cpp containing the fix. (The earlier claim that `libmtmd`
   "carries muse_glimmer vision support" was wrong: those symbols are the old
   `muse-glimmer` projector, not `muse-glimmer-1.5`.)
8. **Native 1M context is unreachable** on this card (KV alone would be ~13 GiB
   at f16). 128k is the target per request; 64k is a safe fallback.
9. **Precedent:** llama.cpp-on-ROCm-on-gfx1201 is proven here (llama-vl
   smoke-tested, llama-embed running).

## Chosen design

- **Service `llama-muse`**, `127.0.0.1:8093` (8091/8089 are retired Inkling
  ports per docs/history — deliberately not reused). No autostart, no
  `[Install]`; `ConditionPathExists` on the model file; `Restart=on-failure`;
  `TimeoutStopSec=5s` — same shape as llama-vl/llama-embed.
- **ExecStart flags:**
  `--model <gguf>
  --alias muse-glimmer-1.5-30b --jinja --n-gpu-layers 99
  --ctx-size 131072 --parallel 1 --flash-attn on --batch-size 2048
  --ubatch-size 512 --cache-type-k q8_0 --cache-type-v q8_0
  --temp 1.0 --top-p 0.95 --top-k 64 --host 127.0.0.1 --port 8093`
  - `--jinja` is required (template drives `reasoning_effort`; clients pass
    `chat_template_kwargs: {"reasoning_effort": "low|medium|high|xhigh"}`).
    No `--mmproj` (vision deferred, evidence item 7).
  - Sampler pinned to the card's own metadata values — same reasoning as
    radiance.nix pinning its sampler (a file revision cannot silently change
    it).
  - q8_0 KV is what makes 128k fit (evidence item 6).
- **Fetch:** `scripts/fetch-muse-glimmer.sh`, pinned rev + SHA256, default dir
  `~/models/muse-glimmer-1.5-30b/`, `.part` + sha-check pattern from
  fetch-lfm25vl.sh. Target file only (no mmproj — vision deferred; no dflash
  drafter).
- **ai.sh registry:** `llama-muse|llm|20|Muse-Glimmer-1.5-30B IQ3_S_RCO|muse
  glimmer|fetch-muse-glimmer|<model path>`. Rank 20 → `ai on -l` still picks
  qwen4 (rank 5); lfm stays rank 30.
- **BOX_DEFAULT_PORTS** += 8093 so `box` sessions can reach it.
- **Exclusivity:** cannot run concurrently with `radiance-qwen4` (VRAM).
  Sequence is `ai off qwen4` → `ai on muse`. Note: stopping qwen4 severs any
  pi/opencode session served by it, including the agent doing this setup.
- **Pi wiring:** `assets/pi/models.json` gains a `llama-muse` provider
  (8093/v1, openai-completions) with model `muse-glimmer-1.5-30b` (matches
  `--alias`), `input: [text]` (vision deferred), `reasoning: true`,
  `contextWindow: 131072`, `maxTokens: 16384`, and a `thinkingLevelMap`
  exposing exactly the template's four levels (low/medium/high/xhigh;
  off/minimal/max hidden — the template has no "off" mode). Verified
  2026-12-23: `supportsReasoningEffort: true` is safe because
  llama-server 1.1.1 parses top-level `reasoning_effort` and validates it
  against the template (`reasoning_effort_levels` / `reasoning_effort_rejected`
  strings in libllama-server-impl.so). `home/pi.nix` force-links the catalog
  to `~/.pi/agent/models.json`; the model appears after `nyx` + opening
  `/model` (reloads the file) or restarting pi.
- **Behavioral differences vs Radiance** (for the docs): KV cache lives only
  in the running server (no persistent host prefix tier) — restart = cold
  re-prefill; single slot, 131,072 retained tokens; sliding-window layers
  retain only their 2048-token ring.

## Exact files

- `plans/muse-glimmer.md` — this file; deleted when the plan lands
- `scripts/fetch-muse-glimmer.sh` — new
- `home/muse-glimmer.nix` — new (llamaCppRocm override + `llama-muse` unit)
- `home/default.nix` — add `./muse-glimmer.nix` import
- `scripts/ai.sh` — registry entry
- `hosts/nixos/bashrc.sh` — `BOX_DEFAULT_PORTS=8088,8090,8092,8093`
- `assets/pi/models.json` — `llama-muse` provider for pi (plus a comment sync
  in `home/pi.nix`)
- on landing: `docs/muse-glimmer.md` (this content, promoted), `docs/layout.md`
  map row, `short_summary.md` docs-table row

## Checklist

- [x] Analysis + evidence (this file)
- [x] `scripts/fetch-muse-glimmer.sh`
- [x] `home/muse-glimmer.nix` + `home/default.nix` import
- [x] `scripts/ai.sh` registry entry
- [x] `hosts/nixos/bashrc.sh` port
- [x] `assets/pi/models.json` — `llama-muse` provider (pi catalog)
- [x] syntax checks (`nix-instantiate --parse`, `bash -n`)
- [ ] `nyx` (user, host)
- [ ] `fetch-muse-glimmer` (user, host — `~/models` is read-only in the box)
- [ ] `ai off qwen4` (user — severs this agent session)
- [ ] `ai on muse` (user)
- [ ] smoke test: `/health`, `/v1/models`, short completion, one
      `reasoning_effort` probe (e.g. low vs xhigh token caps)
      (image completion deferred with vision)
- [ ] pi: relinked catalog shows `llama-muse/muse-glimmer-1.5-30b`; one
      completion + `/thinking` offers low/medium/high/xhigh
- [ ] if OOM at 128k, fall back in order: `--ubatch-size 256` →
      `--ctx-size 98304` → f16 KV at `--ctx-size 65536`
- [ ] on landing: promote to `docs/muse-glimmer.md`, update `docs/layout.md` +
      `short_summary.md`, delete this plan