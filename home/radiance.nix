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

  # Deployed shape: 2 x 128k (262k retained tokens) at a 13 GiB budget. The
  # workload is one agent thread at a time, so the third slot's ~926 MiB of
  # KV/state (2.71 GiB carve against 2 x 128k's 1.81 GiB) was paid whether or
  # not it was used and came out of the expert slab. 2 x 128k is the bench's
  # fastest short-job shape behind 2 x 64k (8 %), and 1 x 128k remains the
  # fastest single long prompt; see docs/locallama/radiance_qwen4_bench.md.
  # The 13 GiB cap (not 12) leaves the 1.81 GiB carve fully backed with a heavy
  # desktop and still gives the slab ~2.6 GiB: at 12 GiB with 3 x 128k a
  # 4.16 GiB desktop backed only 71 % of the carve (2.02 GiB / 278k tokens) and
  # the starved expert mover failed with "taking the arena back from the expert
  # slab for a 2048-token step: pool or table exhausted" (2026-12-11). 2.92 GiB
  # stays unclaimed for the desktop.
  #
  # `gpu-memory-mib` is a cap on total card use, engine plus desktop (the engine
  # derives headroom = card - cap and subtracts the measured Plasma and
  # code-object hold), rather than `gpu-headroom-mib`, which would let the
  # engine claim memory the desktop is using. The KV carve is sized from
  # max-num-seqs x max-model-len; once that is backed, more budget only grows
  # the expert slab.
  # `weights-disk-tier` is required because the 13 GiB VRAM budget + 10.5 GiB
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
      gpu-memory-mib: 13312
    models:
      qwen4-35b-a3b-iq4r:
        model: ${model}
        tp: 1
        max-num-seqs: 2
        max-model-len: 131072
        host-pool-mib: 10752
        placement: expert_tiered
        kv-cache-dtype: i4r
        state-cache-dtype: f32
        ngram-placement: disk
        weights-disk-tier: true
        max-num-batched-tokens: 4096
        prefix-cache-mib: 2048
        checkpoint-slots: 24
        checkpoint-interval: 2048
        num-speculative-tokens: 2
        draft-window: adaptive
        # Vision tower (~0.8-1 GiB BF16, 27 layers) stays in host RAM: images
        # and short videos/GIFs decode and encode on the host, nothing joins
        # the 13 GiB card budget, and the expert slab / KV carve are unchanged.
        # The same pattern Inkling's mmproj uses. Audio is out of scope: this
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
      Description = "Radiance Qwen4-35B-A3B IQ4R-V4, 2 x 128k (RDNA4)";
      After = [ "network.target" ];
      # Skip the unit instead of restart-looping when the 39.8 GiB container
      # has not been fetched.
      ConditionPathExists = [ model ];
    };

    Service = {
      ExecStart = "${radiance}/bin/radiance --config ${radianceConfig}";
      Restart = "on-failure";
      RestartSec = 5;
      # `ai off` must not block for systemd's 90 s default while the engine
      # still holds pinned expert pools.
      TimeoutStopSec = "10s";
    };
  };
}
