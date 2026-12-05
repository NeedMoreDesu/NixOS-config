# Seance

`seance` is a scrolling GTK4/libadwaita terminal multiplexer that tracks AI
coding agents (MIT, Zig 0.16). It comes from the `seance` flake input, **not**
nixpkgs: `seance.packages.${pkgs.stdenv.hostPlatform.system}.seance`
(`modules/packages.nix`), built against our nixpkgs via
`inputs.nixpkgs.follows`.

## Config

`home/seance.nix` symlinks `~/.config/seance/config.toml` to
`assets/seance/config.toml`.

Keybinds are **Nix policy**:

| Binding | Action |
| --- | --- |
| Cmd+T | `new_column` (vertical split) |
| Cmd+Shift+T | `new_tab` (via xremap `Ctrl+Shift+Alt+T`) |
| Cmd+Shift+Up / Cmd+Shift+Down | `prev_tab` / `next_tab` (= Ctrl+Shift+Tab / Ctrl+Tab) |
| Cmd+Shift+N | `new_window` (via xremap `Ctrl+Shift+Alt+N`) |
| Cmd+Q | `quit_app` (= Ctrl+Shift+Q) |
| Ctrl+Shift+N | New workspace |
| Ctrl+Alt+N | New window |

Seance has no `Ctrl+Shift+T` left for a tab: that combo is `new_column`, so
`new_tab` is parked on `Ctrl+Shift+Alt+T` (otherwise unused in seance) and
Cmd+Shift+T in the xremap terminal block emits it. Everything else about tabs
still comes from the tab-bar plus button/palette.

Seance's Settings window **replaces the symlink** when it saves
(temp+rename), so GUI edits are not persistent policy — change
`assets/seance/config.toml` instead.

## zmx

Seance's cleanup shortcuts end in `zmx kill`. zmx 1.0.1 aborted on daemon
shutdown, which held it at 0.8.1 until 2026-12-05; it now follows nixpkgs
(1.0.2, which carries the fix). See [pins](pins.md#why-zmx-was-held-2026-11-14--2026-12-05).

## Keyboard

The `seance` app id is part of the REMAX login sweep
(see [plasma](plasma.md#login-maximize-sweep-homekwin-remaxnix)) and has a
terminal keymap block in xremap (see [keyboard](keyboard.md)).

## Sandbox

Boxes launched from a seance pane inherit `SEANCE_SOCKET_PATH`/`ZMX_SESSION`.
Default mode masks the sockets (safe); `BOX_GUI=1` exposes them and lets the
box drive the host seance/zmx. See
[sandbox](sandbox.md#inherited-seancezmx-env-2026-11-21).
