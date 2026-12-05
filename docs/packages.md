# Packages and programs

`modules/packages.nix` installs the system package set and wires the few
program modules whose setup matters.

## Program modules

- `programs.firefox.enable`.
- `programs.steam.enable` — not just the package: this sets up the FHS
  sandbox, `hardware.steam-hardware`, 32-bit PipeWire/Pulse audio and the
  Gamescope session.
  - `nixpkgs.config.allowUnfreePredicate` is scoped: names starting with
    `steam` (matches `steam`, `steam-run`, `steam-friends`,
    `steam-runtime`, ...), plus the exact name `veracrypt` (TrueCrypt
    license), so nothing else silently turns unfree on.

## System packages

| Package | Purpose |
| --- | --- |
| `git` | Flake updates/rebuilds. |
| `fastfetch` | System info. |
| `sourcegit` | Git GUI (dock pin). |
| `godot`, `krita` | Creative tools. |
| `libreoffice` | Office suite (Writer/Calc/Impress/Draw). Stable channel; `libreoffice-fresh` is an alias that warns at eval. |
| `mpv`, `haruna` | Video playback. Plasma ships no player (KDE's Dragon Player is archived upstream, absent from nixpkgs): `mpv` is the engine, `haruna` the KDE-native Qt6/QML frontend for it. VLC is only worth adding for DVD/Blu-ray menus. |
| `python3`, `nodejs` | Language runtimes: Python with pip/venv, Node.js 24 LTS with `npm`. Use a venv/`node_modules` for project deps. |
| `aerion` | Mail client (Wails + Svelte, IMAP/SMTP). Overridden with `withOAuth = true` so the release `aerion-creds` shim supplies Google/Microsoft OAuth client IDs (the from-source build has none); prebuilt and cached in `cache.nixos.org`. Secrets go to Plasma's `ksecretd` Secret Service. Docs: <https://aerion.3df.io>. |
| `keepassxc` | Password manager. |
| `thunderbird` | Second mail client (nixpkgs `thunderbird`, non-ESR release channel) next to Aerion. Matched by xremap's native Ctrl+Q app block. |
| `veracrypt` | VeraCrypt/TrueCrypt containers and full-disk volumes. **Unfree** (TrueCrypt license), allowed by exact name in `allowUnfreePredicate`. Userspace only, no setuid helper. |
| `librewolf` | Secondary browser (dock pin). |
| `firefox` | Primary browser (module). |
| `chromium` | The CDP target for agent-browser, **not** a daily browser. |
| `agent-browser` + `agent-chrome` | Wrappers built with `replaceVars`. See [agent browser](agent-browser.md). |
| `bubblewrap`, `passt` | `box` sandbox. See [sandbox](sandbox.md). |
| `box-tty-watch` | In-box TTY resize watcher for `box` (`BOX_NO_TTY_WATCH=1` opts out). See [sandbox](sandbox.md). |
| `kdePackages.partitionmanager` | View the 1G EFI + rest ext4 layout graphically. nixpkgs-only, no flake input. |
| `zmx` | Session attach/detach (tmux-lite, Zig). Served at the held version while listed in `scripts/held-packages.nix`. See [pins](pins.md). |
| `seance` | From the seance flake input, not nixpkgs. See [seance](seance.md). |

`pkgs.system` is deprecated; `modules/packages.nix` derives
`hostSystem = pkgs.stdenv.hostPlatform.system` (flake outputs are still keyed
by the plain system string). See [rebuild](rebuild.md#nix-evaluation-gotcha-pkgssystem).

## LLM CLIs (`modules/llm-agents.nix`)

Adds the numtide binary cache (substituter) and installs `opencode` and
`pi` (a terminal-based coding agent with multi-model support) from
`llm-agents.nix`. Its local model catalog (Inkling on 8089/8091)
is `assets/pi/models.json`, linked by `home/pi.nix`. See [inkling](inkling.md).

`opencode` is 2.x, which is a client-server app: a per-user shared
background server (`opencode service status`, disabled with `opencode
service set disabled true`) owns sessions, MCP integrations, permissions and
persistent terminals, and clients reach it over loopback. Its managed config
(`~/.config/opencode/service.json`) and the TUI's own config
(`~/.config/opencode/cli.json`) live in the config dir, which is why `box`
mounts that dir writable. See
[sandbox](sandbox.md#opencode-2x-needs-a-writable-config-dir-2026-12-05).

pi ships only `system`, `dark` and `light` (+ the `light/dark` auto pair);
extra themes live in `assets/pi/themes/` and are linked one-by-one to
`~/.pi/agent/themes/<name>.json` by `home/pi.nix`, because pi discovers user
themes by filename. Current: `chrome-orchid` (dark, near-black chrome + orchid
violet accent, from [awesome-pi-themes](https://isashi.github.io/awesome-pi-themes/))
and `amethyst-mist` (a local fork of that package's `lavender-mist`: saturated
purple accent, dark-purple message/tool panels, and a neutral dark-grey
`toolSuccessBg` instead of the upstream green).

Both files are vendored copies, so the upstream `npm:awesome-pi-themes` package
is **not** installed (it was dropped from `packages` in
`~/.pi/agent/settings.json`); editing a theme here is the only copy that
matters. That settings file itself stays user-local on purpose — theme choice,
`compaction.*` and provider/model defaults are hand-managed, not declarative.
Select with `/settings` → Theme or `--use-theme <name>`; `/reload` picks
up a newly added file (only the active user theme hot-reloads). Theme files are
strict: no extra top-level keys (the site's page metadata is stripped).

`assets/pi/extensions/status-line.ts` (linked to `~/.pi/agent/extensions/`) is
a pi extension that replaces the built-in footer with a denser token/cost line:

```
↑42k ↓15k CH11.8% 66k/1.0M (6.6%) $0.027
```

It drops the built-in `R` (accumulated cache-read) column and the `(auto)`
auto-compaction marker, shows context as used/window tokens with the percentage
in parens, and moves cost to the end. The pwd/branch line and other extensions'
`setStatus()` lines are preserved. The prompt box border colour is not
`border`/`borderAccent` — pi colours it from the thinking-level token
(`thinkingOff`…`thinkingMax`, `bashMode` while in bash mode).

The input deliberately does **not** follow our nixpkgs: its binaries in
`cache.numtide.com` are built against its own pinned nixpkgs. Following ours
would cause cache misses and rebuilds. See [pins](pins.md#input-policy).

## Other modules worth noting

- `modules/syncthing.nix` — Syncthing for `mika` (`dataDir = /home/mika`,
  `configDir = ~/.config/syncthing`, default ports open).
- `modules/printing.nix` — CUPS.
- `modules/audio.nix` — PipeWire (pulse compat), rtkit.
- `modules/users.nix` — `mika` in wheel + NetworkManager, with kate/emacs.
