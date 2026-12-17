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
| `rustc`, `cargo`, `rustfmt`, `clippy`, `rust-analyzer` | Rust toolchain for the Godot->Tauri migration. Store toolchain, not rustup (`~/.rustup` is masked/ephemeral inside boxes); the `~/.cargo` caches are box-allowlisted. |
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
| `wine` (wow64 full) + `winetricks` | Running Windows `.exe`s (JRPG exes etc.): one `wine` binary for both 32- and 64-bit exes — plain `pkgs.wine` in this nixpkgs is a 32-bit-only build. 32-bit GL/Vulkan + Pulse audio already enabled via the Steam module; `winetricks` for prefix deps (e.g. `cjkfonts` if Japanese text is tofu). |
| `zmx` | Session attach/detach (tmux-lite, Zig). Served at the held version while listed in `scripts/held-packages.nix`. See [pins](pins.md). |
| `seance` | From the seance flake input, not nixpkgs. See [seance](seance.md). |

`pkgs.system` is deprecated; `modules/packages.nix` derives
`hostSystem = pkgs.stdenv.hostPlatform.system` (flake outputs are still keyed
by the plain system string). See [rebuild](rebuild.md#nix-evaluation-gotcha-pkgssystem).

## Tauri dev shell (`nix develop .#tauri`)

The Godot->Tauri 2 + Svelte migration (LanguageLearningMagic) builds its
Tauri native deps inside the flake's `tauri` devShell, not in
`systemPackages`: system packages ship only the `out` output (no `.pc`
files, no headers), and nixpkgs' pkg-config wrapper sets `PKG_CONFIG_PATH`
only via its setup hook inside a build environment -- a bare `cargo tauri
build` against system packages fails with "Package webkit2gtk-4.1 was not
found". The shell provides `webkitgtk_4_1` (the `webkit2gtk-4.1` +
`javascriptcoregtk-4.1` modules Tauri 2's wry needs; nixpkgs dropped the old
`webkit2gtk*` names), `gtk3`, `libsoup_3`, `librsvg`, `openssl`, `glib`,
`glib-networking` (webview TLS) plus the rust/node toolchain (same store
paths as the system profile). From another checkout:
`nix develop /home/mika/nixos_config#tauri`. If the project grows its own
flake, the shell moves there.

The Android toolchain (`jdk`, `androidsdk`, `android-tools`) is deliberately
**not** installed yet -- it is Phase 4 of the migration. `androidsdk` pulls a
chain of unfree packages (`android-sdk-cmdline-tools`,
`android-sdk-platform-tools`, and version-named platform-tools zips) behind
Google's SDK license, which nixpkgs gates on
`nixpkgs.config.android_sdk.accept_license`, so adding it is a deliberate
license decision for when Phase 4 starts. When that happens: SDK components
install into a writable SDK root via `sdkmanager --sdk_root=...` (host-side,
one-time), Android rust targets need `rustup target add` on the host, and the
default box has no `/dev/bus/usb`, so adb device work is a host or `box -u`
step.

## LLM CLIs (`modules/llm-agents.nix`)

Adds the numtide binary cache (substituter) and installs `opencode` and
`pi` (a terminal-based coding agent with multi-model support) from
`llm-agents.nix`. Its local model catalog (Qwen4/Radiance on 8092) is
`assets/pi/models.json`, linked by `home/pi.nix`. `oc -l` /
`nypi -l` select Qwen4. See [radiance](radiance.md).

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
↑3k ↓3193 458p 6.9/6.9s 31d 104s 45k/128k (35%) $0.00
```

It drops the built-in `R` (accumulated cache-read) column and the `CH`
cache-hit rate, shows context as used/window tokens with the percentage in
parens, and moves cost to the end. `p`/`d` are prefill and decode tokens/s for
the most recent assistant response — llama.cpp's `pp` (prompt processing) and
`tg` (token generation) cut to one letter each, since the line is dense; this
doc and the bench tables keep the engine's longer names. pi stores no durations, so the extension times the stream
— prompt tokens (input + cache-write, cache-read excluded) to the first
token, output tokens from there to the end.

A local llama.cpp/Radiance server reports both rates itself in the `timings`
object on every response, and that is preferred: `p` becomes
`prompt_per_second` (tokens computed over compute time, cache hits excluded),
`d` becomes `predicted_per_second`. The extension reads `timings` off the
provider stream (`provider_stream_event`) and falls back to its own
measurement when the transport does not expose it.

`6.9/6.9s` is the engine's decomposition of the wait: **seconds of prefill
compute / seconds to first token**, from `prompt_ms` and `ttft_ms`. The gap
between the two is everything that was not prefill — prefix-cache restore,
admission queueing behind another request, step-sharing with it. A cold
compaction reads `59/59s` (all compute); a turn queued behind one reads
`8.2/10.6s` (2.4 s of wait). `31d 104s` is the decode rate and the seconds
it ran (`predicted_per_second`, `predicted_ms`), so the whole turn's time is
on the line: 6.9 s to the first token, then 104 s generating. That also makes
`p` a real compute rate rather than a tokens-per-second-of-wait figure, so it
stays comparable with the single-stream bench (818-1,090 tok/s on Radiance)
instead of collapsing to 400-550 when other requests are in flight. Providers report usage only at the
end of a request, so the rates update when the response completes and the
previous response's numbers stay on screen while the next one streams (they
do not blank out, which on local models means ~15 s of empty line). A response
with no prose (a bare tool call arriving as one chunk) does not overwrite
`d`, which would otherwise read as an absurd rate like `8015d`.

Against Radiance specifically (port 8092), the wait itself is visible while a
response streams: the extension adds `timings_per_token` (the engine's
`timings` on every chunk) and `return_progress` (prefill progress chunks) to
every request, and tags it with the pi session's name or id (`session_id`),
which the engine echoes per request on `/stats` and shows on its dashboard —
so the numbers belong to this session even when other sessions share the
server. The speed segment then updates live (~4 Hz), with the seconds in
`compute/wait` form at every point: during prefill `455p 1.3k/2.6k
2.7/2.9s` — the average of the last few prefill batches (a batch is 4096
tokens, ~9 s cold, so a batch count is the honest window here), the progress
on the computed part of the prompt, and the engine's prefill clock (interpolated between batch reports) over the total wait since the request started, the gap being queueing and admission. The engine's progress `processed` field counts the cached prefix as resolved at admission, so the display subtracts `cached` — otherwise the admission chunk alone reads as an absurd rate like `50000p`. Once decoding `447p 5.8/5.9s 63d 1.2s`: the engine's pair stays frozen on screen, rates average the last five seconds of decode-step deltas (the engine's own per-chunk rates are averages since the request started, which lag the current speed), and the decode seconds count from the first token. The previous response's decode numbers stay on screen during a chained request's prefill until the new request's first token, then reset.
On completion the same windowed rates are kept, paired with the engine's
`prompt_ms`/`ttft_ms`/`predicted_ms`; the client-side measurement above is
not used on Radiance at all — a response whose engine reported no timings
keeps the last response's rates. Any other endpoint (lfm-vl, remote
providers) keeps the `message_end` behavior above unchanged.

`p` is only shown for models with a localhost base URL (Radiance,
lfm-vl). On remote providers the measurement is not prefill: the denominator is
internet RTT plus routing/queueing, and cache accounting is unreliable —
OpenRouter upstreams (notably DeepSeek) often report `cached_tokens` as 0 or
256 for prompts that are ~97% cache hits, which turns a 500k-token prompt with
a sub-second TTFT into hundreds of thousands to millions of `p`. `d` is kept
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
