{ config, pkgs, ... }:
let
  aiToggle = pkgs.writeShellScriptBin "ai-toggle" ''
    export PATH="${pkgs.lib.makeBinPath [ pkgs.bash pkgs.coreutils pkgs.systemd ]}:$PATH"
    exec ${pkgs.bash}/bin/bash ${../scripts/ai.sh} "$@"
  '';
in
{
  # Installs the `ai` toggle command (aliased in shell/aliases.sh). The local
  # AI services themselves live in home/radiance.nix, home/embeddings.nix and
  # home/local-vl.nix.
  home.packages = [
    aiToggle
    pkgs.curl
    pkgs.jq
  ];
}