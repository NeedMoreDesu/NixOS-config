{
  networking.networkmanager.enable = true;
  # pasta (the box sandbox's egress-only network namespace) needs a tap.
  # udev already ships the /dev/net/tun 0666 rule, so loading the module is
  # enough; this also matters at boot, not only after a manual modprobe.
  boot.kernelModules = [ "tun" ];

  # Fleet-wide firewall default (2026-12-18): ON, and each host opens only
  # what it needs via networking.firewall.allowedTCPPorts/UDPPorts
  # (boxxo: 22; nixos: nothing explicit — syncthing's openDefaultPorts
  # adds 22000/21027 itself). Loopback and outbound are never restricted;
  # enabling this without allowing your ports is the classic SSH lockout.
  networking.firewall.enable = true;
}
