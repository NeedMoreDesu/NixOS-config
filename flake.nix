{
  description = "Mika's NixOS configuration";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Frozen nixpkgs serving the per-package holds in
    # scripts/held-packages.nix (modules/held-packages.nix overlays
    # them): nixpkgs itself updates freely again, a regressed package is
    # served from THIS rev instead. Never bumped by `nyx -u` (it is the
    # HOLD_INPUTS entry); it moves only via
    # scripts/flake-rollback.sh --hold (re-pin to the last known-good
    # nixpkgs). f4a03c0 = the rev carrying zmx 0.8.1 (clean vs the zmx
    # 1.0.1 SIGABRT; see held-packages.nix). The hold list is empty
    # since 2026-12-05, so this is parked as the fallback anchor only.
    nixpkgs-held.url = "github:NixOS/nixpkgs/f4a03c008967841f2a0b3cb7c436fc6fc31671f6";
    llm-agents.url = "github:numtide/llm-agents.nix";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };
    # Scrolling GTK4/libadwaita terminal multiplexer that tracks AI coding
    # agents (MIT, Zig, Linux/Wayland). Built against OUR nixpkgs (shared
    # glib/GL/store closure — the right thing for a GUI app on NixOS).
    # FORK (github.com/NeedMoreDesu/seance, branch zmx-integration):
    # per-terminal UUIDs persisted in session.json, [hooks] on-tab-open/
    # close, [behavior] zmx-attach (each pane exec's `zmx attach seance-<pane-uuid>`).
    # Tracks the pushed fork's branch (was a local git+file clone until
    # 2026-12-18 — same rev 3673d0fc, so no rebuild churn). NOT the
    # github: shorthand: it does not carry ?submodules=1, and seance
    # compiles against the ghostty submodule (no1msd/ghostty,
    # branch seance-patches, pinned rev), so keep the explicit git+https
    # URL.
    seance = {
      url = "git+https://github.com/NeedMoreDesu/seance?ref=zmx-integration&submodules=1";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Key remapper for X11/Wayland with app-specific rules (evdev level —
    # sits BELOW XKB). No follows: its module ships its own pinned nixpkgs +
    # crane and builds the static xremap-kde binary against them; following
    # ours would only change the (Rust-only) build deps. Same policy as
    # llm-agents: don't follow, don't share closure for pure static binaries.
    xremap-flake.url = "github:xremap/nix-flake";
    # pi extension: vision/GIF/PDF/text file understanding via the local
    # Radiance engine (github.com/NeedMoreDesu/pi-radiance-vision, main).
    # Source lives on GitHub; code changes land via push + flake update +
    # rebuild (no more out-of-store symlink — the store path is read-only).
    pi-radiance-vision.url = "git+https://github.com/NeedMoreDesu/pi-radiance-vision.git";
  };

    outputs =
      inputs@{
        nixpkgs,
        nixpkgs-held,
        llm-agents,
        home-manager,
        seance,
        xremap-flake,
        pi-radiance-vision,
        ...
      }:
    let
      # Explicit host registry: nothing auto-discovers hosts/<name>; each
      # nixosConfigurations key points at its own host directory.
      mkHost = name: nixpkgs.lib.nixosSystem {
        # no `system` arg: deprecated (warns as renamed to
        # stdenv.hostPlatform.system); the platform comes from
        # nixpkgs.hostPlatform in hardware-configuration.nix
        specialArgs = {
          inherit llm-agents home-manager seance nixpkgs-held pi-radiance-vision;
          plasma-manager = inputs.plasma-manager;
          hostName = name;
        };
        modules = [
          ./hosts/${name}/default.nix
          home-manager.nixosModules.home-manager
          xremap-flake.nixosModules.default
        ];
      };
    in
    {
      nixosConfigurations = {
        nixos = mkHost "nixos";
        boxxo = mkHost "boxxo";
        # qwerty = mkHost "qwerty";
      };

      # Dev shell for the Godot -> Tauri 2 + Svelte migration
      # (LanguageLearningMagic). The Tauri native build deps have to sit
      # inside a nix build environment: systemPackages ships only `out`
      # (no .pc files, no headers) and nixpkgs' pkg-config wrapper only
      # populates PKG_CONFIG_PATH through its setup hook, so a bare `cargo
      # tauri build` against system packages dies with "Package
      # webkit2gtk-4.1 was not found". `nix develop .#tauri` (from the
      # project checkout: `nix develop /home/mika/nixos_config#tauri`)
      # wires it all up; the rust/node entries duplicate the system profile
      # on purpose -- same nixpkgs, same store paths -- so the shell is
      # self-contained. webkitgtk_4_1 is the current name (nixpkgs dropped
      # webkit2gtk*, webkitgtk_4_0 and webkitgtk_6_0) and provides the
      # webkit2gtk-4.1 + javascriptcoregtk-4.1 modules Tauri 2's wry needs.
      # Keyed to the single host system; if the project grows its own flake,
      # this shell moves there and disappears from here.
      devShells =
        let
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        in
        {
          x86_64-linux.tauri = pkgs.mkShell {
            packages = with pkgs; [
              rustc
              cargo
              rustfmt
              clippy
              rust-analyzer
              nodejs
            ];
            nativeBuildInputs = with pkgs; [ pkg-config ];
            buildInputs = with pkgs; [
              webkitgtk_4_1 # webkit2gtk-4.1 + javascriptcoregtk-4.1
              gtk3
              libsoup_3
              librsvg
              openssl
              glib
              glib-networking # GIO TLS modules the webview needs for https
            ];
          };
        };
    };
}
