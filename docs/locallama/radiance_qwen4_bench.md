# Qwen4-35B-A3B on Radiance: the batching bench

Raw record of the measurements that [docs/radiance.md](../radiance.md) summarises.
Three sequence shapes at one configured VRAM budget, eight fixed summarisation
jobs each, three measured batches per arm plus a discarded warmup and one cold
long-prompt control. The engine is Radiance 2.8.0 (`ac71a05`) built by
`pkgs/radiance.nix`, ROCm 7.2.4, RX 9070 XT `gfx1201`, Ryzen 7 9800X3D, 30 GiB
RAM, no swap.

## Setup

| | |
| --- | --- |
| Container | `davetha/Qwen4-35B-A3B-Radiance-IQ4R-V4`, rev `f661a88`, 39.8 GiB, sha256 `3e7697...f70f5` |
| Model id | `qwen4-35b-a3b-iq4r`, `tp: 1` |
| Common model keys | `gpu-memory-mib: 10752`, `host-pool-mib: 10752`, `placement: expert_tiered`, `kv-cache-dtype: i4r`, `state-cache-dtype: f32`, `ngram-placement: disk`, `weights-disk-tier: true`, `max-num-batched-tokens: 4096`, `prefix-cache-mib: 2048`, `checkpoint-slots: 24`, `checkpoint-interval: 2048`, `num-speculative-tokens: 2`, `draft-window: adaptive`, `temp: 0`, `top-p: 1`, `top-k: 0`, `min-p: 0` |
| Sampler/request | `max_tokens: 800`, `stream: true`, `include_usage: true`, `chat_template_kwargs: {enable_thinking: false}` |
| Arms | A `max-num-seqs: 1` / `max-model-len: 131072`; B `2` / `65536`; C `2` / `131072`; D (added 2026-12-10) `3` / `131072` at `gpu-memory-mib: 12288` |
| Each arm | fresh server start, one warmup batch discarded, batches 1-3 measured, then the control |
| Corpus | Gutenberg #730, ch01-ch08 as markdown: 1,522 / 5,593 / 4,496 / 3,815 / 5,909 / 2,531 / 3,427 / 4,484 tokens (31,777) |
| Host state | Plasma holds ~3.1-3.3 GiB of the 15.92 GiB card; CPU governor `powersave` / `balance_performance`; no build or `nixos-rebuild` during the runs |

The eight jobs are the eight chapters, one request each, with the prompt
`"<chapter>\n\nSummarise this chapter in 3-6 paragraphs of markdown. No preamble, no title: start with the summary."`
Arm A dispatches them sequentially; B and C dispatch pairs 1-2, 3-4, ... and
wait for the pair before the next.

## Results

### Per-arm medians (batches 1-3)

| | A: 1x128k | B: 2x64k | C: 2x128k |
| --- | ---: | ---: | ---: |
| Retained tokens | 131,072 | 131,072 | 262,144 |
| Wall time, 8 jobs | 35.2 s | **27.8 s** | 30.3 s |
| Generated tokens | 4,438-4,490 | 4,666-4,922 | 4,557-4,767 |
| Aggregate (completion tokens / wall) | 126.2 tok/s | **172.2 tok/s** | 155.3 tok/s |
| Per-stream decode | **146.8 tok/s** | 114.2 tok/s | 104.3 tok/s |
| Prompt processing, per-request median | **7,298 tok/s** | 2,841 tok/s | 2,979 tok/s |
| Prompt processing, wall-clock (pair-max) | **6,627 tok/s** | 5,224 tok/s | 4,500 tok/s |
| Median TTFT on the 8 jobs | 700 ms | 1.70 s | 1.29 s |
| Expert hit rate | 0.847 | 0.863 | 0.843 |
| Off-card bytes per generated token | 95.1 MB | **71.9 MB** | 84.9 MB |
| Cold long control | 127,108 tok, 132.5 s | 63,554 tok, 62.6 s | 127,108 tok, **155.5 s** |

Prompt processing is `prompt_tokens / TTFT` from the client, with the prefix
cache warm from batch 1 onward: the engine served 2,048 or 4,096 tokens of most
prompts from cache and only prefilled the remainder, so these are warm-cache
rates, not cold prefill. The wall-clock figure divides the batch's prompt
tokens by the time the server was actually prefilling (sum of TTFTs for
sequential A; sum of per-pair max TTFT for B and C, which is why it is much
higher than their per-stream rates). The **cold** prefill comparison is the
control row: it resets the prefix cache and sends one long prompt, giving
959 tok/s (A, 127k), 1,016 (B, 64k) and 818 (C, 127k). The old
`sum(tokens) / sum(TTFT)` is not throughput: it is a time-weighted mean and,
for B/C, double-counts the two concurrent TTFTs.

### Every measured batch

| Arm | Batch | Wall | Tokens | Aggregate | Hit rate | Off-card B/token | run<= | wait<= | KV carve |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| A | 1 | 35.72 s | 4438 | 124.2 tok/s | 0.848 | 95.1 MB | 1 | 0 | 926 MiB |
| A | 2 | 35.17 s | 4490 | 127.7 tok/s | 0.847 | 95.0 MB | 1 | 0 | 926 MiB |
| A | 3 | 34.95 s | 4438 | 127.0 tok/s | 0.846 | 96.3 MB | 1 | 0 | 926 MiB |
| B | 1 | 27.81 s | 4789 | 172.2 tok/s | 0.863 | 71.9 MB | 2 | 1 | 1049 MiB |
| B | 2 | 27.21 s | 4666 | 171.5 tok/s | 0.860 | 73.2 MB | 2 | 1 | 1049 MiB |
| B | 3 | 28.41 s | 4922 | 173.3 tok/s | 0.865 | 70.1 MB | 2 | 1 | 1049 MiB |
| C | 1 | 30.51 s | 4699 | 154.0 tok/s | 0.843 | 84.9 MB | 2 | 1 | 1852 MiB |
| C | 2 | 29.93 s | 4557 | 152.2 tok/s | 0.846 | 84.0 MB | 2 | 1 | 1852 MiB |
| C | 3 | 30.26 s | 4767 | 157.5 tok/s | 0.840 | 85.2 MB | 2 | 1 | 1852 MiB |

Warmup batches (not included): A 62.4 s / 4,612 tok, B 44.0 s / 4,866 tok,
C 62.3 s / 4,768 tok. `run<=`/`wait<=` are the peaks sampled from `/stats`
every 0.5 s during the batch.

### Engine counters per measured batch

Deltas of the `/stats` counters between the batch's before/after scrapes.
Host to dev, dev to host and expert stream are accumulated per rank; SSD reads
are the engine's SSD-tier reads of the container file (PLE gathers included).

| Arm | Batch | Promotions | Demotions | Host to dev | Dev to host | Expert stream | SSD reads | SSD bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| A | 1 | 13875 | 13875 | 75.4 GB | 2.09 GB | 339.4 GB | 12152 | 5.21 GB |
| A | 2 | 13816 | 13815 | 75.8 GB | 2.17 GB | 344.3 GB | 10168 | 4.36 GB |
| A | 3 | 13857 | 13857 | 75.8 GB | 2.02 GB | 345.1 GB | 10192 | 4.37 GB |
| B | 1 | 9287 | 9288 | 73.7 GB | 1.53 GB | 259.0 GB | 24000 | 10.30 GB |
| B | 2 | 8462 | 8467 | 72.3 GB | 1.38 GB | 257.3 GB | 24076 | 10.33 GB |
| B | 3 | 8649 | 8645 | 72.3 GB | 1.46 GB | 260.7 GB | 25132 | 10.78 GB |
| C | 1 | 9495 | 9496 | 71.7 GB | 0.66 GB | 312.9 GB | 31660 | 13.58 GB |
| C | 2 | 9270 | 9273 | 71.1 GB | 0.55 GB | 298.0 GB | 30916 | 13.27 GB |
| C | 3 | 9567 | 9564 | 68.6 GB | 0.69 GB | 326.7 GB | 23940 | 10.27 GB |

### Startup ledger per arm

| | A | B | C |
| --- | ---: | ---: | ---: |
| Already held (desktop + code objects) | 3.33 GiB | 3.29 GiB | 3.14 GiB |
| Activation arena | 1.35 GiB | 1.08 GiB | 1.35 GiB |
| Claimable after fixed costs | 5.48 GiB | 5.78 GiB | 5.67 GiB |
| Static + expert weights in VRAM | 3.94 GiB | 4.13 GiB | 3.19 GiB |
| Expert slab (base split) | 1.86 GiB | 2.06 GiB | 1.11 GiB |
| KV carve, worst case | 925.56 MiB | 1.02 GiB | 1.81 GiB |
| Weights read from the SSD tier | 4.18 GiB | 3.98 GiB | 4.97 GiB |

