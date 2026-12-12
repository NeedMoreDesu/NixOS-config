{ config, pkgs, ... }:
let
  # Radiance 2.8.0 with gfx1201 kernels; see pkgs/radiance.nix for the
  # ROCm 7.2.4 build and docs/radiance.md for why it is not autostarted.
  radiance = pkgs.callPackage ../pkgs/radiance.nix { };

  modelDir = "${config.home.homeDirectory}/models/qwen4-35b-a3b";
  model = "${modelDir}/qwen4-35b-a3b-iq4r-v4.rad";

  fetchQwen4 = pkgs.writeShellScriptBin "fetch-qwen4" ''
    export PATH="${pkgs.lib.makeBinPath [ pkgs.bash pkgs.curl pkgs.coreutils ]}:$PATH"
    exec ${pkgs.bash}/bin/bash ${../scripts/fetch-qwen4.sh} "$@"
  '';

  # Shape: 1 x 128k (131k retained tokens) at a 13 GiB budget, since
  # 2026-12-11. The workload is one agent thread at a time, and a second slot
  # is a cost on every request rather than the price of a spare: at this cap
  # 2 x 128k measured 1,376 tok/s uncached prefill against 1,938, 92.9 s
  # against 63.9 s for a cold 128k first token and ~11 % less decode, because
  # halving the KV carve (1,851 -> 925 MiB) is worth ~1 GiB of VRAM weights
  # (slab slots 1,792 -> 2,465, SSD tier 3.19 -> 2.19 GiB). With two different
  # sessions in flight the second slot wins 1.2-1.3x on wall time, and a long
  # turn plus a short one is better serialized anyway. See
  # docs/locallama/radiance_qwen4_bench.md.
  #
  # The trade: one 128k context at a time. A second request queues (`waiting`)
  # until the first finishes, and the paged pool holds 131,072 tokens, so a
  # second 70k session cannot stay live beside the first; the prefix cache
  # (`prefix-cache-mib: 2048` of host RAM) parks finished conversations and
  # restores them. Restoring measured better on this shape than on 2 x 128k
  # (63,488 of 63,583 tokens back in 0.15-0.26 s after a side session, 3/3,
  # against a full re-prefill on two slots). Put `max-num-seqs` back to 2 if
  # two long sessions must run at once.
  #
  # This tier was doubled 2048 -> 4096 on 2026-12-12 (funded by the checkpoint
  # move below freeing ~1.35 GiB) to fight host-tier KV loss, and reverted the
  # same day. The re-prefills it targeted turned out to be driven by the expert
  # mover's frozen VRAM loan, not cache eviction: the disk checkpoint store
  # already took host.dead 132k -> 0 and store_full 19 -> 0, while prefix_evictions
  # reads 0 even at 4096, so the extra 2 GiB bought no reuse and only tightened
  # the host-RAM ceiling that starves the mover (starved_pool ~44k; see
  # docs/radiance/prefix-collapse-root-cause.md). At max-num-seqs 1 a full
  # 131k conversation's KV is well under 1 GiB, so 2048 parks it with room to
  # spare; the durable fix (the checkpoint disk store) is untouched.
  #
  # Checkpoints (linear-state snapshots, 62.53 MiB each) go to a sparse file
  # via `checkpoint-dir`, not pinned RAM: the pool is 72 slots (~4.4 GiB
  # sparse, ~1-3 GiB physical against 396 GB free) and the pinned cost is the
  # fixed 2-slot staging ring (~0.12 GiB); stale per-pid files are swept at
  # startup. Why 72: geometric-backoff retention caps useful depth per session
  # at ~8-16 slots no matter the pool size, so the point is the store never
  # fills — a store-full LRU eviction picks an idle conversation's tip, and
  # the next resume drops to the 2048-token shared-head snapshot and
  # re-prefills everything after it (~60 s mean, 192 s worst; 12.3 % of
  # requests were full re-prefills, journal Dec 10-12). A hit restore reads
  # ~62.5 MiB O_DIRECT (~10-30 ms, noise against a 60 s miss); a full
  # re-prefill rewrites ~3 GiB (~1 s), a cost that lands on the event this
  # makes rare.
  #
  # The 13 GiB cap (not 12) leaves the 925 MiB carve fully backed with a heavy
  # desktop and still gives the slab ~3.6 GiB: at 12 GiB with 3 x 128k a
  # 4.16 GiB desktop backed only 71 % of the carve (2.02 GiB / 278k tokens) and
  # the starved expert mover failed with "taking the arena back from the expert
  # slab for a 2048-token step: pool or table exhausted" (2026-12-11). 2.92 GiB
  # stays unclaimed for the desktop.
  #
  # `gpu-memory-mib` is a cap on total card use, engine plus desktop (the engine
  # derives headroom = card - cap and subtracts the measured Plasma and
  # code-object hold), rather than `gpu-headroom-mib`, which would let the
  # engine claim memory the desktop is using. The KV carve is sized from
  # max-num-seqs x max-model-len (925 MiB here); once that is backed, more
  # budget only grows the expert slab.
  # `weights-disk-tier` is required because the 13 GiB VRAM budget + 12.5 GiB
  # host pool do not hold all 16.25 GiB of routed experts on 2.8.0 (most of the
  # weights stream from the SSD).
  #
  # `thinking-token-budget` is the engine's default for requests that do not
  # set their own: at N reasoning tokens the reasoning block is closed and the
  # answer follows, so a client's max_tokens is not spent on thinking alone.
  # pi sends its own level-dependent `thinking_budget_tokens` (medium = 8192,
  # compat in assets/pi/models.json), so this value covers opencode, curl and
  # anything else; without it one long reasoning run exhausts the whole
  # max_tokens and the reply ends at `finish_reason: length` with no answer.
  radianceConfig = pkgs.writeText "radiance-qwen4.yaml" ''
    server:
      host: 127.0.0.1
      port: 8092
      log: info
    memory:
      # 13312 -> 13824 (2026-12-12, +0.5 GiB). This is a cap on *total* card
      # use: headroom card-minus-budget drops 2.92 -> 2.40 GiB, and claimable
      # (budget minus already-held) grows by 0.5 GiB. The 1 x 128k KV carve
      # (925 MiB) is already backed at 100 %, so the extra lands in the expert
      # slab: more resident units, fewer demotions into the host pool. That is
      # an indirect fix for the mover starvation measured under the 16k sweep
      # (docs/locallama/radiance_qwen4_bench.md#the-second-rep-aborted-at-114688-normal)
      # - the refusal there is a *host-pool* slot shortage, which this does not
      # enlarge; it reduces the churn that feeds it instead. Measured
      # 2026-12-12 (docs/locallama/radiance_qwen4_bench.md#re-bench-at-the-135-gib-cap-2026-12-12):
      # cold prefill 4,276 -> 5,079 tok/s, decode ~152 -> ~196 tok/s, demotions
      # per ladder halved, starved_pool 0 through two full 16k-130k ladders
      # (the 13312 second ladder aborted with 9,402 starved). The 0.5 GiB comes
      # out of the desktop's safety margin; a heavy Plasma session is the risk.
      gpu-memory-mib: 13824
    models:
      qwen4-35b-a3b-iq4r:
        model: ${model}
        tp: 1
        max-num-seqs: 1
        max-model-len: 131072
        # 10752 -> 12800 (2026-12-12), funded by the prefix-cache revert above:
        # the expert mover's "no free slot to move to" loan-freeze is what collapses
        # large-context turns (docs/radiance/prefix-collapse-root-cause.md). VRAM
        # expert slab (~4 GiB) + 12.5 GiB pool ~= 16.5 GiB now nearly covers the
        # 16.65 GiB routed-expert working set, cutting eviction (starved_pool) and
        # the slot pressure that freezes the loan reclaim.
        host-pool-mib: 12800
        placement: expert_tiered
        kv-cache-dtype: i4r
        state-cache-dtype: f32
        ngram-placement: disk
        weights-disk-tier: true
        max-num-batched-tokens: 4096
        prefix-cache-mib: 2048
        # Disk checkpoint store: sparse file, 2-slot pinned staging ring,
        # stale per-pid files swept at startup; rationale in the comment above.
        checkpoint-slots: 72
        checkpoint-dir: ${config.home.homeDirectory}/.cache/radiance/ckpt
        checkpoint-interval: 2048
        num-speculative-tokens: 2
        draft-window: adaptive
        # Vision tower (~0.8-1 GiB BF16, 27 layers) stays in host RAM: images
        # and short videos/GIFs decode and encode on the host, nothing joins
        # the 13 GiB card budget, and the expert slab / KV carve are unchanged.
        # Audio is out of scope: this
        # model has no audio tower; a clip's audio track is ignored.
        vision-tower-placement: ram
        # PDF (and text) file parts: each page becomes its text and, for this
        # image-capable model, a picture drawn to document-page-tokens (default
        # 1568; detail: low per part = 512). rad-pdf (built via pdfium in
        # pkgs/radiance.nix) runs sandboxed with memory/CPU/time limits; server
        # caps are document-max-pages 100, document-max-mib 50, document-timeout
        # 60 s; page pictures are prefix-cache-keyed by pixels, so re-sending a
        # file across turns reuses the prefix. Text files (the engine's MIME +
        # extension whitelist, UTF-8 only) arrive as one text part, no rendering.
        documents: true
        # Qwen4's card: thinking mode is temp 1.0, top_p 0.95, top_k 20,
        # min_p 0, presence_penalty 0, repetition_penalty 1. The container's own
        # generation.* metadata carries the first three (the engine resolves
        # them when these are unset), but they are pinned here so the deployed
        # sampler does not depend on the container rev. The old values
        # (temp 0 / top-p 1.0 / top-k 0) were the bench's determinism setting,
        # never a deployment decision. Note top-k: 0 in Radiance is *not* off:
        # it is the 1024 most likely tokens, the sampler's candidate width, which
        # is why raising temp without top-k 20 would widen the candidate set
        # rather than sample the recommended one. For non-thinking requests the
        # card asks 0.7 / 0.80 / 20 / 0 plus presence_penalty 1.5.
        temp: 1.0
        top-p: 0.95
        top-k: 20
        min-p: 0.0
        presence-penalty: 0.0
        repetition-penalty: 1.0
        thinking-token-budget: 8192
  '';
in
{
  home.packages = [
    radiance
    fetchQwen4
    pkgs.curl
    pkgs.jq
  ];

  systemd.user.services.radiance-qwen4 = {
    Unit = {
      Description = "Radiance Qwen4-35B-A3B IQ4R-V4, 1 x 128k (RDNA4)";
      After = [ "network.target" ];
      # Skip the unit instead of restart-looping when the 39.8 GiB container
      # has not been fetched.
      ConditionPathExists = [ model ];
    };

    Service = {
      # CheckpointStore::open_disk does not create the directory, and
      # ~/.cache/radiance does not exist yet: make the ckpt dir before start.
      ExecStartPre =
        "${pkgs.coreutils}/bin/mkdir -p ${config.home.homeDirectory}/.cache/radiance/ckpt";
      ExecStart = "${radiance}/bin/radiance --config ${radianceConfig}";
      Restart = "on-failure";
      RestartSec = 5;
      # `ai off` must not block for systemd's 90 s default while the engine
      # still holds pinned expert pools.
      TimeoutStopSec = "10s";
    };
  };
}
