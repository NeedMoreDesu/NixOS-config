{ config, pkgs, ... }:
let
  # Same ROCm build as llama-vl/llama-embed: nixpkgs' llama.cpp 1.1.1 (b12977)
  # carries src/models/muse-glimmer.cpp and HIP kernels for every quant type
  # in the RCO file (IQ2_XXS..Q5_K). Verified 2026-12-23; see
  # plans/muse-glimmer.md (docs/muse-glimmer.md once landed).
  llamaCppRocm = pkgs.llama-cpp.override {
    rocmSupport = true;
    vulkanSupport = false;
    rocmGpuTargets = [ "gfx1201" ];
  };

  modelDir = "${config.home.homeDirectory}/models/muse-glimmer-1.5-30b";
  model = "${modelDir}/Muse-Glimmer-1.5-30B-Uncensored-RCO-10650M-IQ3_S_RCO.gguf";

  fetchMuse = pkgs.writeShellScriptBin "fetch-muse-glimmer" ''
    export PATH="${pkgs.lib.makeBinPath [ pkgs.bash pkgs.curl pkgs.coreutils ]}:$PATH"
    exec ${pkgs.bash}/bin/bash ${../scripts/fetch-muse-glimmer.sh} "$@"
  '';
in
{
  home.packages = [
    llamaCppRocm
    fetchMuse
    pkgs.curl
    pkgs.jq
  ];

  systemd.user.services.llama-muse = {
    Unit = {
      Description = "Muse-Glimmer-1.5-30B IQ3_S_RCO uncensored server (llama.cpp ROCm)";
      After = [ "network.target" ];
      # Skip the unit instead of restart-looping when the weights are absent.
      ConditionPathExists = model;
    };

    Service = {
      ExecStart = builtins.concatStringsSep " " [
        "${llamaCppRocm}/bin/llama-server"
        "--model" model
        "--alias" "muse-glimmer-1.5-30b"
        # Vision (mmproj) deferred: this mmproj declares projector type
        # "muse-glimmer-1.5", which needs llama.cpp >= b4db4ebf88 (2026-12-18);
        # no release carries it yet (latest 1.2.0, 2026-12-16), so loading it
        # crashes the server. Re-add --mmproj + --no-mmproj-offload (and the
        # mmproj fetch/condition) once nixpkgs ships a new-enough llama.cpp.
        # Required: the template is reasoning-only and drives reasoning_effort.
        "--jinja"
        "--n-gpu-layers" "99"
        # 128k single slot. q8_0 K+V cache is what makes this fit in the
        # ~12.8 GiB usable VRAM (f16 KV would be ~1.8 GiB and OOM-prone);
        # quality impact at q8_0 is negligible.
        "--ctx-size" "131072"
        "--parallel" "1"
        "--flash-attn" "on"
        "--batch-size" "2048"
        "--ubatch-size" "512"
        "--cache-type-k" "q8_0"
        "--cache-type-v" "q8_0"
        # Pinned to the card's own sampling metadata (see plans/muse-glimmer.md).
        "--temp" "1.0"
        "--top-p" "0.95"
        "--top-k" "64"
        "--host" "127.0.0.1"
        "--port" "8093"
      ];
      Restart = "on-failure";
      RestartSec = 2;
      # Bound `ai off` the same way as the other llama.cpp units.
      TimeoutStopSec = "5s";
    };
  };
}