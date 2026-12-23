# Muse-Glimmer-1.5-30B (local, IQ3_S_RCO, llama.cpp ROCm)

**Status: service implemented and verified running 2026-12-23, text-only.**
Start it with `ai on muse`; the unit has no autostart. It is a dense-30B
uncensored sidecar on port **8093**, separate from Radiance (8092), llama-vl
(8090) and embeddings (8088). **Vision (mmproj) is deferred** — the installed
llama.cpp cannot load the projector (see [below](#vision-deferred-llamacpp-version-gap)).

## What it is

`AtomicChat/Muse-Glimmer-1.5-30B-Uncensored-GGUF` — the GGUF edition of
`meta-models/Muse-Glimmer-1.5-30B` with a **rank-1 refusal-direction ablation**
baked in at strength 1.1 across 105 tensors. The repo ships a separate LoRA that
must **not** be applied on top (the ablation is already in the weights).

It is a specialized sidecar — uncensored + `reasoning_effort` control — not a
replacement for Radiance Qwen4. The model is **dense** 30B, so decode is roughly
4–5× slower than Qwen4-35B-A3B (MoE, ~3B active, ~196 tok/s). Measured here:
**~34 tok/s decode**, flat across context, with prefill effectively free under
KV-cache reuse (see [measured](#measured-28k-context-session-2026-12-23)).

The chat template is **reasoning-only**: `reasoning_effort` selects the token cap
(low=8, medium=32, high=256, xhigh=512 default; there is no "off" mode).

## Model and service

| | |
| --- | --- |
| Container | `AtomicChat/Muse-Glimmer-1.5-30B-Uncensored-GGUF` rev `e7a89419e5ef0e888720dd2eca9c7e76fdbfb9a2` |
| File | `Muse-Glimmer-1.5-30B-Uncensored-RCO-10650M-IQ3_S_RCO.gguf` (10.65 GB) |
| SHA-256 | `4f6695bf45e374ca2115ba8c8c2989314474f6d72f16bd2af273a53f2ddf69f8` |
| Local path | `~/models/muse-glimmer-1.5-30b/Muse-Glimmer-1.5-30B-Uncensored-RCO-10650M-IQ3_S_RCO.gguf` |
| Unit | `llama-muse` (home-manager user service, no `[Install]`) |
| Port | 8093 (`127.0.0.1`) |
| Model id | `muse-glimmer-1.5-30b` (matches `--alias`) |
| Config | [`home/muse-glimmer.nix`](../home/muse-glimmer.nix) (llamaCppRocm override + unit) |

GGUF header: `general.architecture = muse-glimmer`, `general.size_label = 28B`,
context_length 1048576 (native 1M — unreachable on this card), 32 q heads /
**2 kv heads**, head_dim 128, sliding_window 2048, vocab 202048, 731 tensors.
The file stores ordinary mixed quant types — IQ3_S ×102, IQ4_XS ×76, IQ2_XXS ×65,
IQ3_XXS ×46, Q5_K ×43, IQ2_S ×40, IQ2_XS ×34, Q4_K ×10, Q2_K ×2. **RCO/GSQ are
quantization-time techniques, not runtime types** — the installed `libggml-hip.so`
carries dequantize/matmul kernels for every one of them.

## Vision deferred (llama.cpp version gap)

The repo ships an mmproj (`mmproj-Muse-Glimmer-1.5-30B-Uncensored-F16.gguf`,
~3.85 GB, currently **orphaned on disk**). Loading it crashes the server: the
mmproj declares `clip.vision.projector_type = muse-glimmer-1.5`, but the
installed llama.cpp 1.1.1 — and every release to date (latest v1.2.0,
2026-12-16) — only knows the older `muse-glimmer` projector. The failure is
`load_hparams: unknown projector type: muse-glimmer-1.5` → `failed to load
multimodal model` → exit. (The ~11.4 GiB VRAM "flash then drop" at startup is
the 30B weights loading fine, then the projector load killing the process.)

Glimmer **1.5** vision landed upstream 2026-12-18 (`b4db4ebf88` "model : support
Glimmer 1.5 vision and video (mtmd + converter)"), which is **after** the latest
release v1.2.0 (2026-12-16) and after the installed 1.1.1 (2026-12-04); the model
card was tested against master `af0cdb0a1e50` (2026-12-18). So a nixpkgs bump
(max 1.2.0) does **not** fix it — vision needs a master pin (≥ `b4db4ebf88`) with
ROCm, which would also change llama.cpp for qwen4 / llama-vl / llama-embed
(shared `pkgs.llama-cpp`). Deferred deliberately; revisit when nixpkgs ships a
llama.cpp containing the fix.

**To re-enable** once that lands: in [`home/muse-glimmer.nix`](../home/muse-glimmer.nix)
re-add the `mmproj` attribute, `--mmproj <path>` + `--no-mmproj-offload`, and a
`ConditionPathExists` for it; re-add the mmproj fetch line (SHA-256
`c59b3318db3e93dda9c60a651b4fcbff81451540946b5ee46ea1dfe1a8d146c7`) to
[`scripts/fetch-muse-glimmer.sh`](../scripts/fetch-muse-glimmer.sh); and set
`input: ["text","image"]` for the model in `assets/pi/models.json`.

## Why 128k, and q8_0 KV

Dense 30B weights = 10.65 GB = **9.92 GiB**. At 128k context on the RX 9070 XT
(~12.8 GiB usable under the desktop):

- f16 K+V KV ≈ 1.83 GiB → total ~12.2–12.6 GiB → **no margin, OOM-prone**.
- **q8_0 K+V KV ≈ 0.91 GiB → total ~11.4 GiB, ~1 GiB margin** → chosen default.
  This is the lever that makes 128k fit; quality impact at q8_0 is negligible.

Native 1M context is unreachable (KV alone would be ~13 GiB at f16). 128k is the
target; 64k is a safe fallback. If 128k OOMs, fall back in order:
`--ubatch-size 256` → `--ctx-size 98304` → f16 KV at `--ctx-size 65536`.

## Service

`llama-muse` runs `llama-server` from the same ROCm `llama-cpp` build as
llama-vl / llama-embed (`rocmSupport = true`, `gfx1201`), loopback only:

```
--model ...RCO-10650M-IQ3_S_RCO.gguf
--alias muse-glimmer-1.5-30b --jinja
-n-gpu-layers 99 -c 131072 --parallel 1
--flash-attn on --batch-size 2048 --ubatch-size 512
--cache-type-k q8_0 --cache-type-v q8_0
--temp 1.0 --top-p 0.95 --top-k 64
--host 127.0.0.1 --port 8093
```

- `--jinja` is **required**: the template is reasoning-only and drives
  `reasoning_effort`. Clients pass
  `chat_template_kwargs: {"reasoning_effort": "low|medium|high|xhigh"}`.
- Sampler pinned to the file's own metadata (temp 1.0 / top-p 0.95 / top-k 64) —
  same reasoning as `home/radiance.nix`: a pinned revision cannot silently change
  the deployed sampler.
- `Restart=on-failure`, `RestartSec=2`, `TimeoutStopSec=5s` (so `ai off` cannot
  block on a loading server); `ConditionPathExists` on the model only.

## Files

| File | Purpose |
| --- | --- |
| `scripts/fetch-muse-glimmer.sh` | Pinned rev + SHA256, target GGUF only (no mmproj — vision deferred). |
| `home/muse-glimmer.nix` | `llama-muse` user service (llamaCppRocm override) + `fetch-muse-glimmer` wrapper. |
| `home/default.nix` | Imports `./muse-glimmer.nix`. |
| `scripts/ai.sh` | Registry entry `llama-muse` (rank 20). |
| `hosts/nixos/bashrc.sh` | `BOX_DEFAULT_PORTS=8088,8090,8092,8093`. |
| `assets/pi/models.json` | pi `llama-muse` provider (text-only). |

## Use

```bash
fetch-muse-glimmer           # one-time, ~10.65 GB
ai off qwen4                 # must free the VRAM first (see gotchas)
ai on muse
curl -s http://127.0.0.1:8093/health
curl -s http://127.0.0.1:8093/v1/models | jq .
journalctl --user -u llama-muse -f
```

Minimal completion:

```bash
curl -sS http://127.0.0.1:8093/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"muse-glimmer-1.5-30b",
       "messages":[{"role":"user","content":"hi"}],
       "max_tokens":256}' | jq -r '.choices[0].message.content'
```

## Measured: 28k-context session (2026-12-23)

pi session `~/temp/muse_bench`, 19 assistant turns, context 3,448 → **27,709
tokens**. Per-turn `usage` + `durationMs` recorded by pi. `prefill` = new
(uncached) + cache-read tokens presented that turn; `decode tok/s` = output /
request duration (end-to-end).

| turn | context | prefill tok | of which cached | out tok | dur s | decode tok/s |
|-----:|--------:|------------:|----------------:|--------:|------:|-------------:|
| 1 | 3,448 | 3,338 | 3,333 | 110 | 3.4 | 32.8 |
| 2 | 5,304 | 3,526 | 3,447 | 1,778 | 50.1 | 35.5 |
| 3 | 9,139 | 5,328 | 5,303 | 3,811 | 107.9 | 35.3 |
| 4 | 9,332 | 9,163 | 9,138 | 169 | 5.0 | 34.1 |
| 5 | 10,176 | 9,986 | 9,331 | 190 | 6.3 | 30.2 |
| 6 | 10,275 | 10,204 | 10,175 | 71 | 2.2 | 32.8 |
| 7 | 10,754 | 10,630 | 10,274 | 124 | 3.9 | 31.6 |
| 8 | 14,341 | 10,783 | 10,753 | 3,558 | 102.6 | 34.7 |
| 9 | 14,708 | 14,366 | 14,340 | 342 | 10.1 | 34.0 |
| 10 | 17,983 | 14,970 | 14,707 | 3,013 | 88.3 | 34.1 |
| 11 | 18,178 | 18,006 | 14,965 | 172 | 7.5 | 22.8 |
| 12 | 21,592 | 18,267 | 18,177 | 3,325 | 98.2 | 33.9 |
| 13 | 21,790 | 21,617 | 21,591 | 173 | 5.3 | 32.6 |
| 14 | 22,254 | 22,060 | 21,789 | 194 | 6.3 | 30.7 |
| 15 | 25,614 | 22,363 | 22,253 | 3,251 | 97.1 | 33.5 |
| 16 | 25,898 | 25,639 | 25,613 | 259 | 8.0 | 32.6 |
| 17 | 26,485 | 26,351 | 25,897 | 134 | 4.7 | 28.3 |
| 18 | 27,067 | 26,891 | 26,484 | 176 | 5.8 | 30.1 |
| 19 | 27,709 | 27,475 | 27,066 | 234 | 7.6 | 30.8 |
| **Σ** | peak **27,709** | **300,963** | **294,636 (97.9%)** | **21,084** | **620.2** | **34.0** |

Findings:

- **Decode 34.0 tok/s overall, flat ~30–35 from 3.4k to 27.7k context.** The
  cleanest reads are the large generations (turns 2/3/8/10/12/15, 1.8k–3.8k
  tokens each): 33.5–35.5. Decode is bound by streaming the ~10 GB of weights per
  token; KV-attention cost at 28k is small next to that, so 28k behaves like 5k
  for speed — **the 128k ceiling is VRAM, not throughput.** (The 22.8 on turn 11
  is a 172-token blip where fixed per-request overhead dominates, not a slowdown.)
- **Prefill is ~98% KV-cache hits.** 300,963 prefill tokens processed, but only
  **6,327 were new** (the latest user/tool message per turn, 5–655 tokens);
  **294,636 (97.9%)** were reused from the slot's cache. A 27k-context turn
  therefore costs almost no prefill *compute*.
- **pi end-to-end (34.0) vs llama-server pure decode (~38):** the gap is
  per-request overhead and measurement point; same ballpark.
- pi logs `durationMs` as prefill+decode combined and does not split them, so a
  per-turn *prefill tok/s* is not derivable from this data. For exact cumulative
  prefill throughput, `curl -s http://127.0.0.1:8093/metrics` on the host.

Single data point: one RX 9070 XT, q8_0 KV, IQ3_S RCO quant. Numbers shift with
quant, KV cache type, and batch/ubatch settings.

## pi

`assets/pi/models.json` declares a `llama-muse` provider (8093/v1,
openai-completions) with model `muse-glimmer-1.5-30b`: `input: ["text"]` (vision
deferred), `reasoning: true`, `contextWindow: 131072`, `maxTokens: 16384`, and a
`thinkingLevelMap` exposing exactly the template's four levels (low/medium/high/
xhigh; off/minimal/max hidden — the template has no "off" mode).
`supportsReasoningEffort: true` is safe: llama-server 1.1.1 parses top-level
`reasoning_effort` and validates it against the template
(`reasoning_effort_levels` / `reasoning_effort_rejected` in
`libllama-server-impl.so`). `home/pi.nix` force-links the catalog to
`~/.pi/agent/models.json`; the model appears after `nyx` + opening `/model`
(reloads the file) or restarting pi.

## Gotchas

- **VRAM exclusivity with Radiance.** Cannot run concurrently with
  `radiance-qwen4` (~13.4 GiB). Sequence: `ai off qwen4` → `ai on muse`. Stopping
  qwen4 severs any pi/opencode session it serves — including an agent doing this
  setup, so that step is the user's from a host terminal.
- **Rank ordering.** `llama-muse` is rank 20 in `scripts/ai.sh`, so `ai on -l`
  still picks `radiance-qwen4` (rank 5); lfm stays rank 30.
- **pi lists `llama-muse` even when the service is down**; selecting it just fails
  the request. Switching to it requires `ai off qwen4` first.
- **Box port forwarding.** `box` forwards only `BOX_DEFAULT_PORTS`; a box started
  before 8093 was added to `hosts/nixos/bashrc.sh` cannot reach it until restarted
  (bash does not refresh an already-sourced variable). `~/.bashrc` sources the repo
  file directly, so a fresh terminal + `box` picks it up.
- **Orphaned mmproj.** `~/models/muse-glimmer-1.5-30b/mmproj-...F16.gguf`
  (~3.85 GB) is unreferenced while vision is deferred; keep it for the re-enable
  above, or delete it.
- **Un-wired speed options** (not in the unit): the DFlash2 drafter
  (`dflash-...-Q4_0.gguf`, +1.57 GB, `--spec-type draft-dflash2`, ~1.5–2× decode)
  and the `GSQ-RCO-7950M-IQ2_XXS_S` variant (7.95 GB, ~25% faster at ~80.7%
  top-1 agreement).