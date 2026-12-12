# Radiance: Qwen4-35B-A3B on RDNA4

Radiance 2.8.0 serves the IQ4R-V4 container of Qwen4-35B-A3B (MoE, 256 experts,
MTP drafter, 19 GiB PLE n-gram table) on the RX 9070 XT. The engine is built by
[`pkgs/radiance.nix`](../pkgs/radiance.nix); the model is fetched by
[`scripts/fetch-qwen4.sh`](../scripts/fetch-qwen4.sh). The service is a plain
user unit, **not autostarted**: `ai on qwen4`, `ai off`.

The deployed service runs **one 128k sequence at a 13.5 GiB budget** (since
2026-12-12, raised from 13 GiB the day before; arm A's shape at the raised
cap): 131k retained tokens, so one
128k conversation live at a time, with finished ones parked in the host prefix
cache. The batch
measurements show 2 x 64k is 8 % faster on the eight short jobs and 2 x 128k is
the only shape that holds two long contexts, but the workload is one agent
thread at a time and a second slot is a cost on every request: at this cap
1 x 128k measures 41 % more prefill and ~11 % more decode, 63.9 s against
92.9 s for a cold 128k first token
([measured 2026-12-11](#one-slot-vs-two-for-one-stream-2026-12-11)). With two
different sessions really in flight the second slot wins 1.2-1.3x on wall time
([two streams](#two-streams-what-the-second-slot-buys-2026-12-11)); with one,
a second request queues.

**What a turn costs now** (2026-12-12, deployed config at 13.5 GiB, cold
prefill and resume measured separately at 16k steps to the cap, two ladders on
one engine; full tables in [the bench](locallama/radiance_qwen4_bench.md#re-bench-at-the-135-gib-cap-2026-12-12)):

- Prefill is flat at **~5,100 tok/s** from 16k to 130k: 3.2 s for 16k, 19.2 s
  for 98k, **25.6 s for a 130k prompt** (+512 out = 27.5 s total). The
  63.9/92.9 s cold-128k numbers above are pre-fix history: the 12.5 GiB host
  pool plus the 13.5 GiB card cap are ~2.4x the 2026-12-11 one-slot prefill.
- Decode is **~185-210 tok/s (median ~196) with no decay over context** - the
  long-context cost is the prefill, paid once.
- A resume from a held checkpoint is cheap and now deep at every point: 3.7 s
  prefill for a 115k turn (96,256 cached). At the 13 GiB cap the same row fell
  back to 4,096 cached and cost 25.5 s.
- The host-pool starvation seen at 13 GiB under bench churn
  ([the abort](locallama/radiance_qwen4_bench.md#the-second-rep-aborted-at-114688-normal))
  did not recur at 13.5 GiB: two full ladders with `starved_pool` 0.

The third slot (3 x 128k) measured *faster* with two streams at 12 GiB
(+8.5 % against a same-day C), but it is paid at startup whether or not it is
used, and the deployment serves one agent thread at a time: with a heavy
desktop the 12 GiB cap backed only 71 % of the 3 x 128k carve and the smaller
expert slab starved the expert mover on 2026-12-11 (see
[gotchas](#gotchas)). All measurements, including the raw per-batch and
per-request record, are in
[the bench](locallama/radiance_qwen4_bench.md); the summary and reasoning are
[below](#the-batching-measurements).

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

The config closes a reasoning run at `thinking-token-budget: 8192` for every
request that does not set its own: at that many reasoning tokens the block is
ended and the answer follows, so one long reasoning run cannot spend the
client's whole `max_tokens` and leave nothing (which ends at
`finish_reason: length` with no answer). pi overrides it per request with a
level-dependent value — `compat.thinkingTokenBudgetField:
"thinking_budget_tokens"` in `assets/pi/models.json`, medium = 8192 — and its
`maxTokens: 16384` leaves room for the answer. Radiance needs a reasoning
block that ends in one token (`` here) for the budget to apply, and a
request's own value wins over this default.

### Sampling

The service runs Qwen4's recommended **thinking-mode** set: `temp: 1.0`,
`top-p: 0.95`, `top-k: 20`, `min-p: 0.0`, `presence-penalty: 0.0`,
`repetition-penalty: 1.0`. That is the card's set verbatim (it also lists the
non-thinking set, `0.7 / 0.80 / 20 / 0` plus `presence_penalty: 1.5`, for
requests that turn thinking off). Neither `assets/pi/models.json` nor
`assets/opencode/opencode.jsonc` sends sampling parameters, so this YAML
decides every local Qwen4 request; pi's `compat` only covers the thinking
budget.

The container already carries the same three numbers as `generation.*`
metadata (`temperature 1`, `top_p 0.95`, `top_k 20`, `do_sample 1`), and
Radiance's resolution order is `generation-config:` → `<model>.generation.json`
→ the container's metadata → built-in defaults, with the YAML keys overriding
all of them. They are pinned in `home/radiance.nix` anyway so a container rev
that drops the metadata cannot silently change the deployed sampler; the
penalty pair is the card's neutral value, pinned for the same reason.

Until 2026-12-11 the unit ran `temp: 0`, `top-p: 1.0`, `top-k: 0` — the bench's
determinism setting (see the batching tables, all measured at `temp: 0`),
inherited by the service when it was created and never a deployment decision.
Greedy decoding is what Qwen's cards warn against (Qwen3: "DO NOT use greedy
decoding, as it can lead to performance degradation and endless repetitions"; Qwen4 keeps `do_sample: true`, `temperature 1.0` in its own
`generation_config.json`).

One Radiance-specific trap: `top-k: 0` is **not** "off" — the engine's flag
docs call it "the 1024 most likely tokens, the sampler's candidate width". At
`temp: 0` that did not matter (argmax ignores it); with `temp: 1.0` the
recommended `top-k: 20` is what keeps the candidate set narrow. `draft-coupling`
stays at its default (`off`); the flag only has an effect on sampled requests
("more accepted drafts on sampled requests, the same output law"), so it became a
candidate to measure alongside `num-speculative-tokens: 2` only now that the
service samples at all.

The endpoint is wired into the local agent catalogs: `assets/pi/models.json`
and `assets/opencode/opencode.jsonc` declare
`radiance-qwen4/qwen4-35b-a3b-iq4r` (text+image input, 131072 context,
16384 output).
`oc -l`, `nyoc -l`, `nypi -l` and `p -l` select it, and `ai on -l` starts the
unit. Port 8092
is in the host's `BOX_DEFAULT_PORTS`, so sessions inside `box` reach it.

## Vision: images, short video/GIF, documents

Deployed 2026-12-11. Qwen4-35B-A3B is natively multimodal — the IQ4R-V4
container carried all 333 vision tensors from the start (852 MiB BF16 encoder
tower, 27 layers, `vision_config` depth 27) — the gate was the engine build.
`pkgs/radiance.nix` now builds with `-DRAD_WITH_FFMPEG=ON` (explicit, not
AUTO: ffmpeg is in `buildInputs`, so a dropped flag fails the CMake pkg-check
loudly instead of silently losing the media path), and the model config sets
`vision-tower-placement: ram` and `documents: true`. `/v1/models` reports
`image: true, video: true, audio: false`.

The tower stays in host RAM: nothing joins the card budget (13.5 GiB), and
the expert slab and KV carve are unchanged. The cost moves to the host side — see
the gotcha below about `ram` placement refusing startup when MemAvailable is
low.

Token economics (from the model's processor configs): patch 16 px,
`temporal_patch_size: 2` (frame pairs merged), `merge_size: 2` — roughly
200-450 vision tokens per frame at 720p, so a 3-5 s clip lands in the ~1-5k
token range, trivial against the 131k window. GIFs decode through the same
ffmpeg frame-sampling path (a GIF is a video stream to libav).

Measured 2026-12-11 against the deployed service (direct API, base64 data
URLs):

| Input | Size | Prompt tokens | Result |
| --- | ---: | ---: | --- |
| mp4 clip (screaming-marmot meme) | 924 KiB | 797 | correct multi-frame description; TTFT 1.61 s (first reasoning token), 2.63 s first answer token, ~3 s total |
| animated GIF (marmot) | 3.5 MiB | 805 | animated content understood |

Both fit under the default `max-body-mib: 512` with headroom, so the body cap
stays at the default. The client shape for video/animation is a content part
`{"type":"video_url","video_url":{"url":"data:video/mp4;base64,..."}}`;
GIFs go through the same `video_url` shape with `data:image/gif` (pi's `read`
on a GIF shows only the first frame — its image path is single-frame decode).

**Audio is out of scope and impossible**: Qwen4-35B-A3B has no audio tower
(the model config carries `vision_config` + `image_token_id`/`video_token_id`,
zero audio keys), so a clip's audio track is ignored. If audio ever matters,
transpose it separately (Qwen3-ASR plugin or the embeddings sidecar) and hand
the text over.

**pi cannot send video itself**: the models schema's `input` enum is
`text|image` and tool results carry image blocks only, and no existing package
bridges video to a *local* OpenAI-compatible engine (`pi-web-access` uploads
to Gemini's cloud, `@yuechou/omp-video-understanding` uses the MIMO cloud
API, `@getpipher/vision` is images only). In-agent video would be a small
custom extension: a tool that base64s the file, POSTs `video_url` + prompt to
`http://127.0.0.1:8092/v1/chat/completions`, and returns the text answer.
Image inputs already work through pi's `read`.

**Documents** (`documents: true`): each PDF page arrives as its text plus a
page picture (`document-page-tokens` default 1568; `detail: low` per part =
512), rendered by sandboxed `rad-pdf` (server caps: 100 pages, 50 MiB, 60 s
timeout); page pictures are prefix-cache-keyed by pixels, so re-sending a file
across turns reuses the prefix. Plain text files (the engine's MIME +
extension whitelist, UTF-8) arrive as one text part, no rendering.

## The batching measurements

Measured 2026-12-09 on this host, Radiance 2.8.0, ROCm 7.2.4, `tp: 1`, with the
eight Oliver Twist ch01–ch08 jobs (same prompts, `temp: 0`, `max_tokens: 800`,
thinking off). Three arms share `gpu-memory-mib: 10752`, `host-pool-mib: 10752`
and every other option:

- **A**: `max-num-seqs: 1`, `max-model-len: 131072` — 131,072 retained tokens.
- **B**: `max-num-seqs: 2`, `max-model-len: 65536` — 131,072 retained tokens.
- **C**: `max-num-seqs: 2`, `max-model-len: 131072` — 262,144 retained tokens;
  the doubled KV and per-sequence state come out of the expert slab.

One warmup batch per arm was discarded; the tables are medians of batches 1–3.
Eight jobs per batch, 24 measured batches in all.

### Per-arm medians

| | A: 1 x 128k | B: 2 x 64k | C: 2 x 128k |
| --- | --- | --- | --- |
| Retained tokens | 131,072 | 131,072 | 262,144 |
| Wall time, 8 jobs | 35.2 s | 27.8 s (**1.26x vs A**) | 30.3 s (1.16x vs A, 0.92x vs B) |
| Generated tokens | 4,438–4,490 | 4,666–4,922 | 4,557–4,767 |
| Aggregate | 126.2 tok/s | 172.2 tok/s | 155.3 tok/s |
| Per-stream decode | 146.8 tok/s | 114.2 tok/s (0.78x vs A) | 104.3 tok/s (0.71x vs A) |
| Prompt processing, per-request median (TTFT; prefix warm) | 7,298 tok/s | 2,841 tok/s | 2,979 tok/s |
| Prompt processing, wall-clock (pair-max; prefix warm) | 6,627 tok/s | 5,224 tok/s | 4,500 tok/s |
| Median TTFT on the 8 jobs (prefix warm) | 700 ms | 1.70 s | 1.29 s |
| Expert hit rate | 0.847 | 0.863 | 0.843 |
| PCIe+SSD bytes per generated token | 95.1 MB | 71.9 MB (−24.3 %) | 84.9 MB (−10.7 % vs A, +18.0 % vs B) |
| Control TTFT (cold prefix) | 127,108 tok, 132.5 s (959 tok/s) | 63,554 tok, 62.6 s (1,016 tok/s) | 127,108 tok, 155.5 s (818 tok/s) |

### Every measured batch

| Arm | Batch | Wall | Tokens | Aggregate | Hit rate | Off-card bytes/token |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| A | 1 | 35.72 s | 4,438 | 124.2 tok/s | 0.848 | 95,098,643 |
| A | 2 | 35.17 s | 4,490 | 127.7 tok/s | 0.847 | 95,010,588 |
| A | 3 | 34.95 s | 4,438 | 127.0 tok/s | 0.846 | 96,289,182 |
| B | 1 | 27.81 s | 4,789 | 172.2 tok/s | 0.863 | 71,943,837 |
| B | 2 | 27.21 s | 4,666 | 171.5 tok/s | 0.860 | 73,151,231 |
| B | 3 | 28.41 s | 4,922 | 173.3 tok/s | 0.865 | 70,139,750 |
| C | 1 | 30.51 s | 4,699 | 154.0 tok/s | 0.843 | 84,882,886 |
| C | 2 | 29.93 s | 4,557 | 152.2 tok/s | 0.846 | 84,045,880 |
| C | 3 | 30.26 s | 4,767 | 157.5 tok/s | 0.840 | 85,222,195 |

The warmup batches (discarded) were A 62.4 s / 4,612 tok, B 44.0 s / 4,866 tok,
C 62.3 s / 4,768 tok; they carry the heat engine's first placement and PAGE
CACHE warming, which is why they are not in the medians.

### Startup ledger

| | A | B | C |
| --- | ---: | ---: | ---: |
| "Already held" at startup (desktop + code objects) | 3.33 GiB | 3.29 GiB | 3.14 GiB |
| Activation arena (max-context dependent) | 1.35 GiB | 1.08 GiB | 1.35 GiB |
| Claimable after fixed costs | 5.48 GiB | 5.78 GiB | 5.67 GiB |
| Expert slab in the base VRAM split | 1.86 GiB | 2.06 GiB | 1.11 GiB |
| KV carve, worst case | 925.56 MiB | 1.02 GiB | 1.81 GiB |
| Weights read from the SSD tier | 4.18 GiB | 3.98 GiB | 4.97 GiB |

All three ran with the same configured cap (`gpu-memory-mib: 10752`) and the
same host pool; none of them got a larger budget. Inside the cap the engine
subtracts the measured "already held" (Plasma + code objects) and a
max-context-dependent activation arena, then splits the rest between KV and the
expert slab:

- B's 64k context needs a **1.08 GiB** arena instead of 1.35 GiB at 128k, so it
  has 0.27 GiB more claimable than A. Combined with 0.04 GiB less "already
  held", its slab is 0.20 GiB **above** A's, not below as the plan expected
  (inside the plan's 0.25 GiB control bound, opposite in sign, recorded).
- C keeps A's 1.35 GiB arena but reserves 0.88 GiB more for KV and state, so
  its slab is 0.75 GiB below A's and 0.95 GiB below B's, and ~1 GiB more
  weights stream from the SSD. C is therefore at a slightly *harsher* effective
  condition, not a more generous VRAM limit.
- The desktop's "already held" moved by 0.19 GiB across the three starts
  (3.33 / 3.29 / 3.14 GiB), which is the residual run-to-run noise.

The base split is what the engine reserves; idle KV blocks are lent to the
slab (up to 784 MiB on A/B, 1.55 GiB on C) until a request fills the context.
These differences are recorded rather than corrected: they are part of the
configurations being compared, and they affect C far more than the A/B
decision.

### Decision and deployment

The plan's rule was: adopt 2 x 64k only if wall time improves by ≥ 1.25x,
per-stream decode stays ≥ 0.60x arm A's, and expert traffic per generated token
does not worsen by > 5 %. B gives 1.26x, 0.78x and −24.3 % — all three hold.
That rule was written for the eight short jobs; it picks B as the fastest shape
for them.

Arm C answers the follow-up: 2 x 128k is 16 % faster than A on the same eight
short jobs, but 8 % slower than B, with 9 % lower per-stream decode, 18 % more
off-card traffic and a 23 s worse cold 128k TTFT (155.5 s vs A's 132.5 s)
because the larger KV carve takes ~1 GiB from the expert slab.

**C (2 x 128k) was deployed, by deliberate choice, not by the rule:** the point
of the deployment is several concurrent long-context streams (262k retained
tokens), and C was the only arm that held them. It costs 8 % on short jobs and
23 s on a cold 128k first token against the alternatives. The follow-up below
measured **arm D** (3 x 128k at 12 GiB, 393k retained tokens), faster with two
streams and holding a third, and deployed it 2026-12-10. It was reverted on
2026-12-11 to 2 x 128k at 13 GiB, and the same day to **1 x 128k**: the third
slot's KV/state came out of the expert slab, a heavy desktop left the 12 GiB
carve only 71 % backed, and the single-stream measurement below priced the
second slot at 12-45 % per request. The deployed 1 x 128k is the fastest way to
serve a single long prompt; 2 x 64k (B) remains the fastest for the short-job
workload.

Read the prompt-processing rows with their caveat: the measured batches reuse
the same eight prompts, so from batch 1 on the 2048/4096-token prefix cache
serves the start of most prompts (the logs show `cache 2048`/`cache 4096`);
these are warm-cache rates, not cold prefill. With that caveat, A processes a
request ~2.5x faster than B/C because it has the whole expert slab and no
second stream. B/C do overlap the two prefills — their wall-clock prompt
processing is 5,224/4,500 tok/s, far above the per-stream 2,841/2,979 — but it
stays below A's 6,627 because the slab and PCIe are shared and one prompt waits
while the other prefills (`waiting` peak 1).

The clean cold-prefill comparison is the control row (prefix cache reset,
single long prompt): 959 tok/s (A), 1,016 (B at 64k), 818 (C). B is slightly
faster than A there because its measured slab was 0.2 GiB larger, so do not
read the warm-cache per-request ratio as a cold-prefill ratio. A proper
cold-prefill throughput run would reset the prefix cache before every batch and
count `prompt_tokens_details.cached_tokens`; that was not done here because
prefix reuse is held constant by design and the decision is on wall time.

The earlier "Σtokens / ΣTTFT" figure (6,629/2,823/2,833) is deliberately not in
the table: it is a time-weighted mean of the per-stream rates, not a parallel
throughput, and for B/C it counts the two concurrent TTFTs twice. It is lower
than the per-request median because requests with the longest TTFT (the larger
prompts, at the lower rates) carry the most weight.

Generated tokens are not identical across arms (A 4,438–4,490, B 4,666–4,922,
C 4,557–4,767) because Radiance is not deterministic across placements
(`Deterministic: False` in its own report), even at `temp: 0`. The jobs are the
same prompts and sampler; wall time is the economic metric, and B also wins on
aggregate throughput after the ~7 % extra output is accounted for.

The corpus is Gutenberg #730 converted to markdown; its token counts are
ch01 1,522 · ch02 5,593 · ch03 4,496 · ch04 3,815 · ch05 5,909 · ch06 2,531 ·
ch07 3,427 · ch08 4,484 (31,777 total, so the jobs are shorter than the plan's
8–12k estimate but identical in every arm). `/stats` showed `running` peak 2
during B and C (`waiting` peak 1 while the second prompt prefilled), so the
pairs really decoded concurrently rather than being queued.

The raw driver, configs, logs, `/stats` and `/metrics` scrapes and the TSVs
are under `~/.local/share/radiance-bench/` when the benchmark is run:

```sh
radiance-bench corpus          # Gutenberg #730 -> ch01..ch08
radiance-bench configs check   # a/b/c.yaml; only max-num-seqs/max-model-len differ
radiance-bench start a         # foreground variant: serve a
radiance-bench tokens smoke a
radiance-bench bench a 3       # warmup + 3 measured batches
radiance-bench control a       # cold 128k TTFT (c also targets 128k)
radiance-bench stop a
# same for b and c, then:
radiance-bench summary         # medians, all ratios, the decision rule
```

### Measured follow-up: a third slot at 12 GiB (2026-12-10)

`max-num-seqs` sizes the KV carve and the state table at startup, so a third
slot is paid whether or not it is used. Measured anyway, arm D (C with
`gpu-memory-mib: 12288` and `max-num-seqs: 3`) with two streams:

- Two streams, fresh server per context, 512 tokens: 126.0 / 141.5 / 131.1 /
  129.5 tok/s at 32k / 64k / 96k / 128k, against a same-day re-run of C at
  118.2 / 123.1 / 129.1 / 116.4 - **+8.5 % mean, faster at every context**, not
  slower, because the +1.5 GiB of budget exceeds the third slot's ~926 MiB of
  KV/state: the slab is 1.51 GiB against C's 0.92 GiB and 0.63 GiB less streams
  from the SSD. The accumulated single-server sweep agrees (+6.8 % mean).
- It is slower than *12 GiB with two slots* (slab ~2.6 GiB): that is the price
  of the spare slot, and it still beats the deployed config.
- The `kv_exhausted` from the 2x128k accumulation did not reproduce on either
  arm (all four contexts in one process, no preemption, no failure), so this
  run neither reproduces the fault nor shows the third slot preventing it; it
  does raise the paged pool to 393,272 tokens and the state table to 3 slots,
  and it shrinks the deliberately unclaimed headroom from 5.42 to 3.92 GiB.

**Deployed 2026-12-10:** `home/radiance.nix` runs arm D - `gpu-memory-mib:
12288`, `max-num-seqs: 3`, everything else as C. Full tables and the ledger:
[bench](locallama/radiance_qwen4_bench.md#arm-d-three-slots-at-12-gib-measured-2026-12-10).

### Deviations from the plan's control table

Everything below was forced by 2.8.0 or measured, and is identical in every arm:

- `state-cache-dtype: f32`, not f16: `qwen4exp_fp8` declares its recurrent
  state at f32 only. It costs ~246 MiB/seq of the KV carve (measured: 245.10
  MiB per sequence on B and C, 122.55 MiB on A with one sequence).
- `weights-disk-tier: true`: the planned VRAM + host budgets do not hold all
  16.25 GiB of routed experts (the base slabs are 1.86–2.06 GiB against 10.48
  GiB pinned in A/B, and 1.11 GiB in C). 3.98–4.97 GiB park on the SSD tier
  and stream from the container, in every arm.
- `chat_template_kwargs: {enable_thinking: false}` (benchmark only).
- The plan's optional arm C (4 x 32k) was not run; C here is the 2 x 128k
  probe.

### Single stream (what the pi footer shows)

The eight-job bench is the workload the shape was chosen on; an agent session
is one stream with a growing conversation, where most of the prefix is warm and
only the new turn is prefilled. Measured 2026-12-10 against arm C (the
deployment at the time), idle engine, `temp: 0`, thinking off, one stream,
streaming with `stream_options.include_usage`, client clock at ns resolution:

| Prompt | Cached | pp (uncached/TTFT) | pp (full prompt/TTFT) | Server `prompt_per_second` | tg | TTFT |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 3,378 | 2,048 | 780 | 1,975 | 780 | 120 | 1.7 s |
| 14,121 | 12,288 | 930 | 7,270 | 930 | 120 | 1.9 s |
| 54,186 | 53,248 | 570 | 32,800 | 575 | 98 | 1.6 s |
| 54,186, cold prefix | 12,288 | 840 | 1,090 | 842 | 77 | 49.8 s |

pp and tg are medians of 2-3 warm runs of 256 output tokens. The deployment
moved to arm D the same day; its larger expert slab should leave tg no worse,
but D was not re-measured for this table. A 756-token run at 14,121 prompt gave
118 tg; two concurrent 756-token streams at the same prompt gave 79.5 / 65.3 tg
(109 aggregate), so short agent turns do not reproduce the 800-token jobs'
104.3 / 155.3.

On localhost the client-side pp agrees with the engine's own
`timings.prompt_per_second` to within 1 % (780/780, 930/930, 570/575), so the
pi footer measures this correctly. What it shows is the *uncached tail*; the
warm rows above divide the full prompt by TTFT (the bench's method), and the
two differ by the cache ratio — 58x at 54k. Even fully cached, local pp tops out
around 80k (a 131k prompt against the ~1.6 s TTFT floor), so the footer's
millions can only come from a remote provider with a tens-of-milliseconds
TTFT, i.e. cache accounting, not prefill ([packages](packages.md)). One
concurrency caveat: with two streams on the same prefix, one stream's reported
`cached_tokens` disagreed with what the engine actually prefilled (469 pp
client-side vs 893 server-side), so the footer can under-read there.

### One slot vs two, for one stream (2026-12-11)

At the *deployed* 13 GiB cap and the deployment's own sampler, the same
single-stream protocol on `max-num-seqs: 1` against `2` (both
`max-model-len: 131072`, the arms diffed to differ in that key only):

| | 2 slots (until 2026-12-11) | 1 slot (deployed) | 1 vs 2 |
| --- | ---: | ---: | ---: |
| Uncached prefill, 32k-128k sweep | 1,376 tok/s | 1,938 tok/s | +41 % |
| Cold 128k TTFT (prefix cache reset) | 92.93 s | 63.87 s | 0.69x |
| Decode, warm, median of 64k/96k/128k/turn | 124.9 / 130.8 / 122.7 / 129.1 | 139.9 / 131.4 / 136.5 / 146.2 | +11 % median |
| Agent turn, ~11.6k prompt | 129.1 tok/s | 146.2 tok/s | +13 % |

Halving the KV carve (1,851 -> 925 MiB) puts ~1 GiB of weights on the card
(4.68 -> 5.67 GiB VRAM, 3.19 -> 2.19 GiB from the SSD tier), takes the slab
from 1,792 to 2,465 slots and cuts SSD-tier reads over the session from 479 to
206 GiB. The second slot is a cost on every single request, not the price of a
spare: it is only bought back when two requests are actually in flight. Full
rows, ledger and caveats:
[bench](locallama/radiance_qwen4_bench.md#single-stream-one-slot-vs-two-at-the-deployed-13-gib-2026-12-11),
driver `scripts/radiance-bench-1seq.sh`.

**When two streams actually run** (different prompts, 512 tokens each, both
arms at 13 GiB): the pair takes 29.1-29.8 s on 2 x 128k against 35.1-37.7 s
serialized on 1 x 128k, i.e. **1.2-1.3x**, not 2x. Aggregate decode while both
are in flight is 147-207 tok/s against 99-131 for one stream on the same arm
(+48 % to +69 %), while each stream drops to 72-108 tok/s (0.55-0.8x what the
one-slot arm gives it alone). A long turn with a short one arriving is *worse*
on two slots (12.9 s against 9.8 s): the short prompt's prefill takes steps out
of the decoding long stream (154 -> 61 tok/s), where the one-slot arm finishes
the long turn at full rate and then prefills the short one alone. That is the
compaction case. Rows and caveats:
[bench](locallama/radiance_qwen4_bench.md#two-streams-what-the-second-slot-buys-2026-12-11).

**Session resume** (63.5k conversation, a side image session, then the
conversation again, 3 iterations): the one-slot arm restored 63,488 of 63,583
tokens in 0.15-0.26 s against 26 s cold - 3/3 - while the two-slot arm
re-prefilled 3/3 (2,048 reused, 32 s). The cache itself is the 2 GiB host
prefix tier, not the KV pool, so that part is slot-independent; what broke on
two slots is the `checkpoint-slots: 24` recurrent-state ladder, which is also
the same in both configs. What the slot count *does* bound is the live set: a
63.5k session plus a 95k request overflows the 131,072-token pool on one slot
and the resume re-prefils from a 32,768-token checkpoint (13.2 s), where 262k
holds both. See
[bench](locallama/radiance_qwen4_bench.md#session-resume-does-a-side-session-evict-the-prefix-2026-12-11).

**The deployment moved to `max-num-seqs: 1` on 2026-12-11** (`home/radiance.nix`),
on these numbers: for the one-agent-thread workload it serves, 2 x 128k is
12-45 % slower per request and only 1.2-1.3x faster when two different contexts
are in flight at once. The cost is that a second request queues, and that only
one 128k context is live: a finished conversation parks in the host prefix
cache and returns in ~0.2 s, but two *live* 70k sessions no longer fit side by
side. Revert to 2 if that turns out to matter (and see the resume note below on
`checkpoint-slots`).

## Budgets and placement

The service uses 1 x 128k at a 13.5 GiB cap (13 GiB until 2026-12-12); arm C's
2 x 128k and arm D's 3 x 128k ledgers stay in the
[bench](locallama/radiance_qwen4_bench.md#startup-ledger-per-arm) for comparison. The engine's own startup ledger is the source of truth; this is
its shape on this host:

| Item | Value | Why |
| --- | --- | --- |
| `max-num-seqs` | 1 | Sizes the KV carve and the state table: 925 MiB / 131,072 tokens / 1 slot. The deployment serves one agent thread at a time and a second slot costs 12-45 % per request; 2 x 128k (1.81 GiB / 262k tokens) only pays with two different sessions in flight, 3 x 128k was reverted 2026-12-11. |
| `gpu-memory-mib` | 13824 | Cap on total card use, engine + desktop; headroom is 2.40 GiB. Raised 13312 -> 13824 on 2026-12-12: the 1 x 128k carve (925 MiB) is already backed, so the 0.5 GiB lands in the expert slab. Measured: cold prefill 4,276 -> 5,079 tok/s, decode ~152 -> ~196 tok/s, demotions per ladder halved, and `starved_pool` stayed 0 through two full 16k-to-130k ladders (at 13312 the second ladder aborted, 9,402 starved / 7,923 refused). Refusals that remain are `starved_slab`. The 0.5 GiB comes out of the desktop's safety margin. |
| `host-pool-mib` | 12800 | Pinned expert pool plus the 970 MiB token embedding are read over PCIe. Raised from 10752 on 2026-12-12 (funded by the `prefix-cache-mib` 4096 -> 2048 revert, which had zero evictions): at 10.5 GiB the pool could not hold the active expert working set, so the expert mover had no slot to evacuate units into during a large-context loan reclaim and the turn collapsed to a full re-prefill. 12.5 GiB + the ~4 GiB VRAM slab now covers the 16.65 GiB routed-expert set: `starved_pool` 43,995 -> 0, decode ~100-160 -> ~150-204 tok/s. See the mover gotcha below. |
| `weights-disk-tier` | true | Covers the experts the two pools do not hold (4.55-5.18 GiB in the bench arms; the 2 x 64k arm needed 4.0 GiB). |
| `ngram-placement` | disk | 19.07 GiB PLE table stays in the container mapping; RAM is the binding constraint. |
| `kv-cache-dtype` | i4r | Trained 4-bit KV on the 10 QSA layers; i8 at this context would need ~2x the VRAM. |
| `state-cache-dtype` | f32 | f16 is refused by the qwen4exp plugin. |
| `checkpoint-slots` / `checkpoint-interval` | 72 / 2048 | Hybrid recurrent snapshots, 62.53 MiB a slot. Moved to a disk store (`checkpoint-dir`, ~4.4 GiB sparse, O_DIRECT) on 2026-12-12, so the pinned cost is just the ~125 MiB 2-slot staging ring rather than 72 x 62.53 MiB in RAM; geometric-backoff retention caps useful depth per session at ~8-16 slots, so the store never fills. |
| `prefix-cache-mib` | 2048 | Host-RAM tier that parks finished conversations for resume; a full 131k conversation's KV is < 1 GiB at `max-num-seqs: 1`, so 2048 parks it with room to spare. Was 4096 on 2026-12-12, but `prefix_evictions` read 0 even at 4096, so the extra 2 GiB bought no reuse and was reverted to fund the host pool. |
| `num-speculative-tokens` / `draft-window` | 2 / adaptive | The container ships an MTP drafter; 2 was fastest on the R9700. |
| `max-num-batched-tokens` | 4096 | Prefill chunk; the activation arena is ~1.35 GiB at 128k (1.08 GiB at 64k). |
| `thinking-token-budget` | 8192 | Engine default: ends the reasoning block at 8192 tokens and answers, so a client's `max_tokens` is never spent on thinking alone. pi sends its own level-dependent `thinking_budget_tokens` over the top. |

`ttm.pages_limit` is 3,997,239 pages = **15.25 GiB** here, and it is the real
limit on pinned memory (the amdgpu formula would allow more). The pinned host
pool (12.5 GiB) and the embedding (0.97 GiB) must fit under it; checkpoint
snapshots no longer do, since they live in a disk store with only a ~125 MiB
pinned staging ring. Raising `host-pool-mib` is the lever for the expert-mover
collapse (gotcha below), as long as `MemAvailable` covers the extra pin: the
2026-12-12 bump to 12800 was funded by the `prefix-cache-mib` revert and left
~3.9 GiB available. An earlier attempt to raise the pool had failed "out of
memory", before the snapshots moved off pinned RAM.

`gpu-memory-mib` is a cap on *total* card use, not on the engine's own
allocation: the engine derives `gpu-headroom-mib = card - budget` (2.92 GiB at
13 GiB) and subtracts the measured already-held memory (Plasma + code objects)
before splitting. With 4.16 GiB already held, claimable is ~7.2 GiB at 13 GiB: the
2.08 GiB static set leaves ~5.1 GiB elastic, the 925 MiB 1 x 128k carve is
backed at 100 % and the slab gets ~3.6 GiB (measured at 13312: 5.67 GiB of
weights in VRAM, 2,465 slab slots, 2.19 GiB still read from the SSD tier; the
13824 cap adds 0.5 GiB to that elastic share). The budget is explicit rather than
`gpu-headroom-mib` (2.40 GiB at 13.5 GiB) because the headroom form would let the engine claim memory
the desktop is already using. The KV carve is sized from
`max-num-seqs x max-model-len`; once that is backed, more budget only grows the
expert slab, and a larger *context* pool needs a shape change. The 12 GiB
3 x 128k deployment did not have that property: a 4.16 GiB desktop left it at
71 % backing (2.02 GiB / 278k tokens) and a 1.0 GiB slab, which is what the
2026-12-11 revert and the cap raise address.

### Long context

The deployed 1 x 128k config retains 131k tokens: one 128k conversation, with
finished ones parked in the host prefix cache. Cold first-token latency at this
length is a minute or more: 63.9 s for a 127k prompt on the deployed shape,
92.9 s on 2 x 128k, and 155.5 s for C at 10.75 GiB, where the smaller slab
streams ~1 GiB more experts from the SSD. C streams ~1 GiB more experts
from the SSD than A because its KV carve is 1.81 GiB instead of 925 MiB; with
the 13 GiB cap the slab is ~2.6 GiB, against 1.51 GiB for the 3 x 128k arm D at
12 GiB and 0.92 GiB for a same-day C at 10.75 GiB (see the
[bench](locallama/radiance_qwen4_bench.md#arm-d-three-slots-at-12-gib-measured-2026-12-10)).

Decode was probed at 32k, 64k, 96k and 128k context with two streams and 512
tokens each ([details](locallama/radiance_qwen4_bench.md#decode-vs-context-on-2x128k)):

| Context | Stream 1 | Stream 2 | Sum |
| ---: | ---: | ---: | ---: |
| 31,777 | 55.9 tok/s | 60.5 tok/s | 116.4 tok/s |
| 63,554 | 59.9 tok/s | 67.9 tok/s | 127.8 tok/s |
| 95,331 | 64.9 tok/s | 64.3 tok/s | 129.2 tok/s |
| 127,108 | 58.7 tok/s | 58.5 tok/s | 117.2 tok/s |

That is arm C. The deployed arm D, same procedure and same contexts: 126.0 /
141.5 / 131.1 / 129.5 tok/s summed, +8.5 % over a same-day C re-run
([bench](locallama/radiance_qwen4_bench.md#arm-d-three-slots-at-12-gib-measured-2026-12-10)).

Decode does not keep falling with context: QSA attention is sparse and the step
is dominated by expert reads, not the context. The ~56-68 per-stream figure is
a *cold heat engine* figure (fresh server; 5.3 GiB of experts on the SSD); with
the engine warmed from a preceding sweep the same probe summed 118-164 tok/s.
Neither the context sweep nor the short-job batches isolate a context-length
effect from expert residency.

### Live prefill under concurrency

The bench never measured **cold prefill with two streams**: the batch pairs
were warm-cache (the per-request `prompt processing` rows above are
full-prompt/TTFT and inflated by cache hits), and the cold controls are
single-stream. A live arm D session (2026-12-10, 2-3 requests in flight) is the
closest record; `/stats` gives `cached`, `ttft_s` and `prefill_s` per request:

| prompt | cached | uncached | TTFT | prefill | tok/s |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 37,774 | 34,816 | 2,958 | 6.88 s | 6.86 s | 431 |
| 41,286 | 36,864 | 4,422 | 10.64 s | 8.15 s | 543 |
| 27,358 | **0** | 27,358 | 58.93 s | 58.88 s | 464 |
| 27,585 | 26,624 | 961 | 2.18 s | 2.17 s | 444 |

So a live turn prefills at ~430-540 uncached tok/s against the single-stream
bench's 818 (127k) / 1,090 (54k): the step loop is shared with the other
requests (12,277 decode steps against 87 prefill steps, 75 mixed), and a
decoding stream's steps come out of the prefill's. The pi footer reads these
straight from the engine's `timings` object: `p` is `prompt_per_second` for
that request, `X/Ys` is `prompt_ms / ttft_ms` and `Nd Ns` is the decode rate and span of
`predicted_ms`, so the footer shows the compute rate, how much of the wait was
not compute, and how long generation took; see
[packages](packages.md#llm-clis-modulesllm-agentsnix).

The `27,358 / 0 cached` row is a compaction: pi sends a summarisation request
with its own system prompt (`SUMMARIZATION_SYSTEM_PROMPT`, "You are a context
summarization assistant"), so its prompt differs from token 0 and can never
hit the ordinary turn's prefix. Two compactions at once (pi at ~90 % context)
are two full prefills, and one of them always pays the cold rate.

This **is** the deployed shape since 2026-12-11: `max-num-seqs: 1`,
`max-model-len: 131072`, `weights-disk-tier` still on. At the 13 GiB cap that
is a 63.9 s cold 128k first token against 92.9 s for 2 x 128k
([bench](locallama/radiance_qwen4_bench.md#single-stream-one-slot-vs-two-at-the-deployed-13-gib-2026-12-11)).
For two long prompts at once, set `max-num-seqs: 2` (and raise
`checkpoint-slots`, see the resume note above).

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
- **The 2026-12-11 stop was the expert mover, not KV exhaustion.** A single
  cold 82,092-token prompt died on its first 2048-token prefill step:
  `E rank 0: taking the arena back from the expert slab for a 2048-token step:
  pool or table exhausted`, right after `mover: N unit(s) that gave their host
  copy away found no free slot to move to`. The KV pool was the full 2.71 GiB /
  393k tokens (100 % of the 3 x 128k carve); the activation arena (1.28 GiB at
  128k) had been lent to the expert slab while the steps were small, and it
  could not be recalled because the units holding it had given their host
  copies away and had no free host-pool or slab slot. The same signature
  appears 6 times: 2026-12-10 20:59/21:12/21:25 on 2 x 128k and 2026-12-11
  14:22/17:19/19:23 on 3 x 128k, always a 74k-104k prompt at a ~2048-token
  step. The engine's own shutdown summary said `file tier: ... Raise
  --host-pool-mib`; the deployment moved to 2 x 128k at 13 GiB, and then to
  1 x 128k, to give the slab room. An earlier note here blamed accumulated
  KV/prefix tiers; that misread the log. **The host-pool fix was confirmed on
  2026-12-12:** the collapse recurred at 100k+ context on heavy (5-6k reasoning
  token) turns -- `mover: N unit(s) ... found no free slot to move to; the KV
  cache loan stops at X instead of 0`, the deep resume abandoned, `cache 4096`
  and a 50-56 s full re-prefill. At `host-pool-mib: 10752` the pool could not
  hold the active expert working set (16.65 GiB of routed experts), so there
  was no slot to evacuate units into and the loan froze mid-reclaim. Funding
  the pool from the `prefix-cache-mib` 4096 -> 2048 revert (zero evictions at
  4096, so nothing lost) gave `host-pool-mib: 12800`: `starved_pool` 43,995 ->
  0, decode ~100-160 -> ~150-204 tok/s, cold prefill ~3.3k -> ~4.6k tok/s, and
  100k+ turns resume in 0.3-1.2 s instead of collapsing. Net pinned RAM is
  unchanged (~16.5 GiB VmLck). Diagnosis and measurements:
  [prefix-collapse root cause](radiance/prefix-collapse-root-cause.md).
- `--vision-tower-placement ram` can refuse startup. The 852 MiB encoder tower
  is pinned; with the other pinned pools and the 4 GiB `host-headroom-mib` it
  needs ~18.8 GiB of MemAvailable. On 2026-12-11 with LibreWolf open the unit
  crash-looped 177 times (`startup stopped: out of memory`, `... cannot be held
  in host memory ... Use vram`). The check reads `MemAvailable` only, so swap
  does not raise it; free host RAM, move the tower to `vram`, or lower
  `host-headroom-mib` only with swap/zram as the cushion.
- If the engine stops after an in-flight request (`the engine stopped on an
  error and is not serving`), it reloads itself after its drain and a 15 s
  retry, or run `ai r qwen4` to skip the wait.
