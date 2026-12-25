# Repository layout

This is the map. Detailed behaviour lives in the linked subject docs.

## Top level

| Path | Purpose |
| --- | --- |
| `flake.nix` | Inputs and `mkHost` / `nixosConfigurations.<name>`. See [pins](pins.md) and [hosts](hosts.md). |
| `rebuild.sh` | Flake rebuild one-liner. See [rebuild](rebuild.md). |
| `patches/` | Local package patches. `keyd-release-on-remove.patch` releases held keys on device removal. See [keyboard](keyboard.md). |
| `docs/` | This manual. `docs/history/` holds closed/removed setups; per-host deep dives live in `docs/<host>/` (e.g. `docs/boxxo/`). |

## `shell/`

| Path | Purpose |
| --- | --- |
| `box.sh` | `bwrap` sandbox launcher + allowlists (shared). See [sandbox](sandbox.md). |
| `nyx.sh` | `nyx()` → `rebuild.sh --host $NYX_HOST`, `kde-restart()`. See [rebuild](rebuild.md). |
| `agents.sh` | `nyoc`, `nypi`/`nyvibe`, `oc`, `p` + `ab`. See [agent browser](agent-browser.md) and [sandbox](sandbox.md). |
| `aliases.sh` | Host-independent aliases sourced on every host (`ai`, `caffeinate`, `xremap-reset`, `agon`, `e` → `emacs -nw`). |
| `boxxo.sh` | `boxxo()` → ssh to the boxxo server + zmx-session attach, named after the local `ZMX_SESSION` (nixos-side; only nixos sources it). See [hosts](hosts.md). |

## `scripts/`

| Path | Purpose |
| --- | --- |
| `flake-update.sh` | `nyx -u` updater. See [pins](pins.md). |
| `flake-rollback.sh` | Interactive input rollback + per-package holds. See [pins](pins.md). |
| `held-packages.nix` | THE package-hold list. See [pins](pins.md). |
| `held-packages-lib.sh` | Shared hold helpers. |
| `flake-version.nix` | Best-effort version probe for one input/ref. |
| `flake-lock-info.nix` | Shared root-input TSV (name/rev/date/flake-ref). |
| `nix-copy-tree.sh` | Copy-with-manifest helper for activation-time file copies. |
| `screenshot.sh` | macOS-style screenshot bindings. See [keyboard](keyboard.md). |
| `agent-chrome.sh` | Dedicated CDP Chromium launcher. See [agent browser](agent-browser.md). |
| `agent-browser.sh` | Lazy front door for page commands. See [agent browser](agent-browser.md). |
| `kde_restart.sh` | Re-apply Plasma config to the live session (`kde-restart`). See [rebuild](rebuild.md). |
| `aoc-pixel-refresh.sh` | Standalone AG326UD Pixel Refresh DDC sender (`agon`). See [AOC monitor](aoc_agon_monitor.md). |
| `cpu-bench.sh` | Repeatable CPU/thermal bench (Curve Optimizer A/B): min/perf/soak/full modes, Tctl + energy + clock sampling, result TSV. Packaged as `cpu-bench`. See [cpu](cpu.md). |
| `fetch-qwen4.sh` | Pinned, sha256-checked 39.8 GiB Qwen4-35B-A3B IQ4R-V4 container (`fetch-qwen4`). See [radiance](radiance.md). |
| `fetch-muse-glimmer.sh` | Pinned, sha256-checked 10.65 GB Muse-Glimmer-1.5-30B IQ3_S_RCO GGUF (`fetch-muse-glimmer`); target file only, no mmproj (vision deferred). See [muse-glimmer](muse-glimmer.md). |
| `radiance-bench.sh` | 1 x 128k / 2 x 64k / 2 x 128k driver (corpus, configs, batches, metrics, decision); the deployed 2 x 128k shape is `c.yaml` with the cap raised. See [radiance](radiance.md). |
| `radiance-bench-1seq.sh` | Single-stream A/B of the deployed config against `max-num-seqs: 1` at the 13 GiB cap (warm sweep, agent turn, cold 128k), plus `pair` for two concurrent streams. See [radiance](radiance.md). |
| `radiance-bench-resume.sh` | Does a finished session's prefix survive a side session (image question) - cold turn, side session, same turn again, `/stats` state counters. See [radiance](radiance.md). |
| `boxxo-setup.sh` | One-shot first deploy of boxxo: generates + stages its hardware config (as the boxxo user), then the first flake switch from a pre-cloned `~/nixos_config`; the switch's activation scripts write the shell init. See [hosts](hosts.md). |

## `pkgs/`

| Path | Purpose |
| --- | --- |
| `box-tty-watch.c` / `.nix` | In-box TTY resize watcher. See [sandbox](sandbox.md). |
| `radiance.nix` | Radiance 2.8.0 source build against nixpkgs ROCm 7.2.4, gfx1201 HIP kernels. See [radiance](radiance.md). |

## `hosts/`

| Path | Purpose |
| --- | --- |
| `hosts/<name>/default.nix` | Composition root. See [hosts](hosts.md). |
| `hosts/<name>/hardware-configuration.nix` | Generated at install. |
| `hosts/<name>/bashrc.sh` | Per-host shell shim. |
| `hosts/nixos/kscreen.nix` | Per-host 200% scaling user unit. See [plasma](plasma.md). |
| `hosts/nixos/monitor.nix` | AG326UD DDC access: `i2c-dev` + udev owner/mode. See [AOC monitor](aoc_agon_monitor.md). |
| `hosts/boxxo/` | Headless server mini-PC (192.168.0.10, DHCP reservation): lean module subset + SSH + Tailscale exit node (egress via NordVPN) — no desktop stack, no input remapping, no llm-agents. See [hosts](hosts.md). |

