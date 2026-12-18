# Plan: boxxo — headless server mini-PC host

Status: **in progress — first deploy pending** (written 2026-12-18;
implementation landed, user sign-off given via “move on”; see checklist).

## Problem

New mini-PC with NixOS installed; should become a managed host in this
flake like `nixos`, but server-shaped — no desktop/AI/keyboard stack.

## Evidence

- boxxo's MAC is `00:a6:2b:cb:45:8b` (Shanghai High-Flying Electronics —
  mini-PC vendor). Initially probed at 192.168.0.94: ping OK, ARP
  REACHABLE, no TCP ports open (22/80/443/5353/9222 closed) → sshd not
  running (NixOS does not enable openssh unless the config says so, so
  whatever config boxxo was installed with has no SSH).
- **Canonical address: `192.168.0.10`** — router DHCP reservation
  `00:a6:2b:cb:45:8b` → `192.168.0.10`, applied 2026-12-18 (initial plan
  had `.94`; the reservation landed on `.10`). The machine went to sleep /
  dropped off the network right after the reservation applied, so `.10`
  was not immediately pingable — if remote SSH turns out flaky, consider
  disabling suspend or enabling wake-on-LAN.
- Subnet sweep: only other port-22 listener is 192.168.0.161 — accepts and
  sends no banner, locally-administered MAC; not our box.
- Machine/user name on boxxo: **boxxo** (user decision, 2026-12-18).
- Not an AI server: integrated graphics, no local agents wanted (user
  decision, 2026-12-18) → no llm-agents (opencode/pi), no local model
  services.

## Chosen design

`hosts/boxxo/` + `nixosConfigurations.boxxo = mkHost "boxxo"`, following the
documented adding-a-host procedure (docs/hosts.md).

**Kept (shared, server-appropriate):** `boot.nix` (systemd-boot/EFI),
`locale.nix` (Europe/Dublin, en_IE), `networking.nix` (NetworkManager + tun
for the box sandbox), `nix.nix` (flakes + GC), `held-packages.nix` (hold
overlay). Plus, defined in the host itself: `services.openssh.enable`,
user `boxxo` (wheel + networkmanager, dedicated `boxxo` ed25519
key authorized), lean server packages.

**Dropped (desktop/machine-specific):** `desktop.nix`, `audio.nix`,
`bluetooth.nix`, `printing.nix`, `mac-keys.nix`, `xremap.nix`,
`embeddings.nix` (ROCm), `syncthing.nix` (hardcoded to mika),
`packages.nix` (desktop apps), `home-manager.nix` (`home/` is the desktop
config), `llm-agents.nix` (not an AI server), per-host `kscreen.nix`/
`monitor.nix`, the nixos memlock override.

**Details:**
- `networking.hostName = "boxxo"`, `system.stateVersion = "26.05"` (fresh
  install).
- `mkHost` adds the xremap module to EVERY host → set
  `services.xremap.enable = false` in boxxo to suppress the
  "imported but not enabled" warning.
- `hardware-configuration.nix` is a **placeholder** (must be generated on
  boxxo itself). It fails LOUDLY at eval time (missing-root-filesystem
  assertion) — verified: cannot silently produce an unbootable system.
- `hosts/boxxo/bashrc.sh` sources box/nyx/aliases but NOT agents.sh (no
  agent CLIs on this host).
- Verified from this host: `nix eval` + full toplevel build
  (`nixos-system-boxxo-27.05...`) with a temporary dummy root fs; stub
  removed before commit.

**Risk — seance `file://` input: RESOLVED (2026-12-18, commit 2ccf8c0).**
The fork is pushed — origin = github.com/NeedMoreDesu/seance.git with
`zmx-integration` at the same rev as the local HEAD (3673d0fc). Input now
`git+https://github.com/NeedMoreDesu/seance?ref=zmx-integration&submodules=1`.
Gotcha found en route: the `github:` shorthand does NOT carry submodules —
the first attempt fetched the repo without the ghostty submodule and the
build failed on the missing `ghostty/nix/build-support/gi-typelib-path.nix`.
The explicit `git+https` URL with `?submodules=1` works (ghostty comes from
its public absolute .gitmodules URL, no1msd/ghostty, branch seance-patches).
Full nixos toplevel build verified (exit 0). Tree hash differs from the old
file:// fetch despite the same rev → seance rebuilds once on next `nyx`.

## Exact files

| File | State |
| --- | --- |
| `hosts/boxxo/default.nix` | committed (49f4d11 + llm-agents removal + .10 comment) |
| `hosts/boxxo/hardware-configuration.nix` | placeholder, committed in 49f4d11; regenerate on boxxo (setup script does it) |
| `hosts/boxxo/bashrc.sh` | committed (49f4d11 + agents.sh removal) |
| `flake.nix` | `boxxo = mkHost "boxxo";` committed in 49f4d11 |
| `short_summary.md` | “two configured hosts” line, committed |
| `docs/hosts.md` | boxxo section written |
| `docs/layout.md` | hosts/ + scripts/ rows written |
| `scripts/boxxo-setup.sh` | committed (1627f49 + .10 fix) |
| `modules/networking.nix` | firewall ON fleet-wide (2026-12-18) |