All three have the same configured `gpu-memory-mib: 10752`; the split inside
it differs because B's 64k context needs a smaller activation arena and C's
doubled KV/state carve comes out of the expert slab. The desktop's "already
held" also moved by 0.19 GiB across the three starts. Details in
[docs/radiance.md](../radiance.md#startup-ledger).

### Controls

| Arm | Prompt tokens (client text) | Server prompt tokens | TTFT | Prefill tok/s |
| --- | ---: | ---: | ---: | ---: |
| A | 127,108 | 127,156 | 132,480 ms | 959 |
| B | 63,554 | 63,602 | 62,562 ms | 1,016 |
| C | 127,108 | 127,156 | 155,482 ms | 818 |

Each control is one cold request (`max_tokens: 8`, prefix cache reset just
before); TTFT is the first content chunk.

Cold means "no prefix reuse available", not "no cache machinery": the reset is
best-effort - `PrefixCache::clear` skips checkpoints still handed to a live or
just-finished sequence (`handed()`/`reserved()`), which is why the single-stream
54k control below still reported 12,288 cached tokens of 54,186 (23 %). The
127k controls did not record `cached`, and at their 155.5 s/132.5 s a 12k-token
hit would be worth ~10 %, so treat 818/959 tok/s as an upper bound of ~10 % on
that account. Nothing else in a control is cache work: the pure-hit path
(identical prompt, full prefix) first-tokens in 1.1-1.4 s at 127k, flat with
context, so it is block adoption plus the recurrent-state checkpoint restore,
not a KV copy.

## Per-request detail

TTFT and total are client-side, from the first content chunk and the final
usage chunk. `Prompt tok/s` is the full prompt divided by TTFT (warm-cache
caveat above); `Decode tok/s` is completion tokens over (total - TTFT).

#### Arm A

| Batch | Job | Prompt tok | TTFT | Total | Completion tok | Prompt tok/s | Decode tok/s |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 1570 | 975 ms | 4596 ms | 527 | 1610 | 145.5 |
| 1 | 2 | 5641 | 829 ms | 5002 ms | 531 | 6805 | 127.2 |
| 1 | 3 | 4544 | 378 ms | 5056 ms | 729 | 12021 | 155.8 |
| 1 | 4 | 3863 | 840 ms | 4167 ms | 464 | 4599 | 139.5 |
| 1 | 5 | 5957 | 809 ms | 4740 ms | 560 | 7363 | 142.5 |
| 1 | 6 | 2579 | 360 ms | 3381 ms | 456 | 7164 | 150.9 |
| 1 | 7 | 3475 | 646 ms | 4742 ms | 636 | 5379 | 155.3 |
| 1 | 8 | 4532 | 295 ms | 3927 ms | 535 | 15363 | 147.3 |
| 2 | 1 | 1570 | 851 ms | 4456 ms | 527 | 1845 | 146.2 |
| 2 | 2 | 5641 | 780 ms | 5025 ms | 583 | 7232 | 137.3 |
| 2 | 3 | 4544 | 343 ms | 4931 ms | 729 | 13248 | 158.9 |
| 2 | 4 | 3863 | 784 ms | 4136 ms | 464 | 4927 | 138.4 |
| 2 | 5 | 5957 | 773 ms | 4682 ms | 560 | 7706 | 143.3 |
| 2 | 6 | 2579 | 342 ms | 3322 ms | 456 | 7541 | 153.0 |
| 2 | 7 | 3475 | 620 ms | 4692 ms | 636 | 5605 | 156.2 |
| 2 | 8 | 4532 | 273 ms | 3815 ms | 535 | 16601 | 151.0 |
| 3 | 1 | 1570 | 827 ms | 4470 ms | 527 | 1898 | 144.7 |
| 3 | 2 | 5641 | 754 ms | 4841 ms | 531 | 7481 | 129.9 |
| 3 | 3 | 4544 | 342 ms | 4911 ms | 729 | 13286 | 159.6 |
| 3 | 4 | 3863 | 757 ms | 4080 ms | 464 | 5103 | 139.6 |
| 3 | 5 | 5957 | 760 ms | 4671 ms | 560 | 7838 | 143.2 |
| 3 | 6 | 2579 | 334 ms | 3324 ms | 456 | 7722 | 152.5 |
| 3 | 7 | 3475 | 602 ms | 4667 ms | 636 | 5772 | 156.5 |
| 3 | 8 | 4532 | 281 ms | 3872 ms | 535 | 16128 | 149.0 |

#### Arm B

| Batch | Job | Prompt tok | TTFT | Total | Completion tok | Prompt tok/s | Decode tok/s |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 2 | 5641 | 1548 ms | 6786 ms | 559 | 3644 | 106.7 |
| 1 | 1 | 1570 | 757 ms | 6940 ms | 604 | 2074 | 97.7 |
| 1 | 4 | 3863 | 1810 ms | 6688 ms | 540 | 2134 | 110.7 |
| 1 | 3 | 4544 | 1809 ms | 7319 ms | 669 | 2512 | 121.4 |
| 1 | 6 | 2579 | 1867 ms | 6541 ms | 537 | 1381 | 114.9 |
| 1 | 5 | 5957 | 1867 ms | 6853 ms | 581 | 3191 | 116.5 |
| 1 | 8 | 4532 | 783 ms | 5786 ms | 572 | 5788 | 114.3 |
| 1 | 7 | 3475 | 783 ms | 6641 ms | 727 | 4438 | 124.1 |
| 2 | 2 | 5641 | 1537 ms | 6687 ms | 559 | 3670 | 108.5 |
| 2 | 1 | 1570 | 757 ms | 6842 ms | 604 | 2074 | 99.3 |
| 2 | 4 | 3863 | 1825 ms | 7420 ms | 663 | 2117 | 118.5 |
| 2 | 3 | 4544 | 1824 ms | 7684 ms | 679 | 2491 | 115.9 |
| 2 | 6 | 2579 | 1879 ms | 6585 ms | 537 | 1372 | 114.1 |
| 2 | 5 | 5957 | 1879 ms | 6895 ms | 581 | 3170 | 115.8 |
| 2 | 8 | 4532 | 1026 ms | 5319 ms | 490 | 4417 | 114.1 |
| 2 | 7 | 3475 | 650 ms | 5734 ms | 553 | 5346 | 108.8 |
| 3 | 2 | 5641 | 1595 ms | 6828 ms | 559 | 3537 | 106.8 |
| 3 | 1 | 1570 | 795 ms | 6985 ms | 604 | 1975 | 97.6 |
| 3 | 4 | 3863 | 1921 ms | 7508 ms | 663 | 2011 | 118.7 |
| 3 | 3 | 4544 | 1921 ms | 7775 ms | 679 | 2365 | 116.0 |
| 3 | 6 | 2579 | 1848 ms | 6587 ms | 537 | 1396 | 113.3 |
| 3 | 5 | 5957 | 1848 ms | 6897 ms | 581 | 3224 | 115.1 |
| 3 | 8 | 4532 | 824 ms | 5840 ms | 572 | 5500 | 114.0 |
| 3 | 7 | 3475 | 824 ms | 6695 ms | 727 | 4217 | 123.8 |

#### Arm C

| Batch | Job | Prompt tok | TTFT | Total | Completion tok | Prompt tok/s | Decode tok/s |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 1570 | 1043 ms | 6880 ms | 507 | 1505 | 86.9 |
| 1 | 2 | 5641 | 2089 ms | 7952 ms | 607 | 2700 | 103.5 |
| 1 | 3 | 4544 | 2321 ms | 7075 ms | 477 | 1958 | 100.3 |
| 1 | 4 | 3863 | 2320 ms | 7686 ms | 592 | 1665 | 110.3 |
| 1 | 6 | 2579 | 548 ms | 6399 ms | 514 | 4706 | 87.8 |
| 1 | 5 | 5957 | 1631 ms | 7057 ms | 639 | 3652 | 117.8 |
| 1 | 8 | 4532 | 465 ms | 7476 ms | 649 | 9746 | 92.6 |
| 1 | 7 | 3475 | 1469 ms | 7755 ms | 714 | 2366 | 113.6 |
| 2 | 1 | 1570 | 1064 ms | 6771 ms | 507 | 1476 | 88.8 |
| 2 | 2 | 5641 | 2196 ms | 7830 ms | 607 | 2569 | 107.7 |
| 2 | 3 | 4544 | 2328 ms | 7182 ms | 510 | 1952 | 105.1 |
| 2 | 4 | 3863 | 2327 ms | 7885 ms | 640 | 1660 | 115.1 |
| 2 | 6 | 2579 | 564 ms | 6424 ms | 514 | 4573 | 87.7 |
| 2 | 5 | 5957 | 1680 ms | 7078 ms | 639 | 3546 | 118.4 |
| 2 | 8 | 4532 | 1067 ms | 5020 ms | 402 | 4247 | 101.7 |
| 2 | 7 | 3475 | 1067 ms | 7081 ms | 738 | 3257 | 122.7 |
| 3 | 1 | 1570 | 1110 ms | 6810 ms | 507 | 1414 | 88.9 |
| 3 | 2 | 5641 | 2272 ms | 7865 ms | 607 | 2483 | 108.5 |
| 3 | 3 | 4544 | 537 ms | 7282 ms | 607 | 8462 | 90.0 |
| 3 | 4 | 3863 | 1713 ms | 8213 ms | 753 | 2255 | 115.8 |
| 3 | 6 | 2579 | 535 ms | 6433 ms | 514 | 4821 | 87.1 |
| 3 | 5 | 5957 | 1642 ms | 7090 ms | 639 | 3628 | 117.3 |
| 3 | 8 | 4532 | 1033 ms | 5007 ms | 402 | 4387 | 101.2 |
| 3 | 7 | 3475 | 1034 ms | 7039 ms | 738 | 3361 | 122.9 |


## Decode vs context on 2x128k

The 2x128k shape (then the deployment) was probed separately: two concurrent
streams at contexts of roughly 32k, 64k, 96k and 128k, each stream generating
512 tokens after the prompt. Measured 2026-12-10 on the same host and config.

**Method.** A fresh server per context (the engine was stopped and restarted
between them), so the heat engine starts cold each time. For each context: one
warmup pair of 16-token completions (cold prefill at that length; it publishes
the prompt in the prefix cache and makes its routed experts resident), then the
measured pair runs against the warm prefix cache and warms experts. TTFT is the
prefix-cache restore, not prefill. Per-stream decode is completion tokens over
(total - TTFT); the sum is what the server delivers while both streams decode.

| Context (prompt tokens) | TTFT (warm cache) | Stream 1 decode | Stream 2 decode | Sum |
| ---: | ---: | ---: | ---: | ---: |
| 31,777 | 1.6 / 3.3 s | 55.9 tok/s | 60.5 tok/s | 116.4 tok/s |
| 63,554 | 0.8 / 1.7 s | 59.9 tok/s | 67.9 tok/s | 127.8 tok/s |
| 95,331 | 2.7 / 2.7 s | 64.9 tok/s | 64.3 tok/s | 129.2 tok/s |
| 127,108 | 1.4 / 1.4 s | 58.7 tok/s | 58.5 tok/s | 117.2 tok/s |

Raw rows: `decode-warm-512.tsv` (`context, stream, arm, batch, idx, ttft_ms,
total_ms, prompt_tokens, completion_tokens, prompt_tps, decode_tps`).

**What it says.**

- Decode does **not** keep falling as context grows from 32k to 128k; the sum is
  116-129 tok/s with no trend. QSA attention is sparse, so the attention read
  per step grows slowly, and the step is dominated by the routed experts.
- Per-stream is ~56-68 tok/s here, against ~114 tok/s in arm C's short-job
  batches at ~4k context. That gap is **not** the context length: it is the
  cold heat engine. A fresh server has not learned which experts this
  conversation's replies route to, and 5.34 GiB of experts live on the SSD;
  the background adaptation over 512 tokens is averaged in. When the same
  128-token probe ran after the preceding sweep had warmed the engine, the sums
  were 118 / 151 / 147 / 164 tok/s at the same contexts — higher, and still
  flat with context.
- The first-touch (cold-prefill) 128-token pass, before that, gave much lower
  and noisy per-stream numbers (sums 69 / 136 / 92 / 105) because each decode
  paid for its context's expert misses; it measures first-touch, not decode
  throughput, and is not used.

**Operational finding.** In an earlier accumulated run (32k first, then 64k
without a server restart) the 64k warmup pair failed with
`kv_exhausted` ("the step loop failed with pool or table exhausted") and the
engine stopped the model; restarting the engine cleared it. The later
2026-12-11 journal shows the fatal line comes from the activation arena that
was lent to the expert slab and could not be recalled (`mover: ... no free slot
to move to`), not from KV tokens, and it recurs on 3 x 128k too; see
[gotchas](../radiance.md#gotchas). It is a real risk for long agent sessions;
restart `radiance-qwen4` if a request fails this way.

## Arm D: three slots at 12 GiB, measured 2026-12-10

A question the A/B/C runs left open: `max-num-seqs` sizes the KV carve **and**
the per-sequence state table at startup, so a third slot is paid whether or not
a third request ever arrives. Is the 2x128k shape slower with three
slots configured but only two in use, and does the extra VRAM buy anything?

**Config.** Arm D is arm C with exactly two keys changed: `gpu-memory-mib:
12288` (12 GiB) and `max-num-seqs: 3`. Everything else - `max-model-len:
131072`, KV dtype, prefix cache, checkpoints, sampler - is identical.

**VRAM ledger.** `gpu-memory-mib` budgets *total* card use, not the engine's
own allocation: the engine derives `gpu-headroom-mib = card - budget` and
subtracts the measured `already held` (Plasma + code objects) before splitting.
12 GiB with the desktop at 3.36 GiB therefore gives the engine 8.6 GiB of pools
and leaves 3.92 GiB unclaimed; 10.75 GiB gives it 7.2 GiB and leaves 5.42 GiB.

| | C: 2 seqs, 10.75 GiB | D: 3 seqs, 12 GiB |
| --- | ---: | ---: |
| Already held (desktop + code objects) | 3.33 GiB | 3.36 GiB |
| Derived `--gpu-headroom-mib` (left unclaimed) | 5.42 GiB | 3.92 GiB |
| Claimable after fixed costs | 5.48 GiB | 6.95 GiB |
| Static weights | 2.08 GiB | 2.08 GiB |
| Elastic | 3.40 GiB | 4.87 GiB |
| Expert slab | 941.99 MiB | 1.51 GiB |
| KV cache | 1.81 GiB (2 x 131,072 tokens) | 2.71 GiB (393,272 tokens) |
| Prefill staging | 696.09 MiB | 667.98 MiB |
| Weights read from the SSD tier | 5.18 GiB | 4.55 GiB |

The third slot's ~926 MiB of KV/state comes out of the slab, and the +1.5 GiB
of budget puts back twice that: the slab still grows 0.6 GiB and SSD-streamed
weights fall 0.63 GiB. The KV report states the ceiling plainly: the pool
"backs 100% of the worst case (3 sequences all at 131072 tokens)" - more VRAM
would be unusable at this `max-model-len`.

**Two streams, fresh server per context** (the procedure of the 2x128k probe
above: warmup pair at 16 tokens, then a measured pair at 512 tokens):

| Context | C, recorded | C, today | D, today | D vs C today |
| ---: | ---: | ---: | ---: | ---: |
| 31,777 | 116.4 tok/s | 118.2 | 126.0 | +6.6 % |
| 63,554 | 127.8 | 123.1 | 141.5 | +15.0 % |
| 95,331 | 129.2 | 129.1 | 131.1 | +1.5 % |
| 127,108 | 117.2 | 116.4 | 129.5 | +11.3 % |
| mean | 122.7 | 121.7 | 132.0 | +8.5 % |

"Recorded" is the earlier run in this file. The same-shape control was re-run
today because the desktop's footprint moves the split (C's slab is 0.92 GiB
today against 1.11 GiB in the recorded ledger); it reproduced the recorded
numbers within 4 % at every context. TTFT was unchanged within noise (D
2.8/1.4, 0.7/1.5, 1.6/3.2, 1.1/1.1 s; C 1.6/3.2, 1.9/0.9, 2.7/2.7, 1.4/1.4).

**Accumulated: one server for all four contexts** (32k, then 64k, then 96k,
then 128k without a restart - the sequence that failed once before):

| Context | C | D | D vs C |
| ---: | ---: | ---: | ---: |
| 31,777 | 128.3 tok/s | 128.5 | +0.2 % |
| 63,554 | 183.4 | 189.2 | +3.2 % |
| 95,331 | 187.3 | 193.9 | +3.5 % |
| 127,108 | 172.0 | 205.0 | +19.2 % |
| mean | 167.8 | 179.2 | +6.8 % |

**What it says.**

- Three slots at 12 GiB with only two in use is **not slower**: +8.5 % on the
  per-context sweep and +6.8 % accumulated, the same direction at every
  context. The mechanism is the slab - 1.51 vs 0.94 GiB resident, 0.63 GiB less
  streamed from the SSD. An empty third slot costs nothing at runtime: no
  preemption, no contention, and two streams do exactly the same work.
- It is slower than *the same 12 GiB with two slots*, which would put the whole
  +1.5 GiB into the slab (~2.6 GiB). That is the price of the spare slot, and
  it is still a net gain over the deployed config.
- The historical `kv_exhausted` did **not** reproduce on either arm: all four
  contexts in one process ran clean, 0 preemptions, no failed request in either
  log. The earlier failure therefore needs a rarer accumulation than this
  sequence produces; this run neither reproduces it nor can claim that three
  slots prevent it. What the third slot changes structurally is that the paged
  pool holds 393,272 tokens (3 full sessions) and the state table 3 slots
  instead of 2, at the same `max-model-len`.
- Caveats: one sample per context; the accumulated run's absolute numbers are
  dominated by heat-engine state and are comparable only within this pair; the
  container was in the page cache (model load 4 s, startup 3-5 s), so
  `weights-from-disk` is optimistic against a cold boot; nothing else held the
  card, the NVMe or the CPU.

**Deployed 2026-12-10, reverted 2026-12-11.** `home/radiance.nix` ran arm D:
`gpu-memory-mib: 12288` and `max-num-seqs: 3`, everything else as C. Arm D is
not written by `radiance-bench configs` (which only writes a/b/c); `d.yaml` in
the bench directory is `c.yaml` with those two keys changed, and `radiance
--config d.yaml --check` passes. It was replaced on 2026-12-11 by 2 x 128k at a
13 GiB cap: the third slot's KV/state came out of the expert slab, and on a
heavy desktop the 12 GiB cap backed only 71 % of the 3 x 128k carve, which
starved the expert mover (see [radiance.md#gotchas](../radiance.md#gotchas)).

## Single stream: one slot vs two, at the deployed 13 GiB (2026-12-11)

The arms above price *concurrency*. The deployed workload is one agent thread
at a time, so this run asks the other question: what does the second slot cost
a **single** stream? Both arms are `home/radiance.nix` verbatim -
`gpu-memory-mib: 13312`, `max-num-seqs` 2 (arm **c**, deployed) vs 1 (arm
**a**), `max-model-len: 131072` in both - so the cap is the deployed one, not
10.75 GiB, and the sampler is the deployed one (the card's sampled set,
`temp 1.0` / `top-p 0.95` / `top-k 20`), not the bench's greedy `temp: 0`. The arms were diffed
and `radiance --check`ed: `max-num-seqs` is the only differing key. Driven by
[`radiance-bench-1seq.sh`](../../scripts/radiance-bench-1seq.sh).

Protocol, one long-lived server per arm: ~11.6k-token warmup (16 tokens); the
accumulated sweep 32k -> 64k -> 96k -> 128k, where each prompt is the previous
one plus whole chapters, so the prefix cache serves the shared start (512
tokens out each); the 64k point once more; an agent-shaped turn (11.6k prompt,
756 asked, 592-636 produced); then, last, a cold 128k first token with the
prefix cache reset (8 tokens out). One stream in flight throughout, thinking
off per request.

| arm | label | prompt tok | cached | out tok | TTFT | tg tok/s | uncached pp tok/s |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| c | warmup | 11,659 | 0 | 16 | 8.98 s | 57.1 | 1,299 |
| c | sweep 32k | 31,825 | 10,240 | 512 | 15.61 s | 99.0 | 1,383 |
| c | sweep 64k | 63,602 | 30,720 | 512 | 24.35 s | 124.9 | 1,351 |
| c | sweep 96k | 95,379 | 2,048 | 512 | 68.17 s | 130.8 | 1,369 |
| c | sweep 128k | 127,156 | 2,048 | 512 | 90.16 s | 122.7 | 1,388 |
| c | sweep 64k, again | 63,602 | 32,768 | 512 | 22.53 s | 135.3 | 1,369 |
| c | agent turn | 11,659 | 2,048 | 592 | 6.51 s | 129.1 | 1,476 |
| c | cold 128k | 127,156 | 0 | 8 | **92.93 s** | - | 1,368 |
| a | warmup | 11,659 | 0 | 16 | 6.19 s | 69.0 | 1,884 |
| a | sweep 32k | 31,825 | 10,240 | 512 | 11.03 s | 133.3 | 1,958 |
| a | sweep 64k | 63,602 | 30,720 | 486 | 16.96 s | 139.9 | 1,939 |
| a | sweep 96k | 95,379 | 63,488 | 493 | 16.47 s | 131.4 | 1,937 |
| a | sweep 128k | 127,156 | 94,208 | 512 | 17.30 s | 136.5 | 1,905 |
| a | sweep 64k, again | 63,602 | 2,048 | 512 | 32.13 s | 134.0 | 1,916 |
| a | agent turn | 11,659 | 2,048 | 636 | 4.70 s | 146.2 | 2,044 |
| a | cold 128k | 127,156 | 0 | 8 | **63.87 s** | - | 1,991 |

| | 2 slots (c) | 1 slot (a) | a vs c |
| --- | ---: | ---: | ---: |
| Uncached prefill (median of the six warm rows: sweep, 64k repeat, turn) | 1,376 tok/s | 1,938 tok/s | **+41 %** |
| Cold 128k first token (prefix cache reset, `cached 0` in both) | 92.93 s | 63.87 s | **0.69x**, 1.45x faster |
| Cold 128k prefill rate | 1,368 tok/s | 1,991 tok/s | +45.5 % |
| Decode at 64k | 124.9 tok/s | 139.9 tok/s | +12 % |
| Decode at 96k | 130.8 | 131.4 | +0.5 % |
| Decode at 128k | 122.7 | 136.5 | +11 % |
| Decode at 64k, second sample | 135.3 | 134.0 | -1 % |
| Agent turn, ~11.6k prompt | 129.1 | 146.2 | +13 % |
| Decode at 32k (cold heat engine, first sweep point) | 99.0 | 133.3 | +35 % |

Median of the five warm decode pairs: **+11 %**. The 32k row is not steady
state - both arms had only a 16-token warmup before it - but it shows the
shape of the difference: the one-slot engine is *warm* at 32k already, the
two-slot engine is still filling its smaller slab.

### Why: the second slot's KV carve comes out of the expert slab

| | c: 2 x 128k | a: 1 x 128k |
| --- | ---: | ---: |
| KV carve | 1,851 MiB | 925 MiB |
| Activation arena | 1.94 GiB | 1.90 GiB |
| Claimable after fixed costs | 7.29 GiB | 7.29 GiB |
| Expert slab slots | 1,792 | 2,465 (+37.6 %) |
| Weights in VRAM | 4.68 GiB | 5.67 GiB (+0.99) |
| Weights in the pinned host pool | 11.50 GiB | 11.50 GiB |
| Weights on the container/SSD tier | 3.19 GiB | 2.19 GiB (-1.00) |
| Device allocations, total | 6.83 GiB | 7.73 GiB |
| Expert hit rate over the session | 0.585 | 0.658 |
| SSD-tier bytes read over the session | 479 GiB | 206 GiB (-56 %) |

Same 13 GiB, same desktop hold (~3.96 GiB "already held"), same 3,176-ish
generated and 532k prompted tokens: halving the KV carve is worth ~1 GiB of
VRAM weights, +38 % of slab slots, and 2.3x fewer reads from the SSD tier -
which is what the prefill and decode rows above are.

### Reading it

- **For one stream at a time, the second slot is pure cost**: +41 % prefill,
  1.45x cold-128k TTFT, +11 % decode, and it is paid in every request. The
  earlier A-vs-C statement ("1 x 128k is the fastest way to serve a single
  long prompt") holds at the deployed cap too, and by more than the 10.75 GiB
  bench showed, because the 13 GiB cap is what makes the slab difference
  visible.
- The price is exactly what the row "retained tokens" was bought for: with
  `max-num-seqs: 1` a second in-flight request waits (`waiting`), so two agent
  threads, or an agent turn overlapping a compaction, serialize. That case is
  the [next section](#two-streams-what-the-second-slot-buys-2026-12-11).
- The prefix-cache column is **not** comparable across arms: `cached` at 96k is
  2,048 in c and 63,488 in a, and the 64k repeat flips the other way
  (32,768 in c, 2,048 in a). Retention runs against a paged pool that is 262k
  tokens in c and 131k in a, so the two arms evict different checkpoints; read
  the sweep TTFTs as descriptive and use the uncached `pp` column and the
  cold control (0 cached in both) for the comparison.

### Caveats

- One sample per point except the 64k repeat (that pair brackets the warm-decode
  spread at -1 % / +12 % around the median, i.e. the +/-10 % the earlier arms
  showed too).
- Arm order: c ran first, a second. Both reached `/health` in 5 s, so the
  container was in the page cache for both and the SSD-tier difference is the
  engine's own tiering, not a cache warm-up asymmetry; a cold-boot run would
  move the absolute numbers down on both arms.
- Sampled decoding (`temp 1.0`, `top-k 20`) is the deployment, so generated
  token counts differ between arms (64k: 512 vs 486); `tg` is per generated
  token and unaffected in kind.
- The desktop held ~3.96 GiB throughout, as in the arms above; nothing else
  used the card, the NVMe or the CPU during the runs.

Reproduce with `radiance-bench-1seq bench` (script in `scripts/`; it writes
`configs`, `stream c`, `stream a` and the table into
`~/.local/share/radiance-bench/1seq/`). This run's raw data - both logs with
the full startup ledgers, the per-request TSVs and the `/stats` scrapes - is in
`~/temp/qwen4-1seq/` (`bench.log`, `c.*`, `a.*`); the two-stream follow-up is
in `~/temp/radiance-bench/1seq/` (`pair3.log`, `pair-<arm>.tsv`,
`pair-agg-<arm>.tsv`, `pair-<arm>-<ctx>.stats`).

### Two streams: what the second slot buys (2026-12-11)

Same two servers, same 13 GiB, deployed sampler. Each context runs **two
streams at once** (512 tokens each): the accumulated prompt for stream a and
the *same chapters in reverse order* for stream b, so the two prompts tokenize
to the same length but share no prefix and neither can hit the other's cache.
Then a mixed case: a 128k prompt (512 tokens) already decoding when an 11.6k
prompt (256 tokens) arrives 1 s later. One sample per point.

| | 2 slots (c) | | | 1 slot (a) | | |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| context | per-stream tg | sum tg | wall, both | per-stream tg | sum tg | wall, both |
| 31,825 | 71.8 + 74.8 | 146.6 | **29.08 s** | 120.1 + 135.9 (queued) | 256.0* | 36.00 s |
| 63,602 | 99.3 + 91.8 | 191.1 | **28.08 s** | 141.1 + 142.0 | 283.1* | 35.09 s |
| 95,379 | 108.4 + 95.6 | 204.0 | **28.10 s** | 121.4 + 129.0 | 250.4* | 35.23 s |
| 127,156 | 107.1 + 99.6 | 206.7 | **29.80 s** | 144.0 + 141.8 | 285.8* | 37.66 s |
| mixed: 128k + 11.6k | 61.0 + 122.0 | 183.0 | 12.91 s | 154.2 + 134.9 | 289.1* | **9.81 s** |

`*` on the one-slot arm the two rates are consecutive, not simultaneous: the
second request waits (`running` peak 1, `waiting` peak 1), so its sum is a
trickle, not a throughput. Wall is the honest column and includes prefill in
both arms. Generated tokens differ slightly (some streams stopped early:
931/975 at 32k, 897/846 at 64k, 1,024/800 at 96k) because decoding is sampled.

- **Two different conversations: the second slot pays, 1.2-1.3x** on wall time
  (29.1-29.8 s against 35.1-37.7 s for the same pair). Aggregate decode while
  both are in flight is **147-207 tok/s against 99-131 for one stream on the
  same arm** (+48 % to +69 %), but only **1.0-1.5x the 136-146 tok/s that the
  one-slot arm runs a single stream at** - the card is shared, not doubled.
- **Per stream it is a halving**: 72-108 tok/s with two in flight against
  120-146 alone - 0.55-0.8x of what the one-slot arm gives it. Two streams
  also split the prefill, so TTFT is 22-25 s where the one-slot arm prefills
  alone in 14-15 s.
- **The mixed long + short case is better on one slot** (9.81 s against
  12.91 s): on two slots the short prompt's prefill takes steps out of the
  still-decoding 128k stream and drops it from 154 to 61 tok/s, while on one
  slot the long turn finishes at full rate and the short one then prefills
  alone (its TTFT is 6.9 s against 9.8 s on the two-slot arm). An agent that
  compacts while another turn decodes is this case.

So the deployment's 2 x 128k earns its cost only when two *different* contexts
must be served at once, and then it buys ~1.25x wall, not 2x. For one context
at a time the same slot costs 12-45 % on every request ([above](#single-stream-one-slot-vs-two-at-the-deployed-13-gib-2026-12-11));
for one long plus one short the one-slot arm wins outright.

Caveats: one sample per point, sampled decoding so output lengths differ; the
prefix cache held 0 tokens at 32k and 30k-94k from 64k up in *both* arms (the
sweep prompts from the single-stream run), so prefill is not cold; the second
stream starts in the same step window, which is why its TTFT matches the
first's to the millisecond on the two-slot arm.

Driver: `radiance-bench-1seq pair c` / `pair a`; raw rows, per-point `/stats`
peaks and both logs in `~/temp/radiance-bench/1seq/` (`pair3.log`,
`pair-<arm>.tsv`, `pair-agg-<arm>.tsv`). The same prompts-pair run (both
streams on the *same* prompt, i.e. two sessions sharing a prefix) is archived
beside it as `pair-c-sameprompt.tsv`; there the second stream on the one-slot
arm reuses the first one's prefix, so its wall time flatters serialization.

### Session resume: does a side session evict the prefix? (2026-12-11)

The workload behind the whole page: a pi session grows to ~63.5k, the user
switches to a new session that reads an image and answers, then comes back. Do
the 63.5k tokens have to be prefilled again? Probe per arm, three iterations,
prefix cache reset before each: the 63.5k conversation cold, a 496-token image
question, the same conversation again. A real resume appends a turn; the
prefix being reused is the same, so the identical prompt measures it.

| arm | iteration | cold turn | side session | resume: cached / re-prefill | resume TTFT |
| --- | ---: | ---: | ---: | ---: | ---: |
| a (1 slot) | 1 | 25.82 s | 0.86 s | 63,488 / 95 | **0.26 s** |
| a (1 slot) | 2 | 25.87 s | 0.69 s | 63,488 / 95 | **0.17 s** |
| a (1 slot) | 3 | 26.65 s | 0.63 s | 63,488 / 95 | **0.15 s** |
| c (2 slots) | 1 | 40.00 s | 1.13 s | 2,048 / 61,535 | 32.17 s |
| c (2 slots) | 2 | 33.18 s | 1.12 s | 2,048 / 61,535 | 32.06 s |
| c (2 slots) | 3 | 33.28 s | 1.11 s | 2,048 / 61,535 | 32.17 s |

**On one slot the answer is yes, 3/3** - 63,488 of 63,583 prompt tokens
restored, 0.15-0.26 s against 26 s cold. On the two-slot arm the same
conversation re-prefilled 3/3. Three things explain it, and none of them is the
KV carve:

- **The cache is the host prefix tier, not the KV pool.** After every turn the
  finished conversation's KV is copied out of VRAM (`kv_dropped.vram_to_host`
  `reserve` grows by ~63.5k tokens per turn, `kv_tokens_cached` returns to 0),
  so both arms keep their cache in `prefix-cache-mib: 2048` MiB of pinned host
  RAM. That is ~4 conversations of this size at i4r (~470 MiB each), with
  `prefix-cache-ttl: 3600` before an unused entry is dropped.
- **What broke on two slots is the recurrent-state ladder, not the KV.**
  `linear_cached_tokens` - how far a usable state snapshot reaches - stayed at
  2,048 / 4,096 / 6,144 (one block per iteration) with
  `hit_cuts.resumed_below` growing ~2,608 tokens each time, so the restore had
  to start below the cached prefix and discard it. The one-slot arm kept
  `linear_cached_tokens` at 63,488 with `hit_cut_tokens` of 16-48 (block
  alignment only). The state store is the same `checkpoint-slots: 24` in both
  configs, so this is not a size trade; it is consistent with the side request
  taking the second sequence's state slot and the older ladder not surviving it
  - inferred from the counters, not read from the engine's source.
- **What the slot count does bound is the live set.** In the first pass (same
  servers, one iteration each) a 95k request followed the 63.5k session: on one
  slot 63,583 + 95,360 exceeds the 131,072-token pool, the resume fell back to
  a 32,768-token checkpoint and re-prefilled ~30k (**13.2 s**), while the
  two-slot arm's 262,288-token pool held both and the resume was whole again
  (63,488, 0.32 s).

So: a 70k pi session plus a small side session is nowhere near the one-slot
pool's 131,072 tokens, and in this test the one-slot arm was also the arm that
kept the state ladder. The failure mode to expect is the *live set* exceeding
`max-num-seqs x max-model-len`, which costs a re-prefill from the nearest
retained state checkpoint (2,048-token granularity) - and, at least once in
this run, the ladder going before the pool did.

**The store was never full, so more slots would not be the fix.** In every
iteration of both arms `ckpt_refused: 0` and both `store_full` counters
(`ckpt_evictions.store_full`, `snapshots_dropped.store_full`) stayed 0: every
dropped snapshot was `retention`, i.e. the `checkpoint-policy:
geometric-backoff` policy discarding it by choice. A 24-slot store already
holds roughly four geometric ladders (~6 rungs each for a 63.5k session), and
the two-slot arm ended each iteration with one usable rung (the 1-slot arm with
a full 63,488). Doubling the slots would not change the shape either: with a
doubling ladder the worst case is bounded by the space between rungs - up to
half the context re-prefilled - not by how many sessions fit. Depth knobs that
spend the same 62.53 MiB a slot differently are `checkpoint-dtype: bf16`
(halves a slot), `checkpoint-dir:` (sparse file, a 2-slot pinned ring, NVMe on
restore) and `checkpoint-policy: keep-all` with slots sized for a dense ladder
(31 for 63.5k, 64 for 128k).

Caveats: three iterations per arm, one side-session shape (499 prompt tokens,
one image); `checkpoint-slots` was 24 and `prefix-cache-mib` 2048 throughout
(the deployment's values); the image turn cost 0.63-1.13 s TTFT including
vision encode.

Driver: `radiance-bench-resume a` / `... c` (script reads the same arms as
`radiance-bench-1seq configs`; `IMG=` picks the side image). Raw rows and the
per-iteration `/stats` (the counters quoted above) are in
`~/temp/radiance-bench/1seq/` as `resume-3iter-<arm>.tsv`,
`resume3.log` and `<arm>-i*-R3.stats.json`.

## Deployed config, 16k steps to the cap (2026-12-12)

The 2026-12-11 runs priced *shapes* (1 vs 2 slots, batches). This one measures
the deployment as it now stands - one 128k slot, 13 GiB, the raised 12.5 GiB
host pool and the 72-slot disk checkpoint store - and answers a simpler
question: at 16k context steps, what do prefill, decode and total time cost?
The client attaches to the running service; nothing is reconfigured, so the
numbers are the deployed config rather than a reconstruction. Live unit was
`dw9dgj1qajp497zmn2d54wqwdzy00xb6-radiance-qwen4.yaml` (`max-num-seqs: 1`,
`host-pool-mib: 12800`, `prefix-cache-mib: 2048`, `checkpoint-slots: 72`).

Protocol: Oliver Twist (Gutenberg #730) cut at paragraph granularity and cycled
to each target, 16k to 130k in eight points; 16-token warmup at 16k on the cold
engine; then, per point and in this order, a **normal** request (no reset, so
the prefix cache holds the previous point - the growing session a real agent
has) and a **cold** request (prefix cache reset first, `cached 0`, pure
prefill). 512 tokens out, thinking off. The card cap was **13312**
throughout; `gpu-memory-mib` was raised to 13824 after this run, so these
numbers describe the 13 GiB cap. Two reps; the second aborted at the
114688 normal point (see [the abort](#the-second-rep-aborted-at-114688-normal)).
Prefill and decode are the engine's own `timings`
(`prompt_n`/`prompt_ms`, `predicted_per_second`); `wall` is the client clock,
which here includes the sandbox's forwarded port.

### normal (resume from the prefix cache)

| target (tok) | rep | prompt tok | cached | prefill tok | prefill s | prefill tok/s | decode tok/s | total s | wall s | draft accept |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 16384 | 1 | 16420 | 16384 | 36 | 0.10 | 367.6 | 142.9 | 3.68 | 3.68 | 46.6 % |
| 32768 | 1 | 32799 | 16384 | 16415 | 3.84 | 4277.4 | 167.7 | 5.97 | 5.97 | 61.2 % |
| 49152 | 1 | 49159 | 30720 | 18439 | 4.27 | 4319.4 | 157.5 | 7.52 | 7.53 | 50.8 % |
| 65536 | 1 | 64793 | 4096 | 60697 | 13.88 | 4373.5 | 153.2 | 17.23 | 17.24 | 51.4 % |
| 81920 | 1 | 81874 | 63488 | 18386 | 4.27 | 4309.6 | 156.3 | 7.55 | 7.56 | 52.6 % |
| 98304 | 1 | 98310 | 4096 | 94214 | 21.58 | 4365.8 | 152.1 | 24.96 | 24.98 | 54.1 % |
| 114688 | 1 | 114706 | 4096 | 110610 | 25.51 | 4335.8 | 152.9 | 28.87 | 28.89 | 56.5 % |
| 130000 | 1 | 130039 | 112640 | 17399 | 4.30 | 4051.0 | 153.2 | 7.48 | 7.50 | 54.1 % |
| 16384 | 2 | 16420 | 16384 | 36 | 0.10 | 371.4 | 151.7 | 2.38 | 2.39 | 51.2 % |
| 32768 | 2 | 32799 | 16384 | 16415 | 3.81 | 4306.4 | 156.0 | 6.23 | 6.23 | 47.4 % |
| 49152 | 2 | 49159 | 30720 | 18439 | 4.28 | 4311.7 | 157.6 | 7.52 | 7.53 | 47.1 % |
| 65536 | 2 | 64793 | 4096 | 60697 | 13.90 | 4367.3 | 141.2 | 14.90 | 14.91 | 51.4 % |
| 81920 | 2 | 81874 | 4096 | 77778 | 17.67 | 4401.6 | 147.2 | 21.15 | 21.16 | 48.5 % |
| 98304 | 2 | 98310 | 79872 | 18438 | 4.32 | 4269.9 | 162.0 | 7.48 | 7.50 | 53.9 % |

### cold (prefix cache reset, pure prefill)

| target (tok) | rep | cold prefill tok | out tok | prefill s | prefill tok/s | decode s | decode tok/s | total s | draft acc |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 16384 | 1 | 16420 | 482 | 3.83 | 4283 | 3.07 | 157 | 6.90 | 49 % |
| 32768 | 1 | 32799 | 398 | 7.48 | 4385 | 2.46 | 162 | 9.94 | 54 % |
| 49152 | 1 | 49159 | 512 | 11.20 | 4390 | 3.17 | 161 | 14.36 | 54 % |
| 65536 | 1 | 64793 | 512 | 14.73 | 4399 | 3.35 | 153 | 18.08 | 51 % |
| 81920 | 1 | 81874 | 512 | 18.70 | 4379 | 3.40 | 150 | 22.10 | 51 % |
| 98304 | 1 | 98310 | 512 | 22.54 | 4361 | 3.36 | 152 | 25.91 | 54 % |
| 114688 | 1 | 114706 | 512 | 26.72 | 4293 | 3.57 | 143 | 30.29 | 49 % |
| 130000 | 1 | 130039 | 512 | 30.41 | 4276 | 3.43 | 149 | 33.84 | 55 % |
| 16384 | 2 | 16420 | 464 | 3.79 | 4329 | 2.92 | 158 | 6.72 | 49 % |
| 32768 | 2 | 32799 | 512 | 7.45 | 4402 | 3.30 | 155 | 10.75 | 47 % |
| 49152 | 2 | 49159 | 512 | 11.17 | 4402 | 3.24 | 158 | 14.41 | 52 % |
| 65536 | 2 | 64793 | 286 | 14.73 | 4400 | 2.10 | 135 | 16.83 | 46 % |
| 81920 | 2 | 81874 | 512 | 18.64 | 4392 | 3.54 | 144 | 22.19 | 47 % |
| 98304 | 2 | 98310 | 512 | 22.59 | 4352 | 3.50 | 146 | 26.09 | 49 % |

| target (tok) | rep | prompt tok | cached | out tok | prefill tok | prefill s | prefill tok/s | decode s | decode tok/s | total s | draft acc |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 16384 | 1 | 16420 | 0 | 482 | 16420 | 3.83 | 4283 | 3.07 | 157 | 6.90 | 49 % |
| 32768 | 1 | 32799 | 0 | 398 | 32799 | 7.48 | 4385 | 2.46 | 162 | 9.94 | 54 % |
| 49152 | 1 | 49159 | 0 | 512 | 49159 | 11.20 | 4390 | 3.17 | 161 | 14.36 | 54 % |
| 65536 | 1 | 64793 | 0 | 512 | 64793 | 14.73 | 4399 | 3.35 | 153 | 18.08 | 51 % |
| 81920 | 1 | 81874 | 0 | 512 | 81874 | 18.70 | 4379 | 3.40 | 150 | 22.10 | 51 % |
| 98304 | 1 | 98310 | 0 | 512 | 98310 | 22.54 | 4361 | 3.36 | 152 | 25.91 | 54 % |
| 114688 | 1 | 114706 | 0 | 512 | 114706 | 26.72 | 4293 | 3.57 | 143 | 30.29 | 49 % |
| 130000 | 1 | 130039 | 0 | 512 | 130039 | 30.41 | 4276 | 3.43 | 149 | 33.84 | 55 % |
| 16384 | 2 | 16420 | 0 | 464 | 16420 | 3.79 | 4329 | 2.92 | 158 | 6.72 | 49 % |
| 32768 | 2 | 32799 | 0 | 512 | 32799 | 7.45 | 4402 | 3.30 | 155 | 10.75 | 47 % |
| 49152 | 2 | 49159 | 0 | 512 | 49159 | 11.17 | 4402 | 3.24 | 158 | 14.41 | 52 % |
| 65536 | 2 | 64793 | 0 | 286 | 64793 | 14.73 | 4400 | 2.10 | 135 | 16.83 | 46 % |
| 81920 | 2 | 81874 | 0 | 512 | 81874 | 18.64 | 4392 | 3.54 | 144 | 22.19 | 47 % |
| 98304 | 2 | 98310 | 0 | 512 | 98310 | 22.59 | 4352 | 3.50 | 146 | 26.09 | 49 % |

Warmup (16k prompt, 16 tokens out, cold engine): 3.91 / 3.95 s prefill,
4201 / 4158 tok/s. Decode s is the engine's `predicted_ms`, and `total s` its
`total_ms` = prefill + decode, so a row with fewer than 512 `out tok` has a
smaller total because there was less to decode, not because it decoded faster.

### Reading it

- **Prefill throughput is flat across the whole range: ~4,275-4,400 tok/s**
  (median of the cold rows: 4,380). Context buys time, not a slower rate:
  0.234 s per 1k prompt tokens, 3.8 s at 16k, 30.4 s at 130k, ~7.9x.
- **Decode does not decay with context.** 135-162 tok/s over 16k-130k, median
  ~152, spread dominated by sampling and by how many of the 512 tokens the
  answer actually used (early EOS rows decode slower). At 130k the decode is
  the same as at 16k: the cost of a long context is the prefill, paid once.
- **The cap is reachable.** The top point is 130,039 prompt tokens + 512 out
  against `kv_tokens_total: 131140`; prefill 30.4 s, total 33.8 s - the
  historical "cold 128k 63.9 s / 92.9 s" numbers are gone.
- **Resume is what makes long sessions cheap, and it is all-or-nothing.** When
  the checkpoint ladder holds a deep rung (`cached` = prompt - 4k), prefill is
  4.3 s even at 130k; when it has been evicted (`cached: 4096`), the normal row
  costs what the cold row costs (21.6 s at 98k, 25.5 s at 115k). The `cached`
  column swings between reps (65k: 4096/4096, 82k: 63488/4096, 98k: 4096/79872)
  because the 2,048 MiB prefix tier and the 72-slot store evict different
  rungs - so each normal row is only meaningful with its own `cached`.
- **Wall equals engine total to within ~20 ms** on every row, so the
  forwarded-port/sandbox overhead is unmeasurable at these sizes; the client
  clock is only useful as a sanity check.
- Drafter accept 45-61 % (`num-speculative-tokens: 2`), no trend with context.

### Against the 2026-12-11 one-slot arm (same 13 GiB)

| | 2026-12-11 (arm a) | 2026-12-12 (deployed) | |
| --- | ---: | ---: | --- |
| Uncached prefill | 1,938 tok/s | ~4,380 tok/s | **2.3x** |
| Cold 128k first token | 63.87 s | 30.4 s (130k) | **2.1x** |
| Decode at 64k-128k | 131-140 tok/s | 135-162 tok/s | ~ +5-15 % |

The jump is the `host-pool-mib: 10752 -> 12800` fix, measured here from the
other side: same card, same 13 GiB budget, same one-slot shape.

### The second rep aborted at 114688-normal

The sweep's second rep died at the 114688 normal point (a deep resume: 98k
cached) with

```
the engine failed this request: cache capacity unavailable on an idle engine (pool or table exhausted)
```

and afterwards even the 130k point with 8 tokens out was refused (`the KV pool
cannot hold it (pool or table exhausted)`), while 98k and 115k cold requests
still served. `/stats` at that moment: `experts.starved_pool 9902`,
`starved_slab 6302`, `refused 7923`, `kv_dropped.vram_to_host.reserve 2,031,188`,
`hit_cut_tokens 8140`, `prefix_evictions 415k`, `checkpoints_written 1019`. That
is the host-pool starvation family from
[prefix-collapse](../radiance/prefix-collapse-root-cause.md#symptom), on the
12.8 GiB pool: the sweep is a much harsher pattern than agent use (a cold
100k+ prefill at every size, two cache resets per point, ~1,000 checkpoints in
an hour), so this says the fix is not a guarantee under churn, not that normal
sessions regress - the 95k->115k revival that motivated the fix still ran on
these same numbers (resume rows at 98k/115k in rep 1). Rep 1 itself completed
every point including the cap on a freshly started engine.

### Caveats

- Two samples, one engine start; rep 2 covers 16k-96k only. Prefill repeats
  within ~1 % (16k: 3.83/3.79 s, 98k: 22.54/22.59 s); decode repeats within
  ~10 %, which is the sampled-decoder spread (deployed sampler: `temp 1.0`,
  `top-p 0.95`, `top-k 20`).
- Generated-token counts below 512 happen when the answer ends early; decode
  rate is per generated token, so it is comparable, but early-EOS rows read a
  few tok/s low.
- The desktop's VRAM hold is not visible from the sandbox; it was the usual
  ~4 GiB and nothing else used the card.
- The top point is a 130,039-token prompt, not 131,072: 512 tokens out have to
  fit under `max-model-len`.

### Artifacts and driver

`scripts/radiance-bench-sweep.sh` (attach-only; `sweep`, `report`, `prompts`,
`check`). Raw data in `~/temp/radiance-bench/`: `sweep/sweep.tsv` (one row per
request, client and engine columns), `sweep/summary.md` (these tables),
`sweep/stats-<ctx>-<rep>.json` (`/stats` after each point), `sweep.log`.

## Re-bench at the 13.5 GiB cap (2026-12-12)

`gpu-memory-mib` 13312 -> 13824 was measured the same way, on the same day, with
the same prompt files: unit `g75yf59sb3lp9qqymxvl84mh0fzsi4kz` (`13824`, host
pool `12800`, prefix tier `2048`, 72 slots), one engine start, and **two full
ladders** - the second ladder is the churn test that aborted the 13 GiB run at
the 114688 normal point. Client in the box, engine `timings`, 512 out.

### cold, both ladders

| target (tok) | rep | cold prefill tok | out tok | prefill s | prefill tok/s | decode s | decode tok/s | total s | draft acc |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 16384 | 1 | 16420 | 512 | 3.19 | 5147 | 2.43 | 210 | 5.62 | 54 % |
| 32768 | 1 | 32799 | 298 | 6.36 | 5161 | 1.47 | 202 | 7.82 | 50 % |
| 49152 | 1 | 49159 | 512 | 9.55 | 5150 | 2.57 | 199 | 12.11 | 51 % |
| 65536 | 1 | 64793 | 512 | 12.68 | 5111 | 2.61 | 196 | 15.29 | 51 % |
| 81920 | 1 | 81874 | 512 | 15.93 | 5140 | 2.57 | 199 | 18.50 | 52 % |
| 98304 | 1 | 98310 | 512 | 19.22 | 5115 | 2.60 | 197 | 21.82 | 53 % |
| 114688 | 1 | 114706 | 512 | 22.49 | 5099 | 2.62 | 195 | 25.12 | 52 % |
| 130000 | 1 | 130039 | 347 | 25.60 | 5079 | 1.87 | 185 | 27.47 | 52 % |
| 16384 | 2 | 16420 | 470 | 3.22 | 5101 | 2.25 | 208 | 5.47 | 54 % |
| 32768 | 2 | 32799 | 395 | 6.41 | 5121 | 2.00 | 197 | 8.41 | 51 % |
| 49152 | 2 | 49159 | 512 | 9.59 | 5127 | 2.57 | 199 | 12.16 | 59 % |
| 65536 | 2 | 64793 | 512 | 12.73 | 5088 | 2.66 | 192 | 15.40 | 61 % |
| 81920 | 2 | 81874 | 512 | 16.07 | 5096 | 2.61 | 196 | 18.67 | 62 % |
| 98304 | 2 | 98310 | 512 | 19.40 | 5068 | 2.74 | 187 | 22.14 | 58 % |
| 114688 | 2 | 114706 | 512 | 22.59 | 5078 | 2.60 | 196 | 25.19 | 62 % |
| 130000 | 2 | 130039 | 512 | 26.19 | 4966 | 2.24 | 228 | 28.43 | 81 % |

| target (tok) | rep | prompt tok | cached | out tok | prefill tok | prefill s | prefill tok/s | decode s | decode tok/s | total s | draft acc |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 16384 | 1 | 16420 | 0 | 512 | 16420 | 3.19 | 5147 | 2.43 | 210 | 5.62 | 54 % |
| 32768 | 1 | 32799 | 0 | 298 | 32799 | 6.36 | 5161 | 1.47 | 202 | 7.82 | 50 % |
| 49152 | 1 | 49159 | 0 | 512 | 49159 | 9.55 | 5150 | 2.57 | 199 | 12.11 | 51 % |
| 65536 | 1 | 64793 | 0 | 512 | 64793 | 12.68 | 5111 | 2.61 | 196 | 15.29 | 51 % |
| 81920 | 1 | 81874 | 0 | 512 | 81874 | 15.93 | 5140 | 2.57 | 199 | 18.50 | 52 % |
| 98304 | 1 | 98310 | 0 | 512 | 98310 | 19.22 | 5115 | 2.60 | 197 | 21.82 | 53 % |
| 114688 | 1 | 114706 | 0 | 512 | 114706 | 22.49 | 5099 | 2.62 | 195 | 25.12 | 52 % |
| 130000 | 1 | 130039 | 0 | 347 | 130039 | 25.60 | 5079 | 1.87 | 185 | 27.47 | 52 % |
| 16384 | 2 | 16420 | 0 | 470 | 16420 | 3.22 | 5101 | 2.25 | 208 | 5.47 | 54 % |
| 32768 | 2 | 32799 | 0 | 395 | 32799 | 6.41 | 5121 | 2.00 | 197 | 8.41 | 51 % |
| 49152 | 2 | 49159 | 0 | 512 | 49159 | 9.59 | 5127 | 2.57 | 199 | 12.16 | 59 % |
| 65536 | 2 | 64793 | 0 | 512 | 64793 | 12.73 | 5088 | 2.66 | 192 | 15.40 | 61 % |
| 81920 | 2 | 81874 | 0 | 512 | 81874 | 16.07 | 5096 | 2.61 | 196 | 18.67 | 62 % |
| 98304 | 2 | 98310 | 0 | 512 | 98310 | 19.40 | 5068 | 2.74 | 187 | 22.14 | 58 % |
| 114688 | 2 | 114706 | 0 | 512 | 114706 | 22.59 | 5078 | 2.60 | 196 | 25.19 | 62 % |
| 130000 | 2 | 130039 | 0 | 512 | 130039 | 26.19 | 4966 | 2.24 | 228 | 28.43 | 81 % |

Normal (resume) rows were deep at every point in both ladders: `cached`
= 16,384 / 16,384 / 30,720 / 47,104 / 63,488 / 79,872 / 96,256 / 112,640, so
prefill was 3.6-3.9 s everywhere and a 130k turn took 6.3 / 5.9 s. `draft acc`
is the MTP drafter's accepted/drafted ratio; accepted drafts replace main
passes, so decode tok/s tracks it (ladder 2 at 130k: 313/388 = 81 %, 228 tok/s
against 177/338 = 52 %, 185 tok/s in ladder 1).

### Against the 13 GiB cap (rep 1 each)

| | 13312 | 13824 (ladder 1 / 2) | |
| --- | ---: | ---: | --- |
| Cold prefill, 16k | 4,283 tok/s | 5,147 / 5,101 | **+20 %** |
| Cold prefill, 130k | 4,276 tok/s | 5,079 / 4,966 | **+19 %** |
| Cold 130k prefill | 30.41 s | 25.60 / 26.19 s | **-16 %** |
| Cold 130k total | 33.84 s | 27.47 / 28.43 s | **-19 %** |
| Cold decode (median of 8) | ~152 tok/s | ~196 tok/s | **+29 %** |
| Resume at 114,688: cached -> prefill | 4,096 -> 25.51 s | 96,256 -> 3.76 / 3.93 s | |
| Second ladder | aborted (9,402 starved, 7,923 refused) | completed, `starved_pool` **0** | |
| Demotions, after ~1.5 / 2 ladders | 63,796 | 33,685 / 65,450 | |
| Card total used | 12.73 GiB | 13.8-14.3 GiB | |

### Reading it

- **The extra 0.5 GiB went into the slab and it was the lever for the
  starvation, not just the rate.** `starved_pool` stayed **0** through both
  ladders; at 13 GiB it had reached 4,332 refusals after one ladder and the
  second aborted at 9,402 / `starved_slab` 6,302. Refusals still happen
  (8,220 after two ladders) but now `starved_slab` explains them, i.e. the
  VRAM slab, not the host pool - and per ladder the demotions roughly halved.
- Prefill is flat at **~5,100 tok/s** (0.196 s per 1k tokens); a 130k cold
  turn is 25.6 s of prefill, 27.5 s total.
- **Decode gained ~29 %** (~152 -> ~196 tok/s) and no longer decays at the top:
  the routed-expert set stays resident instead of being re-read per step.
- **Resume depth stopped being erratic.** At 13 GiB the 115k normal row fell
  back to `cached 4,096` and paid 25.5 s; at 13.5 GiB the ladder resumes at
  96,256 and 112,640 in both passes, so every normal row is ~3.7 s.

### Caveats

- The +0.5 GiB was the knob, but card use rose 1.1-1.5 GiB: `claimable` is budget
  minus the measured already-held memory, and the desktop held ~3.7 GiB at
  startup here against the 4.16 GiB in the 13 GiB ledger. Part of the gain is
  the lighter session; the 0.5 GiB is what changed `starved_pool` from
  climbing to 0, since the host pool math is unchanged.
- Two ladders, one engine start. Decode is sampled (`temp 1.0`): the ladder-2
  130k row at 228 tok/s / 81 % accept is sampling luck, the ~196 median is not.
- Card total wobbled 13.8-14.3 GiB between readings as the compositor grew and
  shrank; the budget remains a soft plan, not a hard ceiling.

### Artifacts

`~/temp/radiance-bench-13824/` (ladder 1: `sweep.tsv`, `summary.md`, per-point
`/stats`, `sweep.log`, `stats-before/after-r1.json`) and
`~/temp/radiance-bench-13824-r2/` (ladder 2). The 13 GiB record stays in
`~/temp/radiance-bench/sweep/`.

## What this measured, and what it did not

- The decision rule was A vs B: adopt 2x64k only if wall time improves by
  >= 1.25x, per-stream decode stays >= 0.60x A, and off-card bytes/generated
  token do not worsen by > 5 %. B: 1.26x, 0.78x, -24.3 % - all hold.
- C (2x128k) answers "what does double retained context cost": 1.16x vs A on
  the short jobs, 0.92x vs B, 0.71x A per-stream decode, +18 % bytes vs B and
  155.5 s cold 128k TTFT, because 0.88 GiB more KV/state leaves 0.75 GiB less
  expert slab and ~1 GiB more SSD streaming.
- Not measured: cold prefill per batch (prefix cache was held constant, as the
  plan intended); the plan's optional 4x32k arm; runs with the GPU free of the
  desktop (Plasma held 3.1-3.3 GiB); a second day of repetitions.
- Generated-token counts differ across arms and batches at `temp: 0` because
  Radiance is not placement-deterministic; wall time for the same eight prompts
  is the economic metric, and the aggregate still favours B after the ~7 %
  extra output.

## Artifacts

Runtime state (not committed) lives in `~/.local/share/radiance-bench/`:

| Path | Content |
| --- | --- |
| `corpus/ch01..08.md`, `*.tokenized` | fixed inputs and their token counts |
| `a.yaml` `b.yaml` `c.yaml`, `*.check`, `check.diff` | generated configs and the three-way validation |
| `d.yaml`, `d.log`, `decode-d-*.tsv` | the 2026-12-10 arm D follow-up (c.yaml with `gpu-memory-mib: 12288` and `max-num-seqs: 3`) |
| `decode-c-*.tsv`, `decode-accum-{c,d}.tsv` | the same-day C control and both accumulated single-server sweeps |
| `a.log` `b.log` `c.log` | full startup ledgers, requests, prefix-cache resets |
| `batch-<arm><n>.tsv` | per-request client timings (the tables above) |
| `batch-<arm><n>.stats-{before,after}.json` | `/stats` scrapes, counters, peaks |
| `batch-<arm><n>.metrics-after.txt` | raw Prometheus `/metrics` |
| `batches.tsv` | one row per batch (wall, tokens, hit, bytes/token, peaks) |
| `control-<arm>.txt`, `control-<arm>.tsv` | long control prompt and its TTFT |
| `1seq/` | the 2026-12-11 one-slot follow-up: `a.yaml`/`c.yaml`, both logs, `stream-<arm>.tsv` (one stream), `pair-<arm>.tsv` + `pair-agg-<arm>.tsv` (two streams), `pair-<arm>-<ctx>.stats` |

Regenerate with `radiance-bench` (see [docs/radiance.md](../radiance.md)); the
whole sequence is `radiance-bench corpus configs check`, then for each of `a`,
`b`, `c`: `start`, `tokens`, `smoke`, `bench 3`, `control`, `stop`, and
`summary` at the end.

## Deployment note

The plan's rule selected B. The deployed `home/radiance.nix` service ran
**C (2x128k)** deliberately for two concurrent long-context streams: it gave up
8 % on these short jobs and 23 s of cold 128k TTFT against the 1x128k arm, and
streamed ~1 GiB more experts from the SSD, in exchange for retaining 262k
tokens at once. On 2026-12-10 it moved to **D (3x128k at 12 GiB)**, which
retains 393k tokens, is ~8 % faster with two streams than a same-day C, and
costs only the deliberately unclaimed headroom (5.42 -> 3.92 GiB) - not a
slower slab. See [Arm D](#arm-d-three-slots-at-12-gib-measured-2026-12-10).