## `home/` (shared home-manager)

One logical unit per file; `home/default.nix` holds the `mika` identity and
imports the rest.

| Path | Purpose |
| --- | --- |
| `home/plasma.nix` | Plasma panel, top bar, shortcuts. See [plasma](plasma.md) and [keyboard](keyboard.md). |
| `home/seance.nix` | `~/.config/seance/config.toml` → `assets/seance/config.toml`. See [seance](seance.md). |
| `home/opencode.nix` | opencode config + agent-browser skill copy. See [agent browser](agent-browser.md). |
| `home/pi.nix` | pi model catalog (`~/.pi/agent/models.json`) + extra themes. See [packages](packages.md). |
| `home/emacs.nix` | Clones `~/.emacs.d` from the GitHub Prelude fork on first activation. |
| `home/kwin-remax.nix` | Login sweep user unit → `assets/kwin-remax/remax.js`. See [plasma](plasma.md). |
| `home/lock-layout.nix` | Forces the English XKB layout when the session locks. See [keyboard](keyboard.md#lock-screen-english-layout-homelock-layoutnix). |
| `home/radiance.nix` | `radiance-qwen4` user service (1 x 128k at 13.5 GiB, port 8092, no autostart) + `fetch-qwen4`. See [radiance](radiance.md). |
| `home/muse-glimmer.nix` | `llama-muse` user service (Muse-Glimmer-1.5-30B IQ3_S_RCO, text-only 128k at q8_0 KV, port 8093, no autostart) + `fetch-muse-glimmer`. See [muse-glimmer](muse-glimmer.md). |

Emacs config itself is a separate repo: a Prelude fork in `~/.emacs.d`
(auto-cloned by `home/emacs.nix`). Emacs-side keyboard work happens there,
not here.

## `assets/`

Copied payloads, one directory per consuming unit.

| Path | Purpose |
| --- | --- |
| `assets/seance/config.toml` | Seance keybinds and settings. See [seance](seance.md). |
| `assets/opencode/opencode.jsonc` | opencode permissions. See [sandbox](sandbox.md). |
| `assets/pi/models.json` | pi model catalog for the local AI services (radiance-qwen4, llama-muse). See [radiance](radiance.md) and [muse-glimmer](muse-glimmer.md). |
| `assets/pi/extensions/` | pi extensions (`status-line.ts`: compact footer), linked by name into `~/.pi/agent/extensions/`. See [packages](packages.md). |
| `assets/pi/themes/` | Extra pi themes (`chrome-orchid.json`, `amethyst-mist.json`), linked by name into `~/.pi/agent/themes/`. See [packages](packages.md). |
| `assets/kwin-remax/remax.js` | Login maximize sweep. See [plasma](plasma.md). |
| `assets/plasma/ksysguard/sensorfaces/org.kde.mika.mutedtextonly` | Custom top-bar sensor face. See [plasma](plasma.md). |
| `assets/plasma/plasmoids/org.kde.mika.btbattery/` | Custom Bluetooth battery applet. See [plasma](plasma.md). |
| `assets/desktop/gb-mac-grave` | XKB symbols. See [keyboard](keyboard.md). |
| `assets/xremap/xremap.yml` | Keyboard policy. See [keyboard](keyboard.md). |
| `assets/mac-keys/keyd.conf` | keyd policy. See [keyboard](keyboard.md). |

## `modules/` (one topic per file)

| Path | Purpose |
| --- | --- |
| `boot.nix` | systemd-boot + EFI, `configurationLimit 20`. |
| `networking.nix` | NetworkManager; `tun` module for pasta; firewall ON fleet-wide (hosts open only what they need). Hostname lives in the host. |
| `locale.nix` | Europe/Dublin, `en_IE`, console keymap `ie`. |
| `desktop.nix` | Plasma 6 + SDDM, XKB layouts. See [keyboard](keyboard.md). |
| `mac-keys.nix` | keyd sidecar + `hid_apple.fnmode=2`. See [keyboard](keyboard.md). |
| `xremap.nix` | xremap user service. See [keyboard](keyboard.md). |
| `audio.nix` | PipeWire (pulse compat), rtkit. |
| `bluetooth.nix` | Bluetooth stack only (`enable` + `powerOnBoot`); no autoload service. See [history](history/bluetooth-reconnect.md). |
| `printing.nix` | CUPS. |
| `syncthing.nix` | Syncthing for `mika`. See [packages](packages.md). |
| `users.nix` | `mika`: wheel + NetworkManager, kate/emacs. |
| `packages.nix` | System packages. See [packages](packages.md). |
| `held-packages.nix` | Per-package hold overlay. See [pins](pins.md). |
| `nix.nix` | nix-command + flakes; weekly GC and store optimise timers. See [rebuild](rebuild.md). |
| `llm-agents.nix` | numtide cache + opencode + pi. See [packages](packages.md). |
| `home-manager.nix` | HM wiring (`useGlobalPkgs`, `users.mika` → `../home`). |
