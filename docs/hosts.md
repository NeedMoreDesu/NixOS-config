# Hosts vs shared configuration

- `hosts/<name>/` is **machine-specific**:
  - `default.nix` — the composition root: imports the generated hardware
    config, per-host user units, and the shared modules.
  - `hardware-configuration.nix` — generated at install; machine-specific
    mounts and `nixpkgs.hostPlatform`.
  - `bashrc.sh` — per-host shell shim, sourced by `~/.bashrc`; sets
    `NYX_REPO`/`NYX_HOST`, host box defaults such as `BOX_DEFAULT_PORTS`,
    and sources `shell/{box,nyx,agents,aliases}.sh`.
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
by itself.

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
not an AI server. The fleet-wide firewall accepts SSH (22) and nothing
else inbound on this host.

`hardware-configuration.nix` is generated on the machine itself by
`scripts/boxxo-setup.sh` (one-shot first deploy: stages the repo,
generates + stages the hardware config, runs the first flake switch, then
moves the repo to `/home/boxxo/nixos_config` and wires `bashrc.sh` into
`~/.bashrc`). The first switch needs physical access — the stock install
has no sshd until our config lands.
