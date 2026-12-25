{ pkgs, seance, ... }:
let
  # pkgs.system is deprecated (warns "renamed to stdenv.hostPlatform.system");
  # flake outputs are still keyed by the plain system string.
  hostSystem = pkgs.stdenv.hostPlatform.system;

  # agent-browser's dedicated CDP Chromium (see scripts/agent-chrome.sh) and
  # its lazy front door (scripts/agent-browser.sh). replaceVars swaps the
  # store paths into the plain shell files.
  agentChromeScript = pkgs.replaceVars ../scripts/agent-chrome.sh {
    browser = "${pkgs.agent-browser}/bin/agent-browser";
    chromium = "${pkgs.chromium}/bin/chromium";
    setsid = "${pkgs.util-linux}/bin/setsid";
  };
  agentBrowserScript = pkgs.replaceVars ../scripts/agent-browser.sh {
    browser = "${pkgs.agent-browser}/bin/agent-browser";
    agent_chrome = "${agentChrome}/bin/agent-chrome";
  };
  agentChrome = pkgs.writeShellScriptBin "agent-chrome" ''
    exec ${pkgs.bash}/bin/bash ${agentChromeScript} "$@"
  '';
  agentBrowser = pkgs.writeShellScriptBin "agent-browser" ''
    exec ${pkgs.bash}/bin/bash ${agentBrowserScript} "$@"
  '';
  # cpu-bench: repeatable CPU/thermal A/B harness for BIOS Curve Optimizer
  # checks (scripts/cpu-bench.sh; design in plans/cpu-bench.md). replaceVars
  # injects the tool store paths; anything not injected falls back to $PATH.
  cpuBenchScript = pkgs.replaceVars ../scripts/cpu-bench.sh {
    stress_ng = "${pkgs.stress-ng}/bin/stress-ng";
    sysbench = "${pkgs.sysbench}/bin/sysbench";
    "7z" = "${pkgs.p7zip}/bin/7z";
    zstd = "${pkgs.zstd}/bin/zstd";
    openssl = "${pkgs.openssl}/bin/openssl";
    taskset = "${pkgs.util-linux}/bin/taskset";
    flock = "${pkgs.util-linux}/bin/flock";
    turbostat = "${pkgs.linuxPackages.turbostat}/bin/turbostat";
    cpupower = "${pkgs.linuxPackages.cpupower}/bin/cpupower";
    ras_mc_ctl = "${pkgs.rasdaemon}/bin/ras-mc-ctl";
    sensors = "${pkgs.lm_sensors}/bin/sensors";
  };
  cpuBench = pkgs.writeShellScriptBin "cpu-bench" ''
    exec ${pkgs.bash}/bin/bash ${cpuBenchScript} "$@"
  '';
  # In-box TTY resize watcher. bwrap --new-session detaches the boxed
  # command from the PTY's foreground pgrp, so TUIs miss SIGWINCH; box.sh
  # wraps interactive commands with this helper.
  boxTtyWatch = pkgs.callPackage ../pkgs/box-tty-watch.nix { };
