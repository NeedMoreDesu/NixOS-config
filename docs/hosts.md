# Hosts vs shared configuration

- `hosts/<name>/` is **machine-specific**:
  - `default.nix` — the composition root: imports the generated hardware
    config, per-host user units, and the shared modules.
  - `hardware-configuration.nix` — generated at install; machine-specific
    mounts and `nixpkgs.hostPlatform`.
  - `bashrc.sh` — per-host shell shim, sourced by `~/.bashrc`. Sets
    `NYX_REPO`/`NYX_HOST`, host box defaults such as `BOX_DEFAULT_PORTS`,
    and sources the relevant `shell/*.sh` (box, nyx, aliases on every host;
    agents + boxxo on nixos). On the headless host `~/.bashrc` itself is
    NixOS-managed — see the boxxo section below.
  - per-host user units such as `kscreen.nix` and `monitor.nix`.
- Nothing auto-discovers hosts. `flake.nix` explicitly maps
  `nixosConfigurations.<name> = mkHost "<name>"`, where `mkHost` builds from
  `hosts/<name>/default.nix`; `specialArgs` adds `hostName = <name>`.
- `home/`, `modules/`, `assets/`, `shell/`, `scripts/` are shared and
  imported by whichever host needs them.

## Adding a host

1. Create `hosts/<name>/` (start from an existing host's `default.nix` and
   generate its hardware config).
2. Add a `mkHost "<name>"` entry in `flake.nix`.
3. Give its `bashrc.sh` the right `NYX_HOST`; its `nyx` builds that key.

## The current host: `nixos`

`hosts/nixos/default.nix` imports the hardware config, `kscreen.nix`,
`monitor.nix`, and the shared modules. It sets `networking.hostName = "nixos"` and
`system.stateVersion = "26.05"` — **never** bump `stateVersion`
(see the comment in the file). Hostname lives here, not in
`modules/networking.nix`. Firewall: on fleet-wide via that module; nixos
opens nothing explicitly — syncthing's `openDefaultPorts` adds 22000/21027
and Tailscale's `openFirewall` adds its WireGuard port (UDP 41641) by
itself.

**Tailscale** is enabled here too (`services.tailscale.enable` +
`openFirewall`), but as a plain **client**: no IP forwarding, no advertised
routes or subnets (`useRoutingFeatures` left at `"none"`). boxxo stays the
exit node; to borrow it from the desktop, `shell/vpn.sh` (sourced by
`hosts/nixos/bashrc.sh` only) wraps it as `vpn on` / `vpn off` —
`vpn on` is `sudo tailscale up --exit-node=boxxo
--exit-node-allow-lan-access`, `vpn off` clears it. Bare `vpn` reports the
selected exit node and prints the peer table; it reads the daemon prefs for
that, because `tailscale status` only marks peers that *offer* an exit node
and never says which one is selected.
Ad hoc, not declarative: the choice lives in `/var/lib/tailscale/` and
nothing here resets it. Auth is one-time after the first switch:
`sudo tailscale up`; the node key lives in `/var/lib/tailscale/` and
survives reboots and rebuilds.

## The second host: `boxxo`

`hosts/boxxo/default.nix` — headless server mini-PC, **192.168.0.10** on
the LAN (DHCP router reservation for MAC `00:a6:2b:cb:45:8b`; no static IP
in the config). Server-shaped subset of the shared modules: boot, locale,
networking, nix, held-packages, plus inline `services.openssh.enable`
(key-only — dedicated `boxxo` ed25519 key, kept separate from
the GitHub key) and user `boxxo` (wheel +
networkmanager). No desktop stack, no audio/bluetooth/printing, no input
remapping (`services.xremap.enable = false` suppresses mkHost's xremap
import warning), no ROCm embeddings, no home-manager (`home/` is the
desktop config), no syncthing, and no llm-agents — integrated graphics,
not an AI server. The fleet-wide firewall accepts SSH (22), the boxxo home
page (80), and Tailscale's WireGuard port (UDP 41641). Dedicated boxxo docs:
[short summary](boxxo_short_summary.md) ·
[exit node](boxxo/exit-node.md) ·
[/data SSD](boxxo/storage.md).

**Landed 2026-12-18**; key-only SSH verified from nixos. The dedicated
`boxxo` ed25519 key is `~/.ssh/id_ed25519_boxxo` on nixos (with a `Host
boxxo` stanza in `~/.ssh/config`), kept separate from the GitHub key.

**Shell init is NixOS-managed** (`system.activationScripts.boxxo-shell-init`
in `hosts/boxxo/default.nix`). Bash reads `~/.bashrc` for interactive
*non-login* shells but `~/.bash_profile` for *login* shells, and NixOS's
generated `/etc/profile` + `/etc/bashrc` never source `~/.bashrc` — so a
plain SSH login would never pick up `hosts/boxxo/bashrc.sh`. The activation
script therefore owns both files and rewrites them on every switch:
`~/.bashrc` loads the shim, `~/.bash_profile` bridges login shells into it.
The nixos desktop host doesn't need the bridge (konsole opens non-login
shells, which read `~/.bashrc` directly). Don't hand-edit the generated
files; edit `hosts/boxxo/bashrc.sh`.

**First deploy** is `scripts/boxxo-setup.sh`, run as root on the booted
boxxo system *after* cloning the repo into the boxxo user's home
(`~/nixos_config`): it locates the repo, generates + stages
`hardware-configuration.nix` for this machine (as the boxxo user, so the
git index stays user-owned), renames any old `/etc/nixos` aside, and runs
the first flake switch from that checkout — no staging copy, no repo
relocation. The switch's activation scripts write the shell files above, so
`nyx` works over SSH with no manual wiring. The first switch needs physical
access — the stock install has no sshd until our config lands.

**From nixos**, the `boxxo` shell function (`shell/boxxo.sh`) ssh's in and
attaches/starts boxxo's zmx session under this terminal's own `ZMX_SESSION`
name (`zmx attach` creates it on demand — nothing to set up on boxxo);
outside a zmx session it degrades to plain `ssh boxxo`.

**Terminal editing over SSH.** boxxo ships `ghostty.terminfo` — the terminfo
entry only, not the terminal — so ncurses apps (nano, vim, emacs) don't die on
the forwarded `TERM=xterm-ghostty` from the ghostty desktop; this host has
neither ghostty nor seance, which is what supplies that entry on nixos. It also
ships `emacs` plus the shared `e='emacs -nw'` alias (`shell/aliases.sh`):
editing in place over plain SSH beats reaching back through TRAMP from the
desktop. boxxo's Emacs config is a clone of the same Prelude fork as the
desktop (`https://github.com/NeedMoreDesu/prelude.git`); the repo is public, so
an anonymous HTTPS clone works — no GitHub key needed, and boxxo's SSH key
stays deliberately unregistered with GitHub.
