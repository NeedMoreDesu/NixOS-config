# Qwen4 image/short-video vision on Radiance, tower out of VRAM

Status: **implemented, rebuild + smoke tests pending** (2026-12-11, commit
213a8a7). All four file edits are done and committed; what remains is
rebuild, startup-ledger check, the smoke tests, and the docs step — none of
which can run from inside the box sandbox (read-only store, no user bus). Run
from a normal shell: `nyx`, then work the checklist. This file is transient
work state: when it lands, move the durable behavior into `docs/radiance.md`
and delete this file. Do not treat it as documentation.

## Problem

`radiance-qwen4` is declared text-only end to end (`assets/pi/models.json`
`input: ["text"]`, opencode `attachment: false`), and the engine is built
text-only (`pkgs/radiance.nix` passes `-DRAD_WITH_FFMPEG=OFF`, commented "no
vision/PDF/media decoding path is part of this deployment"). The goal is for
qwen4 to **see short videos and animated GIFs** — not long-video analysis —
**without adding persistent VRAM use**, because the deployed arm D shape
(3 x 128k at a 12 GiB cap) is already tight: 1.51 GiB expert slab, 4.55 GiB of
weights streaming from the SSD tier.

Audio is **out of scope and impossible**: Qwen4-35B-A3B has no audio tower.
Verified from the model config (same `Qwen4MoeForConditionalGeneration`
architecture as the container): `vision_config` + `image_token_id` +
`video_token_id`, zero audio keys. Radiance's `qwen4exp_fp8` plugin lists
"vision, DFlash2/MTP" with no audio (contrast Gemma 4, which lists E2B/E4B
audio). A clip's audio track is ignored; if audio ever matters, transpose it
separately (Qwen3-ASR plugin or embeddings sidecar) and hand the text over.

## Evidence (all gathered 2026-12-11, nothing speculative here)

- **The deployed container already carries the vision tower.** `rad-info
  ~/models/qwen4-35b-a3b/qwen4-35b-a3b-iq4r-v4.rad` shows `language_model_only:
  0`, `image_token_id 248056`, `video_token_id 248057`, and the full
  `vision_config` (`qwen4_moe_vision`, depth 27, hidden 1152, intermediate
  4304). Upstream `docs/QWEN4-35B.md` states converted containers keep all 333
  vision tensors byte-for-byte (BF16), and the container's 22,149-weight count
  matches their vision-inclusive export exactly. No new download; Qwen4-35B-A3B
  is natively multimodal, there is no separate VL variant to fetch.
- **The engine supports it.** `docs/ARCHITECTURES.md`: `arch/qwen4exp_fp8`
  covers `qwen4_moe` with "vision". The config schema (upstream `docs/GUIDE.md`)
  has `vision-tower-placement` (default `auto`): *"Set `ram` to keep
  vision/audio encoders in host RAM and free VRAM for KV"* — the exact
  no-VRAM knob requested.
- **The build flag is the gate.** CMakeLists: `RAD_WITH_FFMPEG` (ON/OFF/AUTO,
  default AUTO) pulls `libavformat libavcodec libavutil libswscale
  libswresample` via pkg-config and enables the media-decoding path;
  `ON` without the libs is a hard CMake error. `docs/radiance.md` already
  records that `vision-tower-placement` was omitted from the deployed config
  because the text-only build leaves no tower to place.
- **The vision plugin is already built**: `pkgs/radiance.nix`'s buildPhase runs
  `ninja -k 0` over every plugin; only the media decode path is off.
- **Token economics for short video/GIF** (from the model's processor configs):
  patch 16 px, `temporal_patch_size: 2` (frame pairs merged), `merge_size: 2`,
  video processor is the Qwen3VL one → roughly ~200–450 vision tokens/frame at
  720p. A 3–5 s clip lands in the ~1–5k token range: trivial against the 128k
  window; the i4r KV carve needs no change. GIFs decode through the same
  ffmpeg frame-sampling path (a GIF is a video stream to libav).
- **Precedent for tower-in-RAM on this host**: Inkling's mmproj "stays in host
  RAM; image inputs are accepted but slow" (`assets/opencode/opencode.jsonc`
  comment) — the llama.cpp pattern Radiance's `ram` placement mirrors.
- **ffmpeg is already in the closure**: `pkgs.ffmpeg` is deployed for
  `llama-vl` and `llama-embed` media decoding; no new license or dependency
  surface.

## Goals / constraints

- No persistent VRAM addition: `vision-tower-placement: ram`; the expert slab
  stays 1.51 GiB, KV carve stays 2.71 GiB / 3 slots.
- Text-only behavior of the deployed service must not change (same sampler,
  same arm D shape, same Thinking budget).
- Reversible: one build flag + two config lines; revert is a rebuild of the
  old flag.
- Short clips/GIFs only; no long-video ingestion story (context-bound by
  design, not by a limiter we add).

## Chosen design

### Files

- `pkgs/radiance.nix`
  - `buildInputs` += `ffmpeg` (for the libav* dev files CMake pkg-checks).
  - `-DRAD_WITH_FFMPEG=OFF` → `ON` (explicit, not AUTO: a build that silently
    loses the media path is exactly the failure this deployment already hit
    once). Replace the "Text only" comment with what the flag now does.
- `home/radiance.nix`
  - Model config += `vision-tower-placement: ram` with a comment (tower ~0.8–1
    GiB BF16 stays in host RAM; nothing joins the 12 GiB card budget).
  - Server config: raise `max-body-mib` from the 512 default only if the smoke
    test shows base64 GIF/clip bodies hitting it; a short clip at moderate
    resolution usually fits 512. Decide from measurement, not guesswork.
- `assets/pi/models.json` — qwen4 entry: `input: ["text", "image"]`.
- `assets/opencode/opencode.jsonc` — qwen4 entry: `attachment: true`,
  `modalities.input: ["text", "image"]`.
- `hosts/nixos/bashrc.sh` — nothing expected (8092 already in
  `BOX_DEFAULT_PORTS`).

### Explicitly out of scope

- Audio of any kind (model has no audio tower).
- A second vision-sidecar service: `lfm-vl` (8090) remains the standalone
  describer/OCR option; this plan does not replace or touch it.
- Long-video frame budgets / fps knobs beyond what the engine defaults give.

## Implementation checklist

- [x] `pkgs/radiance.nix`: ffmpeg in `buildInputs`, `RAD_WITH_FFMPEG=ON`,
      comment updated.
- [ ] Rebuild (`nyx`); confirm the CMake status line "media decoding via
      libavformat <version>" appears in the build log, and the build does not
      regress the 8-job memory cap (device TUs unchanged; ffmpeg libs are
      host-side only).
- [ ] `home/radiance.nix`: `vision-tower-placement: ram` **done (committed)**;
      still pending: rebuild, `ai r qwen4`, read the startup ledger in
      `journalctl --user -u radiance-qwen4` for the tower's placement and
      size.
- [ ] **Pinned-pages check (the one real risk)**: `ttm.pages_limit` is 15.25
      GiB and the pool (10.5) + embedding (0.97) + checkpoints already consume
      most of it; an earlier start failed with "out of memory" doing exactly
      this kind of addition. If the ledger shows the tower pinned and the start
      fails, fall back to leaving `vision-tower-placement` at `auto` and
      measuring what `auto` actually does with a 12 GiB cap — or lower
      `host-pool-mib` within the slab-vs-pages tradeoff the bench documented.
      Record the outcome in the plan before deleting it.
- [ ] Smoke test images: one `data:` URL screenshot through
      `/v1/chat/completions` (model `qwen4-35b-a3b-iq4r`); confirm a correct
      description, and note TTFT cost (expect a few seconds: encode + ~1–3k
      prefill tokens at the measured ~430–540 tok/s live rate).
- [ ] Smoke test short video + GIF: a 2–4 s clip and an animated GIF as
      `data:` URLs; confirm frame-sampled understanding and record token counts
      from the usage block; bump `max-body-mib` only if a body is refused.
- [ ] Confirm the text path is untouched: one plain chat request, footer rates
      unchanged in shape, sampler still the thinking-mode set.
- [ ] Agent catalogs: pi `input` + opencode `attachment`/`modalities`
      **done (committed)**; still pending: `nyx`; `p -l` / `oc -l` still list
      the model; send an image through each agent.
- [ ] `docs/radiance.md`: new "Vision" section (what shipped, tower placement,
      measured token/TTFT numbers, the audio-is-frames-only fact, the
      `max-body-mib` decision); remove the "build is text-only" line from the
      deviations list; note in `docs/packages.md` if the model blurb says
      text-only.
- [ ] Delete this plan; `git add` the new/changed files before the final
      rebuild (flake sees only committed/staged files).

## Rollback

Revert `RAD_WITH_FFMPEG=OFF` and drop the two config lines; rebuild. Nothing
in the container, the fetch script, or the service shape changes, so rollback
is a pure rebuild with no data movement.