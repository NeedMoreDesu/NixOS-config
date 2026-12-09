# Plasma desktop and session

Plasma 6 + SDDM (Wayland, HiDPI on) are enabled in `modules/desktop.nix`.
XKB layouts live there too; see [keyboard](keyboard.md) for the input stack
and the KWin shortcut policy.

`home/plasma.nix` declares the whole desktop through `programs.plasma`:
panel, top bar, dock pins, widgets and shortcuts. plasma-manager writes the
config and a desktop script (`xdg.dataFile plasma-manager/data/*.js`) which
is run at login autostart or by `nyx -k`; the switch's own activation cannot
touch the session bus (see [rebuild](rebuild.md)). GUI pin/drag changes are
lost on the next `nyx`.

## Wallpaper

Declared as `programs.plasma.workspace.wallpaper`
(`assets/wallpaper.jpg`, 4K, fill mode `preserveAspectCrop`, applied by the
priority-3 `wallpaper_picture` desktop script after the priority-2 panels
script). Two non-obvious requirements:

**The image must be GC-rooted.** The option gets a **string**, not a path
literal:

```nix
wallpaper = "${config.xdg.dataHome}/wallpapers/wallpaper.jpg";
```

with `xdg.dataFile."wallpapers/wallpaper.jpg".source = ../assets/wallpaper.jpg`.
A path literal (`../assets/wallpaper.jpg`) stringifies to
`/nix/store/<flake-git-source>/assets/wallpaper.jpg`: nothing in the built
system references that store path, so `nyx`'s `nix-collect-garbage` deletes
it right after the switch and Plasma falls back to the default wallpaper
(2026-12-05 — the first attempt used the path literal and was already dead
by the time `nyx -k` applied it). The XDG data copy is GC-rooted by the
home-manager generation.

