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

  # /data is owned by boxxo (0755) so that top-level directories can be
  # created without root — by hand over SSH, or by the WebDAV identity service
  # (see plans/boxxo-tailscale-identity-file-access.md) as new tailnet users
  # appear. This REPLACES the earlier root:root 0755 setup: that mode existed
  # solely to satisfy sshd's safely_chroot for the (now removed) SFTP
  # ChrootDirectory jail, and the jail was security theatre anyway — the `sftp`
  # account shares boxxo's SSH key, so a leaked key already gets a full shell
  # over :22; chrooting it to /data protected nothing that the shell didn't.
  # boxxo is the data owner; group `users` gets r-x (list/traverse). ext4
  # stores ownership on the filesystem, so this re-asserts it every boot and
  # survives the fs being recreated. Ordered after local-fs.target so /data is
  # mounted first (else it would chown the empty mountpoint in the root fs).
  # Non-recursive: never touches what lives inside.
  systemd.services.data-ownership = {
    description = "Keep /data owned by boxxo (0755)";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "data-ownership" ''
        ${pkgs.coreutils}/bin/chown boxxo:users /data
        ${pkgs.coreutils}/bin/chmod 0755 /data
      '';
    };
  };

  # /data layout — three directories under the drive:
  #   /data/public        FTP root; 0775 boxxo:users — guests read-only (they
  #                      are chrooted here anyway and `ftp` is not in group
  #                      users, so they only ever get the `other` r-x bits)
  #   /data/public/inbox  the one guest-writable subdir (capped below)
  #   /data/mika          mika's private area — never exported over FTP
  # Owned by boxxo:users and group-writable (0775). /data itself is boxxo-owned
  # (data-ownership above), so these are simply boxxo's writable areas; the
  # group `users` r-x bit lets any member list/traverse them. The guest
  # read/write split is
  # still enforced purely by these modes, NOT in vsftpd, so it holds for any
  # transport (FTP, SFTP, local). Ordered after local-fs.target so /data is
  # mounted first — otherwise the dirs would be created in the root fs and
  # the mount would shadow them. Also after systemd-tmpfiles-setup: the
  # vsftpd module drops a tmpfiles rule making /data/public 0555 ftp:ftp, and
  # install -d re-asserts the mode/owner on an existing dir, so running last
  # here is what keeps boxxo the owner.
  systemd.services.data-layout = {
    description = "Lay out /data (public, public/inbox, mika)";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" "data-ownership.service" "systemd-tmpfiles-setup.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "data-layout" ''
        set -euo pipefail
        install -d -o boxxo -g users -m 0775 /data/public /data/mika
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
  # 0777 on the mounted root lets any tailnet guest (ftp) drop files; files
  # they create are owned by ftp, which is fine — attribution is by client IP
  # in the FTP xferlog below, not by Unix ownership.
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
        # Writable by the guest account (ftp); dropped files land owned by ftp.
        chmod 0777 "$mnt"
      '';
    };
  };

  # --- WebDAV identity backbone (slice 1) -------------------------------
  # See plans/boxxo-tailscale-identity-file-access.md. This slice is only the
  # identity plumbing: seed the user-managed privileges file and keep a
  # {tailscale_ip -> username} map fresh. Nothing is served yet (that is
  # slice 2), so it is safe to land on its own.
  #
  # Privileges live in a USER-MANAGED /home/boxxo/user_privileges/settings.json
  # (Q1/Q4): NOT in the flake, NOT git-tracked — the user edits it (and backs
  # it up) to add people or flip read/write, with no `nyx` rebuild. The flake
  # ships only a SEED, written only when the file is absent and never
  # overwritten, so a fresh boxxo starts sane.
  system.activationScripts.wsgidav-privileges-seed =
    let
      seed = pkgs.writeText "user_privileges-settings.json" ''
        {
          "mika": {
            "logins": ["desudesudesu1919@gmail.com", "NeedMoreDesu@github"],
            "folders": { "mika": "rw", "public": "rw" }
          },
          "goneweird": {
            "login": "dev.gone.weird@gmail.com",
            "folders": { "goneweird": "rw", "public": "ro" }
          }
        }
      '';
      dir = "/home/boxxo/user_privileges";
    in
    lib.stringAfter [ "users" ] ''
      # Seed the privileges file only if absent — the user owns this file from
      # here on; a rebuild must never clobber a live one. install -d sets the
      # directory owner; the [ ! -e ] guard makes the seed idempotent.
      install -d -o boxxo -g users -m 0755 ${dir}
      if [ ! -e ${dir}/settings.json ]; then
        install -m 0644 -o boxxo -g users ${seed} ${dir}/settings.json
      fi
    '';

  # {tailscale_ip -> username} map: `tailscale status --json` joined with the
  # privileges file by hosts/boxxo/files/wsgidav/gen_ipmap.py. The gate
  # middleware (slice 2) reads this to resolve a request's REMOTE_ADDR to a
  # username. Runs as root so `tailscale status` can reach the tailscaled
  # socket; gen_ipmap writes the map 0644 (and creates /run/wsgidav itself) so
  # the wsgidav service can read it regardless of which user it runs as.
  # wantedBy gives a map at boot; the timer keeps it fresh for new devices
  # (Tailscale IPs are stable per device, so in practice this rarely matters).
  systemd.services.wsgidav-ipmap = {
    description = "wsgidav Tailscale identity map (IP -> username)";
    wantedBy = [ "multi-user.target" ];
    # Run after tailscaled so `tailscale status` has a daemon to talk to on the
    # first boot; the timer below retries regardless.
    after = [ "tailscaled.service" ];
    path = [ pkgs.tailscale ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "wsgidav-ipmap" ''
        set -euo pipefail
        ${pkgs.tailscale}/bin/tailscale status --json | \
          ${pkgs.python3}/bin/python3 ${./files/wsgidav/gen_ipmap.py} \
            /home/boxxo/user_privileges/settings.json \
            /run/wsgidav/ip-map.json
      '';
    };
  };

  systemd.timers.wsgidav-ipmap = {
    description = "Refresh the wsgidav Tailscale identity map";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "5min";
    };
  };

  # Slice 2: the WsgiDAV server itself. Binds loopback only for now, so it can
  # be verified locally (gate allow/deny via curl) before it is exposed; slice
  # 3 moves it onto tailscale0 and opens 8080 on that interface.
  #
  # Access control is the TailscaleIdentity gate middleware
  # (files/wsgidav/tailscale_identity.py). WsgiDAV resolves the stack entry via
  # `dynamic_import_class("tailscale_identity.TailscaleIdentity")`, i.e. a plain
  # `import tailscale_identity`, so the module only has to be importable: we put
  # it in the store and export that dir on PYTHONPATH. The service runs as
  # boxxo, which needs to read the user-managed privileges file and the
  # generated IP map (both 0644) and read/write /data (boxxo-owned).
  systemd.services.wsgidav =
    let
      mwDir = pkgs.runCommand "wsgidav-tailscale-identity-mw" { } ''
        mkdir -p $out
        install -Dm 0644 ${./files/wsgidav/tailscale_identity.py} \
          $out/tailscale_identity.py
      '';
    in
    {
      description = "WsgiDAV /data server with Tailscale-identity access control";
      wantedBy = [ "multi-user.target" ];
      # Start after the IP map exists (best effort: `wants`, not `requires`, so
      # wsgidav still starts if the map is momentarily missing -- the gate then
      # falls back to public-only until the timer refreshes it).
      after = [ "network.target" "wsgidav-ipmap.service" ];
      wants = [ "wsgidav-ipmap.service" ];
      serviceConfig = {
        Type = "simple";
        User = "boxxo";
        Group = "users";
        ExecStart =
          "${pkgs.python3Packages.wsgidav}/bin/wsgidav --config ${./files/wsgidav/wsgidav.yaml}";
        Restart = "on-failure";
        RestartSec = 3;
        # Minimal, zero-risk hardening for a now-network-exposed service (the
        # repo uses no other systemd sandboxing). Stronger options
        # (ProtectSystem=strict etc.) are deliberately deferred until after a
        # live test, so hardening is never the thing that breaks it.
        NoNewPrivileges = true;
        PrivateTmp = true;
      };
      environment = {
        PYTHONPATH = "${mwDir}";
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

  # SFTP: `boxxo@boxxo` keeps the NixOS default (allowSFTP = true, the stock
  # `Subsystem sftp`) and serves boxxo's home — unchanged.
  #
  # The dedicated `sftp` account is the /data access path: its home IS /data
  # (users.users.sftp below), so sshd chdirs there (session.c do_child) and
  # `sftp://sftp@boxxo/` opens straight into the whole drive — every top-level
  # dir the `users` group can read (public, mika, ...), lost+found excepted
  # (root-owned). ForceCommand internal-sftp makes it file-transfer-only.
  #
  # Deliberately NOT a ChrootDirectory jail: sshd's safely_chroot demands the
  # chroot root be root:root and not group/other-writable, which would force
  # /data back to root:root 0755 and stop boxxo creating top-level dirs. The
  # old jail (commit 2245d53) was removed 2026-12-30 anyway — it protected
  # nothing the shell didn't, since `sftp` shares boxxo's key and a leaked key
  # gets a full shell over :22 regardless. /data stays boxxo:users 0755
  # (data-ownership); per-user scoping lives in the WebDAV layer
  # (plans/boxxo-tailscale-identity-file-access.md), not here.
  services.openssh.extraConfig = ''
    # File-transfer-only account: SFTP (which starts in /data, its home), no
    # shell, no TCP/agent/X11/tunnel forwarding.
    Match User sftp
      ForceCommand internal-sftp
      DisableForwarding yes
  '';

  # Firewall is on fleet-wide (modules/networking.nix); inbound is opened
  # only as needed: SSH (22/tcp), the boxxo home page (80/tcp, below), plus
  # Tailscale's WireGuard port via openFirewall. Outbound unrestricted.
  networking.firewall.allowedTCPPorts = [ 22 80 ];

  # FTP (21/tcp control + the passive data range) is opened on the Tailscale
  # interface ONLY — never on the physical NIC. FTP is plaintext, so this is the
  # one place that matters: only the WireGuard-encrypted tailnet hop protects
  # it, and the tailnet ACL (configured in the admin console, outside this repo)
  # is the access gate. On the LAN, 21 stays closed because it is not in
  # allowedTCPPorts above. vsftpd has no openFirewall option, so the control
  # port and the passive range (pinned in the extraConfig below) are opened
  # here, per-interface — data connections then ride the tailnet too.
  # 8080 = the wsgidav /data WebDAV share. Same tailscale0-only placement as
  # FTP: the firewall keeps it off the physical NIC, and the TailscaleIdentity
  # gate inside wsgidav is the real access boundary (per-user, per-folder 403s).
  # wsgidav binds 0.0.0.0; this rule is what makes tailscale0 the only way in.
  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ 21 8080 ];
  networking.firewall.interfaces."tailscale0".allowedTCPPortRanges = [
    { from = 50000; to = 50100; }
  ];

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

  # FTP: serve /data/public to anyone on the tailnet as an anonymous guest —
  # no FTP accounts, no passwords. The tailnet ACL is the gate; the Unix guest
  # account is `ftp`. Read/write is NOT enforced here but by the filesystem
  # modes above (public = 0755 read-only for ftp via data-layout; inbox =
  # 0777 writable via data-inbox's chmod on the mounted image), so the split
  # holds for every transport.
  #
  # vsftpd chroot()s every anonymous session to anon_root (=/data/public) — the
  # anon login path sets do_chroot=1 and chroots to anon_root before dropping to
  # the ftp user — so a guest cannot wander up into /data/mika no matter what
  # the modes on /data itself allow. The private area stays private.
  #
  # Logging is deliberately quiet and lands in its own folder:
  #   * The xferlog records ONE line per actual upload/download, stamped with
  #     the client's Tailscale IP (the real attribution — the wuftpd format in
  #     logging.c carries the remote IP). Directory browsing (LIST/NLST) is not
  #     a transfer and is never logged, so "open a folder a few times + drop one
  #     file" is a single-digit trail — versus the 300+ line Samba full_audit
  #     firehose this replaces.
  #   * log_ftp_protocol stays OFF (the default): it would log every FTP
  #     command, which is exactly the noise being avoided.
  #   * Connection/login events still go to syslog (the module hardcodes
  #     syslog_enable=YES); read them with `journalctl -u vsftpd`.
  services.vsftpd = {
    enable = true;
    anonymousUser = true;
    anonymousUserNoPassword = true;      # no_anon_password: no credential prompt
    anonymousUserHome = "/data/public";  # anon_root + the chroot() jail
    anonymousUploadEnable = true;        # anon_upload_enable
    anonymousMkdirEnable = true;         # anon_mkdir_write_enable (subdirs in inbox)
    writeEnable = true;                  # write_enable: gates ALL write activity
    # The module default (077) would make uploads 0600 — unreadable by boxxo.
    # 022 -> files 0644 / dirs 0755, so mika (as boxxo) can read what lands.
    anonymousUmask = "022";
    extraConfig = ''
      # Deleting/renaming as an anonymous guest. The NixOS module has no option
      # for this tunable and vsftpd defaults it to NO, so without it a guest may
      # upload and mkdir but every DELE/RMD/RNFR/RNTO is refused in postlogin.c
      # before the filesystem is ever consulted. Removal stays bounded by the
      # modes above (0777 inbox removable, 0755 public root not). All anonymous
      # sessions share the `ftp` uid, so a guest can remove any file in the
      # inbox, not just its own - inherent to anonymous FTP; attribution is by
      # client IP in the xferlog.
      anon_other_write_enable=YES
      # Transfer log -> its own folder (created by ExecStartPre below).
      # xferlog_std_format=YES is what actually makes vsftpd open the xferlog
      # file at all (the xferlog_fd branch in vsf_log_init); it also selects the
      # wuftpd format, which carries the client IP. The file is opened O_APPEND,
      # so restarts append rather than wipe it.
      xferlog_enable=YES
      xferlog_file=/home/boxxo/logs/ftp/xferlog
      xferlog_std_format=YES
      # Passive mode: the module opens no firewall ports and vsftpd's default
      # passive range is min=5001/max=0, so pin an explicit range and open the
      # same range on tailscale0 above. Data connections then ride the tailnet.
      pasv_enable=YES
      pasv_min_port=50000
      pasv_max_port=50100
    '';
  };

  # vsftpd opens the xferlog per-session as ROOT (vsf_log_init runs in the
  # forked child before privileges drop to ftp), and the fd is inherited — so
  # the file must pre-exist with boxxo ownership, or the first client to
  # transfer would create it root:root 0600 and mika could never read it.
  # touch never truncates, so restarts don't wipe the trail.
  systemd.services.vsftpd.serviceConfig.ExecStartPre =
    pkgs.writeShellScript "vsftpd-xferlog" ''
      ${pkgs.coreutils}/bin/install -d -m 0755 -o boxxo -g users /home/boxxo/logs /home/boxxo/logs/ftp
      ${pkgs.coreutils}/bin/touch /home/boxxo/logs/ftp/xferlog
      ${pkgs.coreutils}/bin/chmod 0600 /home/boxxo/logs/ftp/xferlog
      ${pkgs.coreutils}/bin/chown boxxo:users /home/boxxo/logs/ftp/xferlog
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

  # The /data SFTP account. Its home is /data, so an SFTP session starts there
  # and sees the whole drive (everything the `users` group can read); see the
  # openssh block above for why there is no chroot. createHome = false keeps
  # NixOS from creating/chowning a home dir — /data already exists (a mount)
  # and is owned by boxxo (data-ownership), which must not be disturbed.
  # Same key as boxxo.
  users.users.sftp = {
    isNormalUser = true;
    description = "SFTP account rooted at /data (home = /data)";
    home = "/data";
    createHome = false;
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