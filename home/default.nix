{
  imports = [
    ./plasma.nix
    ./seance.nix
    ./opencode.nix
    ./pi.nix
    ./emacs.nix
    ./kwin-remax.nix
    ./lock-layout.nix
    ./embeddings.nix
    ./local-ai.nix
    ./local-vl.nix
    ./muse-glimmer.nix
    ./radiance.nix
  ];

  home.username = "mika";
  home.homeDirectory = "/home/mika";
  home.stateVersion = "26.05";
}