**The appletsrc deletion is disabled.** Plasma 6 keeps the per-desktop
wallpaper in `~/.config/plasma-org.kde.plasma.desktop-appletsrc`, and
plasma-manager's panels desktop script normally deletes that file first to
stop it growing (upstream issue #76). After the wipe, a wallpaper written by
a desktop script is not repainted by the running plasmashell (the wallpaper
item keeps its old pixmap until it is recreated at login), so the desktop
shows the look-and-feel default regardless of what the config says — the
original "my wallpaper keeps reverting" symptom. `home/plasma.nix` therefore
forces the panels script's `preCommands` to `""`. Trade-off: stale applet
config groups accumulate in the file over panel changes; prune it by hand
while plasmashell is stopped if it ever grows.

## Left panel

- The `keyboardlayout` widget is **standalone**, with `displayStyle=flag`.
  Tray-nested widgets cannot be configured: plasma-manager's
  `items.configs` is dead code upstream (issue #504).
- The tray **duplicate** of `keyboardlayout` (2026-11-09): plasmashell's
  `PlasmoidRegistry` auto-nests every applet whose metadata has
  `EnabledByDefault` + `X-Plasma-NotificationAreaCategory`
  (`keyboardlayout` = Hardware), regardless of panel declarations. GUI
  removal never sticks. Exclusion is declared via `systemTray.items.extra`
  — the `extraItems` list, now a 17-item allowlist **without**
  `keyboardlayout`; `knownItems` still lists it, which keeps the registry
  from re-adding it at login.
- Dock pins (`iconTasks` `launchers`) are declared in the panel:
  `seance → librewolf → sourcegit → emacs → thunderbird`. Pin real
  `.desktop` names — `preferred://browser` failed.
- The task list is global: `showTasks.onlyInCurrentDesktop = false` and
  `onlyInCurrentActivity = false`, so running apps stay in the dock on every
  virtual desktop/activity.

## Emacs launcher and single daemon

`home/emacs.nix` writes an `emacs.desktop` into
`~/.local/share/applications` (XDG_DATA_HOME, which outranks the stock entry
from the emacs package in the per-user profile) so its Exec is
`/etc/profiles/per-user/mika/bin/emacs-gui %F`: one launcher, one daemon, a
new frame per click. The Exec uses the profile path (not the store path) so
KDE's ksycoca cache keeps working across rebuilds. The launcher starts
`emacs --daemon` on first use (no systemd unit).

The client is tracked (plain `emacsclient -c`, no `-n`), so `C-x C-c` only
deletes that client frame and the daemon stays alive for the next click.
With `-n` the nowait frame is not tracked as a client and `C-x C-c` on the
last frame kills the daemon (or wedges it in a save prompt). The client
process stays in the foreground for its frame's lifetime; that is normal
and does not hold the launcher lock.

It also heals a broken daemon: if a running daemon cannot create a
window-system frame (typically one started at login before
XWayland/Wayland was ready) or stops responding, it is killed and
restarted from the current graphical environment, then the frame is retried
once. If an old launcher is stuck holding the launcher lock (for example
while waiting on a wedged daemon), it is killed and replaced. A tty
fallback is refused, since this machine only uses graphical frames. Activity
and errors go to `${XDG_STATE_HOME:-$HOME/.local/state}/emacs-gui.log`. The
launcher does not use `emacsclient -a ""`: Emacs 31.1's emacsclient
segfaults in that path (`execvp(NULL)` when the alternate editor is empty
and no file arguments are given; fixed upstream after 31.1).

The stock `emacsclient.desktop` carries the same `StartupWMClass=Emacs`, so
KDE could bind the frame to that entry and spawn a second task icon. It is
shadowed in the same directory too: `NoDisplay=true` plus an impossible WM
class (`emacsclient-hidden`), so it can never claim a window. The dock pin
is declared last and the task manager groups by program name.

KDE caches desktop entries: after a rebuild run `kbuildsycoca6` (or relogin)
if the menu/pin still shows the old entry. Emacs is XWayland, so the frame's
`WM_CLASS` is `emacs`/`Emacs`; verify with `xprop WM_CLASS`.

## Top bar

A thin (30px) panel at the top (2026-11-14):

- **One** `org.kde.plasma.systemmonitor` widget shows related stats as
  grouped rows (2026-11-21):

  | Row | Sensors | Example |
  | --- | --- | --- |
  | CPU | `cpu/all/usage` + `cpu/all/maximumTemperature` | `CPU 12% 55 °C` |
  | GPU | `gpu/gpu0/usage` + `gpu/gpu0/usedVram` + `gpu/gpu0/totalVram` + `gpu/gpu0/temperature` | `GPU 7% 3.2 / 15.9 GiB 41 °C` |
  | iGPU | `gpu/gpu1/usage` + `gpu/gpu1/usedVram` + `gpu/gpu1/totalVram` | `iGPU 0% 53 / 512 MiB` |
  | RAM | `memory/physical/used` + `memory/physical/total` | `RAM 8.7 / 30.5 GiB` |
  | ↓/↑ | `network/all/download` + `network/all/upload` | `↓ 1.2 MiB/s ↑ 0.3 MiB/s` |
  | R/W | `disk/all/read` + `disk/all/write` | `R 4.0 MiB/s W 2.0 MiB/s` |
  | DSK1 | `disk/<root-fs-UUID>/usedPercent` (internal SSD #1 / root fs space used, **not** load) | `DSK1 50%` |

  On this host `gpu0` is the discrete Navi 48 (RX 9070) and `gpu1` is the
  Granite Ridge iGPU; the GPU row deliberately uses `gpu0` and the iGPU row
  uses `gpu1` so usage and VRAM all refer to the same device. Used/total pairs are the
  preferred RAM/VRAM format; the face shows the single value if a total is
  unavailable. Verify sensor IDs live:
  `qdbus --literal org.kde.ksystemstats1 /org/kde/ksystemstats1 allSensors`.

  The DSK1 row is **one** disk, the internal SSD, whose sensor ID is the
  root filesystem's `disk/<fs-UUID>/usedPercent` — here
  `disk/640474f5-42cd-4714-a700-5becf9edfd85/usedPercent`, the ext4 UUID of
  `nvme0n1p2` (label `root`, the only internal SSD).
  Don't use `disk/all/usedPercent`: ksystemstats sums *every* mounted local
  filesystem there, so the 3.6 TiB removable `sda` and its veracrypt `dm-1`
  turned the number into a compound of unrelated volumes (this was the
  original `DSK` row). The whole-device entries (`disk/nvme0n1`) only carry
  I/O rates + size — no `usedPercent` — hence the UUID key. ksystemstats
  keys mounted filesystems by their filesystem UUID, so the ID survives
  reboots but must be re-derived after a reformat:
  `lsblk -o NAME,UUID,LABEL,MOUNTPOINT` (or read `allSensors` and pick the
  entry named `root`).

- Then `org.kde.plasma.marginsseparator` (2026-11-21), then the
  `org.kde.mika.btbattery` applet: connected Bluetooth charge per
  device as type+value, e.g. `Battery: K 100% M 100% H 90%`. It asks
  `contents/tools/bt-battery.sh` for `TYPE<TAB>PCT<TAB>NAME` lines and
  intersects `bluetoothctl devices Connected` with UPower
  (`serial`/`native-path` == MAC; wired HID keyboards stay out), with a
  BlueZ Battery1 fallback. 30s refresh. Source:
  `assets/plasma/plasmoids/org.kde.mika.btbattery/`.
- Then a `panelSpacer` and a right-aligned `digitalClock` with custom date
  format `dd MMM yyyy`.

`displayStyle` is **not** the stock ksysguard `textonly` face. It is the
local fork `assets/plasma/ksysguard/sensorfaces/org.kde.mika.mutedtextonly`
(installed via `xdg.dataFile`) because:

- stock `textonly` pins label/value text to the theme's bright color;
- ksystemstats publishes only instantaneous 500ms rates.

The fork draws text in muted gray (`#a8a8a8`), groups related sensors into
one row, and keeps a 10s rolling average for the four network/disk **rate**
rows (suffixes `/download`, `/upload`, `/read`, `/write`); percentages stay
live. A sensor with no grouping suffix (e.g. the DSK1 `usedPercent`) stays
in its own row with its own label. Used/total pairs (`*/used` + `*/total`,
`*/usedVram` + `*/totalVram`) render as one `used / total` value. The colored indicator is one per row (not
one per sensor); the face defaults `groupSensors` to true, and the top bar
sets `groupSensors = true` and `showIndicators = true` in the face's
`General` config group via plasma-manager's `systemMonitor.settings`. Sensor
colors are the dim indicator accents, one distinct hue per row.

Sensor IDs must be the ksystemstats paths. Verify live:

```
qdbus --literal org.kde.ksystemstats1 /org/kde/ksystemstats1 allSensors
```

(needs `--literal`; qdbus without it cannot print the hash type).
plasma-manager's `systemMonitor` module requires `color` + `label` on
**every** sensor (no defaults upstream).

## Scaling (`hosts/nixos/kscreen.nix`)

The host unit forces 200% on `HDMI-A-1` via
`kscreen-doctor output.HDMI-A-1.scale.2` and `kwinrc Xwayland.Scale=2`.

## Login maximize sweep (`home/kwin-remax.nix`)

`assets/kwin-remax/remax.js` is loaded at login via KWin Scripting D-Bus by
the `kwin-remax` user unit.

It touches **only** the REMAX app-id list (currently `seance`), Normal
windows, once each:

- force-maximizes arrivals — Wayland session restore drops the maximize
  flag; and
- re-applies maximize so geometry is computed after struts/kscreen settle.

It matches on `resourceClass` (this KWin build has **no** `appId` property —
reads `undefined`), and self-unloads after ~20s.

## Seance

The terminal multiplexer's keybinds and config symlink are described in
[seance](seance.md).

## Debugging notes

### 4K scaling at 200%

`kdeglobals ScaleFactor` does nothing on Wayland; kscreen owns per-output
scale. `hosts/nixos/kscreen.nix` re-asserts via an on-login user unit
(`kscreen-doctor output.HDMI-A-1.scale.2` + `kwinrc Xwayland.Scale=2`). If
the Display KCM shows a different %, the kscreen profile is winning — adjust
in the GUI or in the service.

### Wayland session restore drops maximize state (2026-11-09)

Login restores windows (positions; X11-SM apps like Emacs even with max=3)
but Wayland clients come back **unmaximized**. Seance arrived `max=0` out of
place at every login, invisible to the original remax sweep (that only
toggled windows already maximized; nothing "remembers" seance's state between
logouts).

Fix: the REMAX app-id list in `assets/kwin-remax/remax.js` (see above). A
blanket re-max was dropped 2026-11-09 — unlisted windows place fine on their
own.

To inspect window state live: load a dump script via

```
qdbus org.kde.KWin /Scripting org.kde.kwin.Scripting.loadScript <file> <unique-name>
```

then run it; `print()` lands in `journalctl --user` under `kwin_wayland`.
Use a **unique** plugin name per probe (same name twice = `loadScript -1`).
Properties: `resourceClass`/`desktopFileName` work; `appId` reads
`undefined` even though the docs advertise it.

### Login autostart race breaks panels and apps (2026-11-21)

KDE 6.8's `xdg-desktop-autostart.target` can start before plasmashell has
published the session display environment. Symptoms: KeepassXC /
DiscoverNotifier / `plasma-fallback-session-restore` abort with "no Qt
platform plugin could be initialized" (their systemd units have no
`WAYLAND_DISPLAY`/`DISPLAY`), and plasma-manager's panels script fails its
qdbus call after removing the existing panels, so Plasma is left without the
declared panel (it showed the default bottom panel at the time, when the
script still also deleted `plasma-org.kde.plasma.desktop-appletsrc`; that
deletion is now disabled, see [Wallpaper](#wallpaper)). The stamp
`~/.local/share/plasma-manager/last_run_desktop_script_panels` is absent
when that happens.

Fix: `home/plasma.nix` installs
`~/.config/systemd/user/xdg-desktop-autostart.target.d/10-wait-for-plasma.conf`,
ordering the whole autostart target after `plasma-plasmashell.service` (and
KWin/ksmserver). `nyx -l` also runs the plasma-manager runner before logging
out, so a changed layout is stamped in a healthy session. To repair a lost
layout in a running session: `~/.local/share/plasma-manager/run_all.sh`.

### Panel applet width from a compact representation (2026-11-16)

The panel sizes an applet from the Layout attached properties of the
compactRepresentation's **root** item, not from its `implicitWidth`
(libplasma `AppletQuickItem::connectLayoutAttached`). With async data the
first width is 0, and a centered row then spills over the left neighbour.
Bind `Layout.minimum/preferred/maximumWidth` to the content's
`implicitWidth` (plus `implicitWidth` for good measure) and anchor the
content left.

### Top-left still opened Overview with all hot corners "None" (2026-11-16)

`[ElectricBorders]` only maps the legacy built-in actions. Effects register
screen edges separately from their own config group, and the Overview
effect's kcfg defaults `[Effect-overview] BorderActivate` to
`ElectricTopLeft`. Pin it to `ElectricNone` (`9`) — see
[keyboard](keyboard.md#kwin-shortcuts-homeplasmanix).

### Keyboard KCM

The KDE Keyboard KCM can wipe NixOS-managed XKB options. See
[keyboard](keyboard.md#kde-keyboard-kcm-hijacks-xkb-options-2026-11-08).
