{
  imports = [
    ./hardware-configuration.nix
    ./boxxo-data.nix
    ./kscreen.nix
    ./monitor.nix
    ../../modules/audio.nix
    ../../modules/bluetooth.nix
    ../../modules/boot.nix
    ../../modules/desktop.nix
    ../../modules/embeddings.nix
    ../../modules/held-packages.nix
    ../../modules/home-manager.nix
    ../../modules/llm-agents.nix
    ../../modules/locale.nix
    ../../modules/mac-keys.nix
    ../../modules/networking.nix
    ../../modules/nix.nix
    ../../modules/packages.nix
    ../../modules/printing.nix
    ../../modules/syncthing.nix
    ../../modules/users.nix
    ../../modules/xremap.nix
  ];

  networking.hostName = "nixos";

  # Tailscale: mesh VPN client, so this desktop gets a stable tailnet identity
  # and is reachable from anywhere (phone, laptop, boxxo) with no port
  # forwarding and no public inbound. boxxo runs the same service as an
  # advertised exit node — see hosts/boxxo/default.nix — but this host is
  # deliberately a plain client: no IP forwarding, no advertised routes or
  # subnets (useRoutingFeatures stays at its "none" default, so tailscaled
  # touches neither sysctl nor the firewall's rp_filter here). Flip it to
  # "client" only if this machine starts routing *through* an exit node or a
  # subnet router; "server"/"both" are boxxo's business.
  #
  # openFirewall = true because networking.firewall is ON fleet-wide
  # (modules/networking.nix) and the module's openFirewall defaults to false:
  # without it our own firewall drops inbound WireGuard (UDP 41641) and
  # connections degrade to slow DERP relays instead of direct UDP.
  #
  # The `tun` kernel module is already loaded by modules/networking.nix, so the
  # TUN device needs nothing extra, and the module puts the `tailscale` CLI on
  # PATH for us.
  #
  # Auth is a ONE-TIME step after the rebuild: `sudo tailscale up` (browser
  # login). The node key persists in /var/lib/tailscale/ across reboots and
  # rebuilds — never run it again. Check with `tailscale status` and
  # `tailscale ping boxxo`; to route this machine's internet traffic through
  # boxxo, `sudo tailscale up --exit-node=boxxo` (ad hoc, not declarative —
  # `--exit-node=` clears it again).
  services.tailscale.enable = true;
  services.tailscale.openFirewall = true;

  # The local llama.cpp/Radiance services mlock large expert pools so the
  # desktop and opencode cannot evict their model pages. The user manager
  # starts with an 8 MiB memlock limit, so raise it for all user services.
  systemd.services."user@".overrideStrategy = "asDropin";
  systemd.services."user@".serviceConfig.LimitMEMLOCK = "infinity";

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