## Open questions (need user input)

1. ~~**Package set**~~ — RESOLVED 2026-12-18: final lean list = git,
   ripgrep, curl, wget, htop, tmux, zmx, vim, nano, tree, file, lsof,
   pciutils, usbutils, dig. zmx (the desktop's tmux-lite) for session
   persistence, tmux kept as fallback; vim+nano for bare-SSH edits —
   comfortable editing goes through TRAMP from the desktop Emacs, so no GUI
   editor lives here. nano-9.3 / zmx-1.0.2 verified in the pinned nixpkgs.
2. ~~**Firewall**~~ — RESOLVED 2026-12-18: user chose firewall ON. Fleet-
   wide `networking.firewall.enable = true` in `modules/networking.nix`;
   boxxo allows 22; nixos opens nothing explicitly (syncthing's
   `openDefaultPorts` auto-adds 22000/21027). Verified via `nix eval`.

> 2026-12-18: both open questions above are resolved — see the entries.
3. ~~**First deploy path**~~ — RESOLVED: user has physical access and will
   carry the repo on a USB stick; `scripts/boxxo-setup.sh` automates the
   first switch (see below).
4. ~~**Addressing**~~ — RESOLVED: DHCP + router reservation, applied
   2026-12-18: `00:a6:2b:cb:45:8b` → **`192.168.0.10`** (canonical).
   Router identified (below).

## Router (investigated 2026-12-18)

- Gateway + DNS: **192.168.0.1** (DNS also 2001:730:3ec2::10/11, RDAP:
  Liberty Global / LGI-CORE).
- Web UI: http://192.168.0.1 (HTTPS too, HTTP/2), lighttpd + Vite SPA,
  REST API under `/rest/v1/`, languages en/nl/fr/de/it/pl/sk.
- Firmware: shared Liberty Global router UI (brand styles ziggo/upc/
  virgin_media/sunrise/yallo/munro/lumina). Model strings in the bundle:
  CH7465LG → style "mv1", F3896LG/F3897LG → "mv2+", F5685LGE/LGB → "mv3".
- DHCP reservation EXISTS in the UI (bundle has `reservedIP` form controls
  + "DHCP settings"): DHCP settings page → reserved IP, MAC → IP.
- Reservation applied 2026-12-18: `00:a6:2b:cb:45:8b` (mini-PC) →
  `192.168.0.10`.

## First-deploy script: `scripts/boxxo-setup.sh`

Run as root on the booted installed boxxo system, from the USB stick:
`sudo bash /media/usb/nixos_config/scripts/boxxo-setup.sh [repo-dir]`.
Steps: locate repo (arg/$PWD/auto-search /media,/run/media,/mnt) → copy to
/root/nixos_config + restore exec bits from git index (FAT sticks lose
them) → `nixos-generate-config --show-hardware-config` into
hosts/boxxo/ + git-add (flake sees staged; nix-shell fallback for missing
git/nixos-generate-config on a bare system) → rename old /etc/nixos aside →
`NIX_CONFIG=... nixos-rebuild switch --flake /root/nixos_config#boxxo` →
move repo to /home/boxxo/nixos_config (chown boxxo:users) + wire
hosts/boxxo/bashrc.sh into ~/.bashrc → print ssh endpoint. NOT for the
live ISO (switches the RUNNING system); re-running aborts rather than
clobbering.

## Checklist

- [x] Probe 192.168.0.94 (up, no sshd)
- [x] `hosts/boxxo/` skeleton + `flake.nix` entry (49f4d11)
- [x] Verify eval + full toplevel build from this host (stub root fs)
- [x] Drop llm-agents (user: not an AI server)
- [x] Open questions — 1: lean list stands (“move on”); 2: RESOLVED —
      firewall ON fleet-wide (2026-12-18)
- [x] (done 2026-12-18) seance input → `git+https://github.com/NeedMoreDesu/seance?ref=zmx-integration&submodules=1` (2ccf8c0)
- [x] `scripts/boxxo-setup.sh` written + syntax-checked (staged)
- [x] Commit llm-agents removal + short_summary/docs updates (2026-12-18)
- [x] docs/hosts.md: boxxo section; docs/layout.md: hosts/ rows (2026-12-18)
- [x] User: router DHCP reservation 00:a6:2b:cb:45:8b → 192.168.0.10
      (applied 2026-12-18)
- [ ] User: run boxxo-setup.sh on boxxo from the USB stick (first switch)
- [ ] Verify SSH from this host (`ssh boxxo@192.168.0.10`)
- [ ] On landing: plan file deleted (durable state lives in docs/hosts.md)