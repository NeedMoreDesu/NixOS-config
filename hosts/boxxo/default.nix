# boxxo: headless server mini-PC (192.168.0.10 on the LAN, DHCP reservation).
#
# Server-shaped subset of the shared modules: NO desktop stack (no Plasma/
# SDDM, no audio, no Bluetooth, no CUPS), NO input remapping (no keyd/
# xremap/mac-keys), NO per-host display units (kscreen/monitor), NO ROCm
# embeddings, NO home-manager (home/ is the desktop config), and NO
# llm-agents — integrated graphics, not an AI server, so no opencode/pi.
# Kept: boot, locale, networking, nix, held-packages, plus openssh itself.
{ config, lib, pkgs, ... }:
let
  # Single secret config file for the NordVPN exit-node tunnel (wg-quick).
  # Lives OUTSIDE git; holds the PrivateKey plus the server PublicKey /
  # Endpoint / tunnel Address. See the exit-node block below.
  nordConf = "/home/boxxo/secrets/nordvpn/nordvpn.conf";
in
{
  imports = [
    ./hardware-configuration.nix
    ../../modules/boot.nix
    ../../modules/held-packages.nix
    ../../modules/locale.nix
    ../../modules/networking.nix
    ../../modules/nix.nix
  ];

  # Second SSD — Kingston SNV3S4000G (3.6 TiB), a plain Linux data drive.
  # It arrived as a leftover NTFS "D:" partition from a Windows machine; on
  # 2026-12-29 it was wiped, re-partitioned (GPT, one whole-disk partition)
  # and formatted ext4 (label "data"). No encryption on purpose: the key
  # would have to sit on this same always-on server anyway, so LUKS would add
  # friction without adding real protection. `noatime` skips access-time
  # writes — this is a data store, not something that needs atime semantics.
  fileSystems."/data" = {
    device = "/dev/disk/by-uuid/a5be6724-0e74-47e9-8763-da275ceca582";
    fsType = "ext4";
    options = [ "noatime" ];
  };

  # /data is boxxo's data drive, so make it writable by him. ext4 stores
  # ownership on the filesystem itself and mkfs leaves the root dir root:root,
  # so this is really a one-time change; the oneshot just re-asserts it every
  # boot so it survives the fs ever being recreated. Ordered after
  # local-fs.target so /data is already mounted when it runs — otherwise it
  # would chown the empty mountpoint dir in the root fs, which the mount then
  # shadows. Non-recursive: subdirs boxxo creates later inherit his ownership.
  systemd.services.data-ownership = {
    description = "Make /data writable by boxxo";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.coreutils}/bin/chown boxxo:users /data";
    };
  };

  # /data layout — three directories under the drive:
  #   /data/public        SMB share root; read-only for guests (0755, boxxo-owned)
  #   /data/public/inbox  the one writable subdir (guests drop files here, capped below)
  #   /data/mika          mika's private area — never exported over SMB
  # Owned by boxxo:users so SFTP/sshfs (as boxxo) can manage everything. The
  # guest read/write split is enforced purely by these modes, NOT in Samba, so
  # it holds for any transport (SMB, SFTP, local). Ordered after local-fs.target
  # so /data is mounted first — otherwise the dirs would be created in the root
  # fs and the mount would shadow them.
  systemd.services.data-layout = {
    description = "Lay out /data (public, public/inbox, mika)";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" "data-ownership.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "data-layout" ''
        set -euo pipefail
        install -d -o boxxo -g users -m 0755 /data/public /data/mika
        install -d -o boxxo -g users -m 0755 /data/public/inbox
      '';
    };
  };

  # The inbox is a capped drop area: a 300 GiB ext4 image mounted at
  # /data/public/inbox. The cap IS the image size. ext4 project quotas would be
  # the cleaner tool but need the `quota` feature turned on for the live /data
  # (plus a prjquota remount) — a mount-breaking risk not worth taking on the
  # one drive that holds everything. A loopback image keeps the limit fully
  # self-contained, and if it ever fails the blast radius is just the inbox.
  #
  # The image is sparse: it consumes real space only as the inbox fills, up to
  # 300 GiB. mkfs runs once (marker-guarded) — re-running it would wipe the
  # inbox. The mount is skipped if already present, so restarts are safe.
  #
  # 0777 on the mounted root lets any tailnet guest (nobody) drop files; files
  # they create are owned by nobody, which is fine — attribution is by client IP
  # in the Samba audit log below, not by Unix ownership.
  systemd.services.data-inbox = {
    description = "Capped (300 GiB) loopback inbox at /data/public/inbox";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" "data-layout.service" ];
    requires = [ "data-layout.service" ];
    path = [ pkgs.coreutils pkgs.e2fsprogs pkgs.util-linux ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "data-inbox" ''
        set -euo pipefail
        img=/data/inbox.img
        mnt=/data/public/inbox
        # Sparse 300 GiB backing file, created once.
        [ -e "$img" ] || truncate -s 300GiB "$img"
        # Filesystem once; the marker stops a later boot from re-mkfs (a wipe).
        if [ ! -e /var/lib/data-inbox.mkfs ]; then
          mke2fs -q -t ext4 -L inbox "$img"
          touch /var/lib/data-inbox.mkfs
        fi
        # Mount if not already mounted (idempotent across restarts/reboots).
        mountpoint -q "$mnt" || mount -o loop "$img" "$mnt"
        # Writable by the guest account (nobody); dropped files land owned by nobody.
        chmod 0777 "$mnt"
      '';
    };
  };

  networking.hostName = "boxxo";

  # mkHost adds the xremap module to every host; suppress its
  # "imported but not enabled" warning on this headless host.
  services.xremap.enable = false;

  # SSH is the whole point of this host. Key-only auth, using a key generated
  # specifically for boxxo (~/.ssh/id_ed25519_boxxo on nixos) — deliberately
  # NOT the general/GitHub key, so a boxxo-side leak can't reach GitHub.
  # Add further keys here as needed.
  services.openssh.enable = true;

  # Enforce the key-only intent above at the sshd level. NixOS defaults
  # PasswordAuthentication to true, so without this the daemon still offers
  # password logins for ANY account that has a password set (the boxxo account
  # itself has none — NixOS leaves it locked — and root is prohibit-password,
  # so nothing is exposed today, but the door is open). KbdInteractive is the
  # PAM keyboard-interactive path, another password-shaped route; off for a
  # true key-only headless server. Key auth is unaffected.
  services.openssh.settings.PasswordAuthentication = false;
  services.openssh.settings.KbdInteractiveAuthentication = false;

  # Firewall is on fleet-wide (modules/networking.nix); inbound is opened
  # only as needed: SSH (22/tcp), the boxxo home page (80/tcp, below), plus
  # Tailscale's WireGuard port via openFirewall. Outbound unrestricted.
  networking.firewall.allowedTCPPorts = [ 22 80 ];

  # SMB (445) is opened on the Tailscale interface ONLY — never on the physical
  # NIC. "All who can see the server" means every tailnet peer that can reach
  # boxxo's Tailscale IP; the tailnet ACL (configured in the admin console,
  # outside this repo) is the access gate. On the LAN, 445 stays closed because
  # it is not in allowedTCPPorts above. This is the per-interface form rather
  # than services.samba.openFirewall, which would open 139/445/137/138 on every
  # interface (i.e. onto the LAN too).
  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ 445 ];

  # Tailscale: mesh VPN so this headless box is reachable from anywhere —
  # the whole point of a remote-access VPN on a server with no GUI and no
  # public inbound. openFirewall = true because networking.firewall is ON
  # fleet-wide and the module's openFirewall defaults to false; without it
  # inbound WireGuard (UDP 41641) is dropped and you only get unreliable
  # NAT-hole-punched/relayed connections. The `tun` kernel module is already
  # loaded by modules/networking.nix, so the TUN device needs nothing extra.
  #
  # Auth is a ONE-TIME step after the rebuild: `sudo tailscale up` (browser
  # login) or `sudo tailscale up --auth-key=tskey-...`. The node key persists
  # in /var/lib/tailscale/ across reboots and rebuilds — never run it again.
  services.tailscale.enable = true;
  services.tailscale.openFirewall = true;
  # Exit-node routing: boxxo will forward tailnet peers' traffic to the
  # internet. "both" enables IP forwarding (the "server" half — what the
  # admin-console relay warning asks for) AND sets
  # networking.firewall.checkReversePath = "loose" (the "client" half).
  # Loose rp_filter is required here: exit traffic enters on tailscale0 and
  # leaves via the NordVPN tunnel — a different interface — so strict reverse-
  # path filtering would drop it. See the exit-node block below.
  services.tailscale.useRoutingFeatures = "both";

  # Tailscale exit-node throughput tuning. As an exit node, boxxo forwards UDP
  # packets, and Tailscale warns when the physical NIC's UDP GRO offload is
  # "suboptimally configured" — fixing it raises exit-node UDP throughput
  # (matters for P2P / torrent seeding). An NM dispatcher script re-applies the
  # setting on every interface `up`, so it survives reboots and reconnects and
  # follows the egress interface if it changes. Harmless on interfaces that
  # lack these offload features (errors ignored).
  # See https://tailscale.com/s/ethtool-config-udp-gro
  networking.networkmanager.dispatcherScripts = [
    {
      type = "basic";
      source = pkgs.writeShellScript "tailscale-udp-gro" ''
        # NM invokes dispatcher scripts as: $1 = interface name, $2 = state.
        [ "$2" = "up" ] || exit 0
        ${pkgs.ethtool}/bin/ethtool -K "$1" rx-udp-gro-forwarding on rx-gro-list off 2>/dev/null || true
        exit 0
      '';
    }
  ];

  # Tailscale exit node that egresses through NordVPN instead of the LAN.
  # Chain:  tailnet device -> Tailscale -> boxxo -> NordVPN tunnel -> internet.
  #
  # MODEL: wg-quick + one secret config file — NOT the NixOS wireguard module.
  # The whole tunnel definition (PrivateKey, tunnel Address, server PublicKey,
  # Endpoint) lives in a single file OUTSIDE git:
  #
  #     /home/boxxo/secrets/nordvpn/nordvpn.conf
  #
  # Nothing about the NordVPN server (endpoint / public key) or the tunnel is
  # recorded in this repo, so the config can't be tied to a git identity; back
  # the file up / sync it and the tunnel is reproducible on any box. Trade-off
  # vs. the module: wg-quick isn't evaluated by Nix, so a typo in the .conf
  # surfaces at `wg-quick up` time, not at build time.
  #
  # ROUTING — the .conf MUST contain `Table = 100` under [Interface]. wg-quick
  # then installs the peer's 0.0.0.0/0 route into private table 100 instead of
  # the main table, so NordVPN never becomes boxxo's default route. (Without
  # `Table`, wg-quick's add_default path would make NordVPN the default route
  # and cut boxxo off from the LAN.) The policy rule that actually steers
  # exit-node traffic into table 100 is added by the service below, so that
  # policy stays in git:
  #
  #     ip rule add priority 100 iif tailscale0 lookup 100
  #
  # The match is on the INCOMING interface, not the source. Exit-node traffic
  # arrives on tailscale0 (iif set) and is steered into the tunnel; boxxo's own
  # packets are locally generated (no iif), so they fall through to the normal
  # tables — Tailscale's per-peer routes live in table 52 — and stay on
  # tailscale0 / the physical NIC. Matching on source (`from 100.64.0.0/10`)
  # looks equivalent but is not: boxxo's own tailnet address is itself inside
  # 100.64.0.0/10, so a source rule also catches boxxo's replies to tailnet
  # peers and shoves them into NordVPN, breaking any service boxxo serves over
  # Tailscale (the home page below, for one). (useRoutingFeatures = "both"
  # above supplies IP forwarding + loose rp_filter, both required for
  # forwarding at all.)
  #
  # ONE-TIME setup on boxxo:
  #   a. Download a NordLynx config (NordVPN -> Manual configuration ->
  #      WireGuard). Save it as the path above.
  #   b. Make sure it has, under [Interface]:  Table = 100
  #      and under [Peer]:                     AllowedIPs = 0.0.0.0/0
  #      (IPv4 only — the tunnel address is IPv4, so ::/0 would blackhole v6)
  #      and PersistentKeepalive = 25.
  #   c. chmod 600 the file (wg-quick warns if it is world-readable).
  #   d. Rebuild, then `sudo tailscale up --advertise-exit-node`, approve
  #      boxxo in the admin console, and on each client
  #      `tailscale up --exit-node=boxxo`.
  #
  # NOTE: NordVPN rotates server endpoints; if the tunnel dies, re-download the
  # config over this same path (keep `Table = 100`). The policy rule and
  # firewall here don't change.
  #
  # The `wireguard` kernel module is loaded explicitly: with the NixOS wireguard
  # module gone, nothing else would put it in boot.kernelModules (it merges with
  # the `tun` entry from modules/networking.nix).
  boot.kernelModules = [ "wireguard" ];

  # wg-quick drives the tunnel from the secret .conf. Type=oneshot +
  # RemainAfterExit because `wg-quick up` returns once the interface is up — the
  # interface itself is kernel state, not a foreground process.
  systemd.services.wg-quick-nordvpn = {
    description = "NordVPN exit-node tunnel (wg-quick)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # wg-quick is a bash script that shells out to `wg` (wireguard-tools) and
    # `ip` (iproute2); give it those on PATH.
    path = [ pkgs.wireguard-tools pkgs.iproute2 pkgs.iptables ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.wireguard-tools}/bin/wg-quick up ${nordConf}";
      ExecStop = "${pkgs.wireguard-tools}/bin/wg-quick down ${nordConf}";
      # Policy rule: traffic arriving on tailscale0 -> table 100 -> nordvpn.
      # Matching on iif (incoming interface), not source: only relayed exit-node
      # traffic has an iif, so boxxo's own packets (locally generated, no iif)
      # are untouched and keep using Tailscale's table 52 / the main table. A
      # `from 100.64.0.0/10` source rule would also catch boxxo's own tailnet
      # address (it sits inside the CGNAT range) and misroute its replies into
      # the tunnel. Priority 100 sorts before the main-table rule (32766).
      # Delete-first keeps a stale rule (e.g. left by a crash) from failing the
      # add.
      ExecStartPost = pkgs.writeShellScript "nordvpn-policy-rule-add" ''
        ${pkgs.iproute2}/bin/ip rule del priority 100 iif tailscale0 lookup 100 2>/dev/null || true
        ${pkgs.iproute2}/bin/ip rule add priority 100 iif tailscale0 lookup 100
      '';
      ExecStopPost = "${pkgs.iproute2}/bin/ip rule del priority 100 iif tailscale0 lookup 100";
    };
  };

  # Firewall rules for the exit path (iptables backend; networking.nftables is
  # disabled, so this is the same iptables the firewall runs on). The NixOS
  # firewall never touches the built-in FORWARD chain or nat/POSTROUTING, so a
  # plain `-A` would stack a duplicate on every reload — instead each set lives
  # in a dedicated chain that is flushed and rebuilt, with the jump into it
  # de-duplicated. FORWARD only ever sees transit (relayed) packets, never
  # boxxo's own, so none of this can touch boxxo's LAN access or Tailscale
  # control traffic.
  #   1. MASQUERADE: NAT exit traffic leaving via the tunnel so replies find
  #      their way back. Only traffic policy-routed via `nordvpn` (iif
  #      tailscale0) egresses the tunnel, so `-o nordvpn` already scopes this to
  #      exit-node traffic.
  #   2. Permit the exit path: allow relayed traffic out via the tunnel and the
  #      matching return traffic back in.
  #   3. Kill-switch: drop any *forwarded* tailnet traffic that would egress via
  #      anything other than the tunnel. If NordVPN drops, policy routing falls
  #      back to the main table — this rule then drops that traffic instead of
  #      letting it leak out the physical NIC (which could reach the LAN).
  networking.firewall.extraCommands =
    let
      ipt = "${pkgs.iptables}/bin/iptables";
      # Create the chain if missing, then flush it — idempotent across reloads.
      resetChain = table: chain: ''
        ${ipt} -t ${table} -N ${chain} 2>/dev/null || true
        ${ipt} -t ${table} -F ${chain}
      '';
      # Remove every existing jump, then add exactly one — idempotent.
      singleJump = table: from: to: ''
        while ${ipt} -t ${table} -D ${from} -j ${to} 2>/dev/null; do :; done
        ${ipt} -t ${table} -A ${from} -j ${to}
      '';
    in
    ''
      ${resetChain "nat" "nordvpn-nat"}
      ${ipt} -t nat -A nordvpn-nat -o nordvpn -j MASQUERADE
      ${singleJump "nat" "POSTROUTING" "nordvpn-nat"}

      ${resetChain "filter" "nordvpn-fwd"}
      ${ipt} -A nordvpn-fwd -i tailscale0 -o nordvpn -j ACCEPT
      ${ipt} -A nordvpn-fwd -i nordvpn -o tailscale0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
      ${ipt} -A nordvpn-fwd -i tailscale0 ! -o nordvpn -j DROP
      ${singleJump "filter" "FORWARD" "nordvpn-fwd"}
    '';

  # Exit-node operations, reboot behaviour & verification.
  #
  # REBOOT — fully automatic; nothing to redo after the one-time setup above:
  #   * wg-quick-nordvpn (wantedBy multi-user.target) re-creates the tunnel and
  #     re-adds the policy rule; the firewall re-applies nordvpn-nat/nordvpn-fwd
  #     idempotently; the GRO dispatcher re-applies the ethtool tuning.
  #   * tailscaled restores node state from /var/lib/tailscale/ INCLUDING the
  #     --advertise-exit-node offer. The NixOS tailscale module does NOT re-run
  #     `tailscale up` on boot — its autoconnect unit is gated on authKeyFile,
  #     which is unset here — so it never clobbers the manual advertisement.
  #     Admin-console exit-node approval persists too.
  #   * Fail-closed on boot: if tailscaled comes up before the tunnel, exit
  #     traffic is dropped by the kill-switch instead of leaking via the NIC.
  #
  # VERIFY (after a rebuild/reboot):
  #   sudo wg show                          # nordvpn up, recent handshake
  #   ip rule show                          # 100: from all iif tailscale0 lookup 100
  #   ip route show table 100               # default dev nordvpn scope link
  #   sudo iptables -t nat -S POSTROUTING | grep nordvpn-nat   # exactly one jump
  #   sudo iptables -S FORWARD | grep nordvpn-fwd              # exactly one jump
  #   tailscale status                      # boxxo ... "offers exit node"
  #   # end-to-end, from a peer on --exit-node=boxxo:
  #   curl -4 -s ifconfig.me                # NordVPN IP, not the home IP
  #
  # NOTES:
  #   * NordVPN rotated the server / tunnel died? Edit the .conf in place, then
  #     `sudo systemctl restart wg-quick-nordvpn` — no rebuild needed.
  #   * `ethtool` is NOT in the interactive PATH (the dispatcher invokes it by
  #     absolute store path). The absence of the GRO warning on `tailscale up`
  #     is the proof the tuning applied.
  #   * IPv4-only by design (the tunnel carries no IPv6): IPv6 exit traffic is
  #     dropped by the kill-switch, never leaked via the physical NIC.

  # boxxo's home page — for now a one-file placeholder, but it earns its keep:
  # it's the quickest end-to-end proof the Tailscale path works (from a phone on
  # the tailnet, open http://<boxxo-tailscale-ip>/ and it should say hello), and
  # it's the natural seed for a real home/dashboard page later. nginx serves the
  # static index.html on the default HTTP port (80, opened in the firewall
  # above); a vhost with no `listen` binds the default addresses on
  # defaultHTTPListenPort.
  services.nginx = {
    enable = true;
    virtualHosts."boxxo" = {
      root = pkgs.writeTextDir "index.html" "Boxxo hello local network world!";
    };
  };

  # Where the Samba per-file-write audit trail lands (see full_audit below).
  # Created boxxo-owned so mika can read/manage the logs; smbd (root) writes the
  # file itself. NixOS's samba module only creates /var/log/samba, not this.
  systemd.tmpfiles.rules = [ "d /home/boxxo/logs/smb 0755 boxxo users -" ];

  # Samba: serve /data/public to anyone on the tailnet as an anonymous (guest)
  # SMB share — no SMB accounts, no passwords. The tailnet ACL is the gate; the
  # Unix guest account is `nobody`. Read/write is NOT enforced here but by the
  # filesystem modes set in data-layout above (public = 0755 read-only for
  # nobody, inbox = 0777 writable), so the split holds for every transport.
  #
  #   guest ok / guest only / map to guest  -> anonymous tailnet clients land as
  #                                            `nobody` with no credential prompt
  #   read only = no                        -> Samba allows writes; the fs modes
  #                                            are what actually block them outside inbox/
  #   vfs objects = full_audit              -> per-file-write history (below)
  #
  # full_audit has no "write to this file" option of its own — it logs to syslog
  # by default. Two knobs together redirect it to a file: `full_audit:syslog =
  # false` makes it emit debug-level messages instead of syslog(3), and the
  # global `log level = 1 full_audit:1@<file>` routes those messages to
  # /home/boxxo/logs/smb/full_audit.log (the `module:level@path` syntax is
  # documented in smb.conf(5)). The prefix %u|%I stamps each line with the user
  # (nobody) and the client's Tailscale IP — the IP is the real attribution.
  services.samba = {
    enable = true;
    # Guest-only share, reached by hostname/IP over Tailscale: no NetBIOS
    # browsing (nmbd) and no AD/domain integration (winbindd). Both default to
    # enabled; disabling them drops two daemons that have nothing to do here
    # (winbindd would otherwise idle-log about a nonexistent domain controller).
    nmbd.enable = false;
    winbindd.enable = false;
    settings = {
      global = {
        security = "user";
        "map to guest" = "Bad User";
        "guest account" = "nobody";
        "invalid users" = [ "root" ];
        "log level" = "1 full_audit:1@/home/boxxo/logs/smb/full_audit.log";
      };
      "boxxo-public" = {
        comment = "boxxo public drop-box";
        path = "/data/public";
        "read only" = "no";
        "browseable" = "yes";
        "guest ok" = "yes";
        "guest only" = "yes";
        "vfs objects" = "full_audit";
        "full_audit:prefix" = "%u|%I";
        # File-access history. create_file is the op that fires when a client
        # opens or creates a file (the SMB2 CREATE path), so it is the "start"
        # of every read and write; its line carries the access mask and the
        # create disposition, which together distinguish a read open from a
        # write. close is the "finish". The per-chunk data transfer (pread /
        # pwrite) is the "in-progress" noise and is deliberately not logged;
        # deletes and renames are out of scope here — add unlinkat/renameat
        # back if that ever matters.
        "full_audit:success" = "create_file close";
        # Failures of these same ops (e.g. a guest denied write access).
        # The previous `all` logged every failed VFS call of every kind —
        # probes, metadata misses, denied reads — and drowned the trail.
        "full_audit:failure" = "create_file close";
        "full_audit:syslog" = "false";
      };
    };
  };

  # smbd opens the full_audit log file at startup but has no ordering
  # dependency on systemd-tmpfiles-setup (it only waits for network), and the
  # tmpfiles `d` rule above does not reliably create the intermediate
  # /home/boxxo/logs. Without the directory smbd logs "reopen_one_log: Unable
  # to open new log file ... No such file or directory" and the audit trail is
  # silently lost. Create it — plus any missing parents — right before smbd
  # starts, so the log always opens.
  systemd.services.samba-smbd.serviceConfig.ExecStartPre =
    pkgs.writeShellScript "smbd-audit-logdir" ''
      ${pkgs.coreutils}/bin/install -d -m 0755 -o boxxo -g users /home/boxxo/logs/smb
    '';

  users.users.boxxo = {
    isNormalUser = true;
    description = "boxxo";
    extraGroups = [
      "networkmanager"
      "wheel"
    ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGz4CfCBpG1FHlOP8i3XuLlMMfr100F6CoB/Dd/CXcc7 boxxo"
    ];
  };

  # Nix-managed shell init for the boxxo user (replaces the hand-written
  # ~/.bashrc + ~/.bash_profile left over from the first deploy).
  #
  # Why this exists: bash reads ~/.bashrc for interactive NON-login shells and
  # ~/.bash_profile for interactive LOGIN shells, and NixOS's generated
  # /etc/profile + /etc/bashrc never source ~/.bashrc — so a plain SSH login
  # (which reads ~/.bash_profile) would never pick up the per-host shim in
  # hosts/boxxo/bashrc.sh. The nixos desktop host never hits this (konsole
  # opens non-login shells, which read ~/.bashrc directly); a headless SSH
  # host does. Both files are therefore owned here and rewritten on every
  # switch: ~/.bashrc loads the shim, ~/.bash_profile bridges login shells
  # into it. Edit hosts/boxxo/bashrc.sh (tracked in git), not these files.
  system.activationScripts.boxxo-shell-init =
    let
      bashrc = pkgs.writeText "boxxo-bashrc" ''
        # Generated by NixOS (hosts/boxxo/default.nix) — do not edit by hand.
        # `nyx` rewrites this file on every switch. Put host-specific shell
        # setup in hosts/boxxo/bashrc.sh (tracked in git) instead.
        if [ -r "$HOME/nixos_config/hosts/boxxo/bashrc.sh" ]; then
          . "$HOME/nixos_config/hosts/boxxo/bashrc.sh"
        fi
      '';
      bashProfile = pkgs.writeText "boxxo-bash_profile" ''
        # Generated by NixOS (hosts/boxxo/default.nix) — do not edit by hand.
        # Interactive LOGIN shells (SSH, console) read this file instead of
        # ~/.bashrc, and NixOS's /etc/profile never sources ~/.bashrc — so
        # bridge into it to make the per-host shell environment load either way.
        if [ -r "$HOME/.bashrc" ]; then
          . "$HOME/.bashrc"
        fi
      '';
      home = config.users.users.boxxo.home;
    in
    lib.stringAfter [ "users" ] ''
      # users.createHome has already made ${home} exist by this point; the
      # guard is belt-and-braces. install sets boxxo:users ownership.
      if [ -d ${home} ]; then
        install -D -m 0644 -o boxxo -g users ${bashrc} ${home}/.bashrc
        install -D -m 0644 -o boxxo -g users ${bashProfile} ${home}/.bash_profile
      fi
    '';

  # Lean server toolset. No GUI apps, no toolchains beyond what agent
  # sessions over SSH actually need (the repo's packages.nix is the desktop
  # one and stays out of this host). Session persistence: zmx (the tmux-lite
  # you use on the desktop); tmux kept as a fallback. Editors: vim + nano for
  # quick bare-SSH edits, plus terminal Emacs -- the same `pkgs.emacs` (31.1)
  # the desktop uses, run as `emacs -nw` via the `e` alias in shell/aliases.sh.
  # Editing straight over SSH is faster than TRAMP from the desktop; still no
  # GUI editor lives here.
  environment.systemPackages = with pkgs; [
    git
    # `wg` / `wg-quick`: inspect and debug the exit-node tunnel (`wg show`).
    wireguard-tools
    ripgrep
    curl
    wget
    htop
    tmux
    zmx
    vim
    nano
    emacs
    # ghostty's terminfo entry ONLY — not the terminal itself. SSHing from the
    # ghostty desktop forwards TERM=xterm-ghostty, and this headless host has
    # neither ghostty nor seance (whose bundle supplies that entry on nixos), so
    # ncurses apps die with "cannot initialize terminal type". The terminfo
    # output is a tiny binary-cached derivation (~5 KiB) that drops
    # xterm-ghostty into the system terminfo database — no GUI terminal, no
    # Zig build.
    ghostty.terminfo
    tree
    file
    lsof
    pciutils
    usbutils
    dig
    # Remote half of the desktop's sshfs mounts of /data (see
    # hosts/nixos/boxxo-data.nix). sshfs runs a helper over SSH on the far end,
    # so the binary must exist here too — sftp alone does not need it.
    sshfs
  ];

  # This option defines the first version of NixOS you have installed on this particular machine,
  # and is used to maintain compatibility with application data (e.g. databases) created on older NixOS versions.
  #
  # Most users should NEVER change this value after the initial install, for any reason,
  # even if you've upgraded your system to a new NixOS release.
  #
  # This value does NOT affect the Nixpkgs version your packages and OS are pulled from,
  # so changing it will NOT upgrade your system - see https://nixos.org/manual/nixos/stable/#sec-upgrading for how
  # to actually do that.
  #
  # This value being lower than the current NixOS release does NOT mean your system is
  # out of date, out of support, or vulnerable.
  #
  # Do NOT change this value unless you have manually inspected all the changes it would make to your configuration,
  # and migrated your data accordingly.
  #
  # For more information, see `man configuration.nix` or https://nixos.org/manual/nixos/stable/options#opt-system.stateVersion .
  system.stateVersion = "26.05"; # Did you read the comment?
}