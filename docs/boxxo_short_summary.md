# boxxo — short summary

Quick reference for **boxxo**, the fleet's headless server mini-PC. This is the
elevator pitch; deep dives live in [`docs/boxxo/`](boxxo/) and the
host-inventory view is in [hosts](hosts.md). The config is
`hosts/boxxo/default.nix`, commented in place.

## What it is

A headless mini-PC at **192.168.0.10** on the LAN (DHCP router reservation for
MAC `00:a6:2b:cb:45:8b`; no static IP in the config). Server-shaped subset of
the shared modules — boot, locale, networking, nix, held-packages — plus
`openssh`. No desktop stack, no audio/bluetooth/printing, no input remapping,
no ROCm embeddings, no home-manager, no syncthing, no llm-agents (integrated
graphics — not an AI server).

## What it's for

- **Headless access.** Key-only SSH with a dedicated `boxxo` ed25519 key (kept
  separate from the GitHub key, so a boxxo-side leak can't reach GitHub).
  Reachable from the LAN and, via Tailscale, from anywhere.
- **Tailscale exit node.** boxxo advertises itself as a Tailscale exit node;
  tailnet peers route their internet through it, and its egress is a **NordVPN**
  (NordLynx) tunnel rather than the home LAN. Exit-node clients can't see LAN
  devices. → [exit node](boxxo/exit-node.md)
- **Tailscale mesh VPN.** `services.tailscale` gives boxxo a stable tailnet
  identity and remote reachability with no public inbound.
- **`/data` file server (WebDAV).** The second SSD is shared over WebDAV on
  the tailnet — port 8080, opened on `tailscale0` only — with per-user,
  per-folder read/write access decided by each client's Tailscale identity
  (no passwords, no keys), and every mutation audit-logged with the client's
  IP and tailnet login. → [storage](boxxo/storage.md)

## Secrets live outside git

Everything sensitive — today the NordVPN tunnel config, more later — lives under
**`/home/boxxo/secrets/`** on boxxo itself, never in the repo or the Nix store.
The NordVPN file is `/home/boxxo/secrets/nordvpn/nordvpn.conf` (chmod 600). Back
that directory up — it's the one thing you can't recreate from the repo — and the
machine is fully reproducible.

## Firewall & persistence

The fleet-wide firewall accepts SSH (22), boxxo's home page (80), and
Tailscale's WireGuard port (UDP 41641). The exit-node stack is declarative and
survives reboots with no manual steps — see [exit node](boxxo/exit-node.md) for
the verification checklist. boxxo also runs nginx serving a placeholder home
page (`http://<boxxo-tailscale-ip>/`) — the seed for a future home/dashboard
page, and the quickest way to confirm the tailnet path works.

## Where things live

| Thing | Where |
| --- | --- |
| Config | `hosts/boxxo/default.nix` |
| Host inventory, first deploy, shell init | [hosts](hosts.md) |
| Exit node (NordVPN over Tailscale) | [boxxo/exit-node](boxxo/exit-node.md) |
| Second SSD / `/data` data drive | [boxxo/storage](boxxo/storage.md) |
| Secrets (not in git) | `/home/boxxo/secrets/` on boxxo |
