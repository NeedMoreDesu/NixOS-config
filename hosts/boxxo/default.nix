# boxxo: headless server mini-PC (192.168.0.10 on the LAN, DHCP reservation).
#
# Server-shaped subset of the shared modules: NO desktop stack (no Plasma/
# SDDM, no audio, no Bluetooth, no CUPS), NO input remapping (no keyd/
# xremap/mac-keys), NO per-host display units (kscreen/monitor), NO ROCm
# embeddings, NO home-manager (home/ is the desktop config), and NO
# llm-agents — integrated graphics, not an AI server, so no opencode/pi.
# Kept: boot, locale, networking, nix, held-packages, plus openssh itself.
{ config, lib, pkgs, ... }:
{
  imports = [
    ./hardware-configuration.nix
    ../../modules/boot.nix
    ../../modules/held-packages.nix
    ../../modules/locale.nix
    ../../modules/networking.nix
    ../../modules/nix.nix
  ];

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
  # only as needed: SSH (22/tcp), the Tailscale test page (80/tcp, below),
  # plus Tailscale's WireGuard port via openFirewall. Outbound unrestricted.
  networking.firewall.allowedTCPPorts = [ 22 80 ];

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

  # Tailscale exit node that egresses through NordVPN instead of the LAN.
  # Chain:  tailnet device -> Tailscale -> boxxo -> NordVPN tunnel -> internet.
  #
  # boxxo advertises itself as an exit node; a tailnet peer's traffic is
  # forwarded here and must leave via the NordVPN WireGuard tunnel, NOT the
  # physical NIC. Two pieces make that happen:
  #
  #   1. useRoutingFeatures = "both" (above) turns on IP forwarding and loose
  #      reverse-path filtering — both required for forwarding at all.
  #
  #   2. The `nord` interface below puts its 0.0.0.0/0 route in a PRIVATE
  #      routing table (table = "100") instead of the main table, so NordVPN
  #      does NOT become boxxo's default route. A policy rule then sends only
  #      tailnet-sourced traffic (100.64.0.0/10 — the CGNAT range Tailscale
  #      hands to peers) into that table. boxxo's own traffic and Tailscale's
  #      control/peer traffic stay on the physical NIC, so the tailnet itself
  #      and LAN access are unaffected.
  #
  # ONE-TIME manual setup (the secret never lives in git):
  #   a. In the NordVPN account, download a NordLynx config (Manual
  #      configuration -> NordLynx). It carries a PrivateKey (the secret) plus
  #      the public key / endpoint / tunnel IP referenced below.
  #   b. Drop ONLY the private key onto this box:
  #        sudo install -d -m 0700 -o boxxo -g users /home/boxxo/secrets/wireguard-nord
  #        printf '%s\n' '<PrivateKey>' | sudo tee /home/boxxo/secrets/wireguard-nord/privatekey > /dev/null
  #        sudo chown boxxo:users /home/boxxo/secrets/wireguard-nord/privatekey
  #        sudo chmod 0600 /home/boxxo/secrets/wireguard-nord/privatekey
  #   c. Fill the three <FILL ...> values below from that same config.
  #   d. Rebuild, then `sudo tailscale up --advertise-exit-node`, approve
  #      boxxo in the admin console, and on each client
  #      `tailscale up --exit-node=boxxo`.
  #
  # NOTE: NordVPN rotates server endpoints; if the tunnel dies, pull a fresh
  # NordLynx config and refresh the endpoint/public key (and the key file).
  networking.wireguard.interfaces.nord = {
    # Secret: read from a runtime file, never the world-readable Nix store.
    privateKeyFile = "/home/boxxo/secrets/wireguard-nord/privatekey";
    # Tunnel address NordVPN assigns (the `Address = x.x.x.x/32` line).
    ips = [ "<FILL tunnel IP, e.g. 10.5.0.2/32>" ];
    # This peer's routes land in table 100, not main (see comment above).
    table = "100";
    peers = [
      {
        # NordVPN server public key (`PublicKey = ...` in the NordLynx config).
        publicKey = "<FILL NordVPN public key>";
        # NordVPN server address (`Endpoint = host:51820`).
        endpoint = "<FILL endpoint host:port>";
        # Send all IPv4 internet traffic for tailnet peers through NordVPN.
        # IPv6 is deliberately omitted: the tunnel address above is IPv4-only,
        # so routing ::/0 into it would blackhole IPv6. Add "::/0" here (and an
        # IPv6 tunnel address) only if your NordLynx config provides IPv6.
        allowedIPs = [ "0.0.0.0/0" ];
        # Keep the tunnel warm: send a WireGuard keepalive every 25s so NAT
        # mappings / the tunnel don't go idle during long-lived sessions
        # (e.g. torrent seeding). NordVPN's own guidance for NAT'd clients.
        persistentKeepalive = 25;
      }
    ];
    # Policy routing: tailnet-sourced (exit-node) traffic -> table 100 -> nord.
    # Priority 100 is below the main-table rule (32766) so it is consulted
    # first; without an explicit priority the rule would sort after main and
    # never match.
    postSetup = ''
      ${pkgs.iproute2}/bin/ip rule add priority 100 from 100.64.0.0/10 lookup 100
    '';
    preShutdown = ''
      ${pkgs.iproute2}/bin/ip rule del priority 100 from 100.64.0.0/10 lookup 100
    '';
  };

  # Firewall rules for the exit path (iptables backend; networking.nftables is
  # disabled, so this is the same iptables the firewall runs on). Re-applied on
  # every firewall reload. FORWARD only ever sees transit (relayed) packets,
  # never boxxo's own, so none of this can touch boxxo's LAN access or
  # Tailscale control traffic.
  #   1. MASQUERADE: NAT exit traffic on `nord` so replies find their way back.
  #      Only tailnet-sourced traffic is policy-routed via `nord`, so `-o nord`
  #      already scopes this to exit-node traffic.
  #   2. Permit the exit path: allow relayed traffic out via the tunnel and the
  #      matching return traffic back in. (Harmless no-ops if forwarding is
  #      already permitted by default; required if the FORWARD policy is DROP.)
  #   3. Kill-switch: drop any *forwarded* tailnet traffic that would egress via
  #      anything other than the tunnel. If NordVPN drops, policy routing falls
  #      back to the main table — this rule then drops that traffic instead of
  #      letting it leak out the physical NIC (which could reach the LAN).
  networking.firewall.extraCommands = ''
    ${pkgs.iptables}/bin/iptables -t nat -A POSTROUTING -o nord -j MASQUERADE
    ${pkgs.iptables}/bin/iptables -A FORWARD -i tailscale0 -o nord -j ACCEPT
    ${pkgs.iptables}/bin/iptables -A FORWARD -i nord -o tailscale0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    ${pkgs.iptables}/bin/iptables -A FORWARD -i tailscale0 ! -o nord -j DROP
  '';

  # Temporary test page to prove the Tailscale path end-to-end: from a phone
  # on the tailnet, open http://<boxxo-tailscale-ip>/ and it should say hello.
  # nginx serves one static index.html on the default HTTP port (80, opened in
  # the firewall above); a vhost with no `listen` binds the default addresses
  # on defaultHTTPListenPort. DELETE this block and drop 80 from
  # allowedTCPPorts once the test is done.
  services.nginx = {
    enable = true;
    virtualHosts."boxxo-test" = {
      root = pkgs.writeTextDir "index.html" "Boxxo hello local network world!";
    };
  };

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