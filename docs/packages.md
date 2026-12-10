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
| `ripgrep` | `rg` — recursive content search (respects ignore files, skips binaries). `grep`/`find` also exist if you want the POSIX route. |
| `fastfetch` | System info. |
| `sourcegit` | Git GUI (dock pin). |
| `godot`, `krita` | Creative tools. |
| `libreoffice` | Office suite (Writer/Calc/Impress/Draw). Stable channel; `libreoffice-fresh` is an alias that warns at eval. |
| `mpv`, `haruna` | Video playback. Plasma ships no player (KDE's Dragon Player is archived upstream, absent from nixpkgs): `mpv` is the engine, `haruna` the KDE-native Qt6/QML frontend for it. VLC is only worth adding for DVD/Blu-ray menus. |
| `python3`, `nodejs` | Language runtimes: Python with pip/venv, Node.js 24 LTS with `npm`. Use a venv/`node_modules` for project deps. |
| `keepassxc` | Password manager. |
| `thunderbird` | Mail client (nixpkgs `thunderbird`, non-ESR release channel). Matched by xremap's native Ctrl+Q app block. |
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
`llm-agents.nix`. Its local model catalog (Qwen4/Radiance on 8092, Inkling on
8089/8091) is `assets/pi/models.json`, linked by `home/pi.nix`. `oc -l` /
`nypi -l` select Qwen4; `--ink` selects Inkling Unbound. See [radiance](radiance.md)
and [inkling](inkling.md).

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
↑42k ↓15k 430pp(5.4k) 15tg 66k/1.0M (6.6%) $0.027
```

It drops the built-in `R` (accumulated cache-read) column and the `CH`
cache-hit rate, shows context as used/window tokens with the percentage in
parens, and moves cost to the end. `pp`/`tg` are prompt-processing (prefill)
and token-generation (decode) tokens/s for the most recent assistant response,
in llama.cpp naming: pi stores no durations, so the extension times the stream
— prompt tokens (input + cache-write, cache-read excluded) to the first
token, output tokens from there to the end. `pp(N)`, the number in parens, is
the same span with cache reads counted: whole prompt (prompt tokens, cached
included) over the same time to first token. It only appears when the response
had cache reads and the two differ (a warm 35k prefix plus a 3k tail reads
`430pp(5.4k)`), because the pair is what says whether the wait was a restore
plus a short tail or a slow prefill. Both are closed-loop rates: the
denominator includes the prefix restore, admission/queueing behind other
requests, and step-sharing with them, so a live turn sits well below the
single-stream bench (818-1,090 tok/s on Radiance; a 2-3 stream session shows
400-550). `tg` has no cache term — every generated token (reasoning included)
over first-to-last content chunk — so a decode step shared with another
request's prefill lowers it too. Providers report usage only at the
end of a request, so the rates update when the response completes and the
previous response's numbers stay on screen while the next one streams (they
do not blank out, which on local models means ~15 s of empty line). A response
with no prose (a bare tool call arriving as one chunk) does not overwrite
`tg`, which would otherwise read as an absurd rate like `8015tg`.

`pp` is only shown for models with a localhost base URL (Radiance, Inkling,
lfm-vl). On remote providers the measurement is not prefill: the denominator is
internet RTT plus routing/queueing, and cache accounting is unreliable —
OpenRouter upstreams (notably DeepSeek) often report `cached_tokens` as 0 or
256 for prompts that are ~97% cache hits, which turns a 500k-token prompt with
a sub-second TTFT into hundreds of thousands to millions of `pp`. `tg` is kept
for every provider; it is an end-to-end decode rate, dominated by the model
even when the network adds a little.

The pwd/branch line and other extensions'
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
