{ llm-agents, pkgs, ... }:
{
  nix.settings = {
    extra-substituters = [ "https://cache.numtide.com" ];
    extra-trusted-public-keys = [
      "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
    ];
  };

  environment.systemPackages = [
    llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.opencode
    llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.dsh
    llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.pi
  ];
}
