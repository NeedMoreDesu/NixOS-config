# boxxo: headless server mini-PC (192.168.0.10 on the LAN, DHCP reservation).
#
# Server-shaped subset of the shared modules: NO desktop stack (no Plasma/
# SDDM, no audio, no Bluetooth, no CUPS), NO input remapping (no keyd/
# xremap/mac-keys), NO per-host display units (kscreen/monitor), NO ROCm
# embeddings, NO home-manager (home/ is the desktop config), and NO
# llm-agents — integrated graphics, not an AI server, so no opencode/pi.
# Kept: boot, locale, networking, nix, held-packages, plus openssh itself.
{ pkgs, ... }:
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

  # Firewall is on fleet-wide (modules/networking.nix); SSH is the only
  # inbound port this headless server accepts. Outbound is unrestricted.
  networking.firewall.allowedTCPPorts = [ 22 ];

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

  # Lean server toolset. No GUI apps, no toolchains beyond what agent
  # sessions over SSH actually need (the repo's packages.nix is the desktop
  # one and stays out of this host). Session persistence: zmx (the tmux-lite
  # you use on the desktop); tmux kept as a fallback. Editors: vim + nano for
  # bare-SSH edits — comfortable editing goes through TRAMP from the desktop
  # Emacs, so no GUI editor lives here.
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