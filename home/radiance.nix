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

  # Deployed arm C: 2 x 128k (262k retained tokens). The bench
  # (docs/locallama/radiance_qwen4_bench.md) measured 2 x 64k 8 % faster on the
  # eight short jobs and 1 x 128k faster for a single long prompt, but 2 x 128k
  # is the shape that holds two long contexts. `gpu-memory-mib` is an explicit
  # budget because the engine cannot see Plasma's ~3 GiB;
  # `weights-disk-tier` is required because the 10.75 GiB VRAM budget + 10.5 GiB
  # host pool hold only ~11.6 of the 16.25 GiB of routed experts on 2.8.0
  # (C's slab is 1.11 GiB and 4.97 GiB streams from the SSD).
  radianceConfig = pkgs.writeText "radiance-qwen4.yaml" ''
    server:
      host: 127.0.0.1
      port: 8092
      log: info
    memory:
      gpu-memory-mib: 10752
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
        temp: 0
        top-p: 1.0
        top-k: 0
        min-p: 0.0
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
