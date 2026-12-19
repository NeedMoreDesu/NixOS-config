# boxxo: service containers + health monitoring

Status: **not implemented, open questions pending** (2026-12-19). This file is
transient work state: when the design lands, move the durable behavior and
current state into the matching `docs/` page (the boxxo section of
`docs/hosts.md`, or a new `docs/boxxo-services.md`) and delete this file. Do
not treat it as documentation.

## Background: what boxxo is today

`hosts/boxxo/default.nix` — headless server mini-PC, 192.168.0.10 (DHCP
reservation), NVMe root (ext4, no swap), AMD. Server-shaped subset of the
shared modules (boot, locale, networking, nix, held-packages) plus
`services.openssh.enable` (key-only, dedicated boxxo key) and user `boxxo`
(wheel, networkmanager). Fleet firewall is on; boxxo accepts **22 and nothing
else** inbound. No desktop, no home-manager, no llm-agents.

Lean toolset already in `environment.systemPackages`: `git ripgrep curl wget
htop tmux zmx vim nano emacs ghostty.terminfo tree file lsof pciutils usbutils
dig`. `nix.gc` + `nix.optimise` weekly (`modules/nix.nix`).

So the basics are covered. Two gaps: (a) no system-health monitoring or
alerting, (b) no container strategy for running services under strict
boundaries.

## Problem

1. **No health/alerting.** boxxo has `htop` (interactive only) but nothing
   that watches disk/temperature/load over time, nothing that notifies on
   failure, and no web view. The things that kill a 24/7 headless server — a
   dying disk (SMART), overheating, a full root fs — are all silent today.
2. **No service runtime with boundaries.** The intended workload (owner's
   words): "services, third party services, alongside with services that
   maintain my userdata. So it should have strict boundaries." Nothing
   containerized or sandboxed exists yet; everything would run as the `boxxo`
   user or root with no isolation.

## Evidence / what is verified (pinned nixpkgs `23bf3288`, 2026-12-16)

The nixos.wiki "NixOS_Containers" page is Cloudflare-gated (curl returns a JS
challenge), so everything below was confirmed against the pinned nixpkgs
source, not memory:

- **Declarative NixOS containers exist**: `containers.<name>` is an
  "attribute set of (submodule)"
  (`nixos/modules/virtualisation/nixos-containers.nix`). Per-container
  options: `config`, `autoStart`, `restartIfChanged`, `privateNetwork`,
  `bindMounts` (`mountPoint`/`hostPath`/`isReadOnly`), `privateUsers`,
  `allowedDevices`, `ephemeral`, `enableTun`, `forwardPorts`
  (`hostPort`/`containerPort`), `hostAddress`/`localAddress`, `tmpfs`,
  `flake`/`pkgs`/`specialArgs`. These are systemd-nspawn **full-NixOS system
  containers** (shared kernel; see `boot.isNspawnContainer`) — lightweight
  VM-ish boxes, each a whole NixOS config.
- **OCI containers exist**: `virtualisation.oci-containers` with `backend` +
  `containers`; `virtualisation.docker.enable` and
  `virtualisation.podman.enable` are both present.