in
{
  # Steam ships unfree deps; scoped by name prefix so nothing else silently
  # turns unfree on (matches steam, steam-run, steam-friends, steam-runtime...).
  # VeraCrypt is here by exact name only: its license is the TrueCrypt
  # license (unfree, non-redistributable) plus Apache-2.0 parts.
  nixpkgs.config.allowUnfreePredicate =
    pkg:
    let
      name = pkgs.lib.getName pkg;
    in
    pkgs.lib.hasPrefix "steam" name || name == "veracrypt";

  programs.firefox.enable = true;

  # Steam as a module (not just the package): sets up the FHS sandbox,
  # hardware.steam-hardware, 32-bit PipeWire/Pulse audio, Gamescope session.
  programs.steam.enable = true;

  environment.systemPackages = with pkgs; [
    git
    git-lfs
    # ripgrep (`rg`): fast recursive content search, the tool most agent
    # sessions and docs snippets assume. Skips binaries and ignore files by
    # default; -uuu/--no-ignore to widen.
    ripgrep
    fastfetch
    # Wayland clipboard provider. Required by the pi harness and any other
    # tool that expects to read/write the clipboard via CLI on KDE Wayland.
    wl-clipboard
    # KWin window queries (active window pid/class) for the Cmd+Shift+Esc
    # force-quit shortcut: scripts/kill-active-app.sh. See docs/keyboard.md.
    kdotool
    # Python 3 with pip + the venv module, so `python -m venv` works out of
    # the box. Building C extensions from source in a venv also needs a
    # toolchain/headers (gcc, pkg-config, ...); prebuilt wheels don't.
    python3
    # Node.js 24 (LTS) with npm, for JS/TS tooling, MCP servers and pi
    # extensions. The box allowlists already carry the .npm/.yarn/.pnpm
    # caches (project mode) and .npmrc stays read-only under BOX_SECRETS.
    nodejs
    # Rust toolchain for the Godot -> Tauri 2 + Svelte migration
    # (LanguageLearningMagic): Tauri shells a Rust backend, so cargo/rustc
    # must exist in every box session. Deliberately the store toolchain and
    # NOT rustup: in the box ~/.rustup is masked or ephemeral, so
    # rustup-managed toolchains can neither be installed nor persisted from
    # a sandbox. The crate caches (~/.cargo/registry, ~/.cargo/git) are
    # already rw-binded in both box modes. The Tauri *native build* deps
    # (webkitgtk, gtk, ...) are NOT here: systemPackages ships only `out`
    # (no .pc files), so cargo's pkg-config lookups fail outside a build
    # environment -- they live in the flake's `tauri` devShell instead.
    rustc
    cargo
    rustfmt
    clippy
    rust-analyzer
    sourcegit
    godot
    krita
    # Office suite (Writer/Calc/Impress/Draw). Plain `libreoffice` is the
    # stable channel (26.8.x); `libreoffice-fresh` is just an alias now and
    # warns at eval time.
    libreoffice
    # Video playback. Plasma ships no player of its own (KDE's Dragon Player
    # is archived upstream and gone from nixpkgs), so add both halves: mpv is
    # the engine (Wayland-native, VA-API hwdec, best subtitle/audio handling)
    # and Haruna is the KDE-native Qt6 frontend for it — the only mpv GUI that
    # feels native in Plasma. VLC (3.0.x, v4 never shipped) is the fallback if
    # DVD/Blu-ray menus ever matter.
    mpv
    haruna
    # Thunderbird (nixpkgs `thunderbird`, the non-ESR release channel) as the
    # mail client. Already matched by the xremap "native Ctrl+Q quit" app
    # block, so Cmd+Q quits it natively (see docs/keyboard.md).
    thunderbird
    # SimpleX Chat: decentralized messenger (no user IDs / phone / email).
    # AGPL-3.0-only; nixpkgs wraps the upstream AppImage release.
    simplex-chat-desktop
    # VeraCrypt: TrueCrypt/VeraCrypt container + full-disk volumes. Unfree
    # (TrueCrypt license) — hence the exact-name case in
    # allowUnfreePredicate above. Userspace only; no setuid helper here.
    veracrypt
    keepassxc
    librewolf
    # Chromium is the CDP target for agent-browser (not a daily browser).
    chromium
    agentBrowser
    agentChrome
    # Repeatable CPU/thermal bench (A/B for Curve Optimizer, sustained-clock
    # and perf/W checks). See docs/cpu.md once the plan in plans/ lands.
    cpuBench
    # Namespace sandboxes for agent sessions (`box`, defined in
    # shell/box.sh): project mode mounts only runtime dirs + $PWD +
    # a random /tmp; -s/--system mounts / read-only plus a home allowlist.
    # bwrap is unprivileged, so no setuid helper.
    bubblewrap
    # In-box SIGWINCH watcher (shell/box.sh wraps interactive commands;
    # BOX_NO_TTY_WATCH=1 opts out). See docs/sandbox.md.
    boxTtyWatch
    # pasta supplies the egress-only network namespace for `box` (host
    # loopback unreachable). `box -n/--network` opts back into the host netns
    # for agent-browser/CDP work. Needs the tun module (see networking.nix).
    passt
    # KDE Partition Manager: the two-partition layout (1G EFI + rest ext4)
    # lives here when you want to look at it graphically (nixpkgs-only, no
    # flake input; kdePackages subset of the Qt6 stack).
    kdePackages.partitionmanager
    # NTFS userland. Mounting itself is the in-kernel ntfs3 driver
    # (CONFIG_NTFS3_FS=m, already loaded) — this is for the tools around it:
    # ntfsinfo (volume state/flags, e.g. the dirty bit that makes ntfs3 refuse
    # a read-write mount), ntfsfix, ntfscat/ntfsls (read a volume that will not
    # mount at all), and mount.ntfs/mkntfs. Needed for the FourTB USB SSD
    # (Crucial X6, /dev/sda2, currently only mountable read-only); drop it
    # again once that disk has been reformatted to a native Linux fs.
    ntfs3g
    # Wine for running Windows .exe programs and games (JRPG exes etc.).
    # Deliberately the wow64 build, not plain `pkgs.wine`: in this nixpkgs
    # `wine` is a 32-bit-only build, while wineWow64Packages.full runs both
    # 32- and 64-bit exes from one `wine` binary (and `full` embeds
    # gecko/mono so installers and HTML rendering don't prompt). 32-bit
    # GL/Vulkan and Pulse audio are already on via programs.steam.enable
    # (hardware.graphics.enable32Bit + 32-bit audio in the steam module).
    # winetricks for one-off prefix deps (d3dx, cjkfonts when Japanese
    # text renders as tofu).
    wineWow64Packages.full
    winetricks
    # zmx: session attach/detach (tmux-lite, Zig). In nixpkgs — no flake
    # input — but while it sits in scripts/held-packages.nix its actual
    # version comes from the nixpkgs-held overlay (modules/held-packages.nix).
    zmx
    # Seance comes from its own flake input (github:no1msd/seance), not
    # nixpkgs — built against our pkgs via the follows = "nixpkgs" redirect.
    seance.packages.${hostSystem}.seance
  ];
}