- **First-class monitoring modules** in `nixos/modules/services/monitoring/`:
  `netdata.nix`, `beszel-agent.nix`, `beszel-hub.nix`, `smartd.nix`,
  `scrutiny.nix`, `uptime-kuma.nix`, `grafana.nix`, `prometheus/` (with
  `alertmanager.nix`, `alertmanager-ntfy.nix`, `exporters/`), `glances.nix`,
  `sysstat.nix`, `monit.nix`, `vnstat.nix`, `alerta.nix`. Notably:
  - `services.beszel.agent`: `openFirewall` (default port 45876) and a
    `smartmon` option ("include ... for disk monitoring and add the agent to
    the disk group").
  - `services.beszel.hub`: the "Beszel Server Monitoring Web App"
    (host/port options).
  - `services.smartd`: per-device monitoring + email/wall/xmessage
    notifications (recipient option).
  - `services.uptime-kuma`: `appriseSupport` for notifications.
  - ntfy bridges exist: `alertmanager-ntfy.nix`, `grafana-to-ntfy.nix`.

## Goals / constraints

- Declarative, in-repo, reproducible — every service/monitor defined in Nix,
  no hand-built state on the box.
- Strict boundaries: each service isolated (dedicated user, its own storage,
  its own network); no service can read another's data or the host's home.
- Health = **visual + notifications**. "A webpage that sends notifications"
  beats a pile of CLIs — but keep a minimal CLI fallback for when the network
  or dashboard is down.
- Preserve the security posture: boxxo stays SSH-first; no new inbound ports
  to the world. Dashboard/agent exposure is LAN-only or SSH-tunneled.
- No Proxmox (hypervisor reimage — orthogonal to a dedicated NixOS server).
  No Docker-by-hand (oci-containers/Podman instead).
- Lean: boxxo is a mini-PC; prefer low-footprint monitors.

## Chosen design (provisional — gated by Open questions)

### Part A — baseline tooling + health monitoring (mostly unblocked)

- **Baseline packages** (add to boxxo `environment.systemPackages`): `btop`
  or `glances` (interactive glance), `ncdu`/`duf` (disk usage), `iotop`,
  `bandwhich`/`bmon` (network), `sysstat` (historical `sar`), `lm_sensors`
  (temps; run `sensors-detect` once), `nvme-cli`.
- **Disk-failure notification (unconditional):** enable `services.smartd`
  against the NVMe device with a notification channel (channel is open; email
  needs a local MTA, push via ntfy/Telegram is cleaner). Highest-value single
  health item.
- **Visual health + alerts (tier is open):**
  - Lightweight/pretty: `services.beszel.agent` (boxxo) +
    `services.beszel.hub` (web UI; on boxxo LAN or on the desktop), or
    `services.netdata` (single service, real-time web UI + built-in alerts).
  - Standard/flexible: `services.prometheus` +
    `services.prometheus.exporters.node` + `services.grafana` + alertmanager
    (+ ntfy bridge). Heavier, more config, best long-term graphs.
  - Optional add-ons: `services.scrutiny` (dedicated SMART web dashboard),
    `services.uptime-kuma` (service-up/status page + notifications) — the
    latter pairs naturally with Part B.

### Part B — service containers (gated on Open questions)

- **Primary: `virtualisation.oci-containers` with the Podman backend**
  (confirm). Runs any OCI image declaratively → covers third-party services.
  Per service: dedicated user, read-only rootfs where possible, cap drops,
  its own network, named volume / bind mount for user data.
- **User-data services:** dedicated named volume (or bind mount to a specific
  host path) + dedicated user, so boundaries hold. Document the pattern; apply
  per service.
- **Own NixOS-packaged services:** prefer a plain NixOS service + dedicated
  user + firewall rule (like `modules/syncthing.nix`) over a container, unless
  isolation is the point.
- **NixOS Containers (`containers.<name>`):** complementary, for the rare
  "whole separate NixOS personality / strictest boundary" case. Not the
  default for single services; **cannot run OCI-only third-party images**.
- **Proxmox:** rejected — hypervisor reimage, orthogonal to this host.

### Files (expected)

- `hosts/boxxo/default.nix` — monitoring services, smartd, baseline packages,
  firewall allowances (LAN-only), oci-containers/podman enable, first
  containers.
- Possibly `hosts/boxxo/services/` or a `modules/` split if it grows (keep
  boxxo self-contained per `docs/hosts.md`).
- On landing: `docs/hosts.md` (boxxo section) or new `docs/boxxo-services.md`;
  update `short_summary.md` docs table + `docs/layout.md`.

## Open questions (unresolved — do NOT implement Part B or the dashboard tier until answered)

1. **Monitoring tier:** lightweight/pretty (**Beszel** hub+agent or
   **Netdata**) vs standard/flexible (**Prometheus + Grafana + Alertmanager**)?
2. **Notification channel:** ntfy (self-hosted push; NixOS bridges exist) /
   Telegram / email (needs an MTA) / Pushover / Slack / other?
3. **Confirm Podman** as the oci-containers backend (vs Docker)?
4. **Dashboard placement:** on boxxo (LAN-only or SSH-tunneled) vs on the
   desktop scraping boxxo? (Determines firewall + where hub/agent run.)
5. **Concrete service list:** which third-party and user-data services actually
   run on boxxo? (Determines images, volumes, ports.)
6. **Firewall policy:** are LAN-only inbound ports acceptable for the
   dashboard/agent, or SSH-tunnel-only?

## Implementation checklist

Slice 1 — unblocked (safe regardless of the answers):

- [ ] Add baseline packages to boxxo (`btop`/`glances`, `ncdu`, `iotop`,
      `bandwhich`, `sysstat`, `lm_sensors`, `nvme-cli`).
- [ ] Enable `services.smartd` on the NVMe device; wire the notification
      channel once Q2 is answered (email as interim if no MTA yet).
- [ ] `sensors-detect`; confirm `sensors` reads sane temps; `smartctl -x` on
      the NVMe shows no failing attributes.
- [ ] `nyx` (user runs); verify `systemctl status smartd`; receive a test
      SMART notification.

Slice 2 — gated on Q1/Q2/Q4 (monitoring dashboard):

- [ ] Enable the chosen monitor (beszel-agent+hub | netdata |
      prometheus+grafana+alertmanager).
- [ ] Expose per Q4 (LAN-only firewall rule or tunnel); confirm reachable from
      the desktop.
- [ ] Configure notifications (Q2 channel); send a test alert.
- [ ] (Optional) scrutiny / uptime-kuma.

Slice 3 — gated on Q3/Q5/Q6 (containers):

- [ ] Enable `virtualisation.oci-containers` (backend per Q3) or
      `virtualisation.podman.enable`.
- [ ] Define the first service container (image, user, volume, network, ports)
      per Q5.
- [ ] Confirm the boundary: container cannot read `/home/boxxo` or another
      container's volume.
- [ ] Document the user-data volume pattern.

Landing:

- [ ] Move durable behavior + current state into `docs/` (boxxo section or new
      page); update `short_summary.md` docs table + `docs/layout.md`.
- [ ] Delete this plan; commit.

## Testing / procedure

- `smartctl -x /dev/nvme0n1` (or the real device) → no failing attributes;
  `smartd` running.
- Trigger a test notification (smartd test email / monitor test alert) →
  received.
- Dashboard reachable per Q4; shows CPU/RAM/disk/temp; agent reports.
- First container: `podman ps` / `systemctl status podman-<name>`; curl its
  port; confirm it cannot read `/home/boxxo` or another volume.
- Reboot boxxo → all services + containers come back (systemd enabled /
  `autoStart`).

## Rollback

- Monitoring: disable the service(s), remove the packages; no persistent state
  beyond metrics DBs (remove those data dirs). smartd off = no notifications.
- Containers: `podman rm`/disable, remove the oci-containers entries; volumes
  are preserved unless explicitly removed. No host-level change beyond the
  enabled backend.
- Nothing here touches firmware, partitions, or the desktop host.