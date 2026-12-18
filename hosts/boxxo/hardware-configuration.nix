# PLACEHOLDER — DO NOT SHIP AS-IS.
#
# This file must describe boxxo's ACTUAL disks/partitions/CPU. Regenerate it
# on the machine itself (the nixos host's copy was generated at install and
# never hand-edited):
#
#   nixos-generate-config --show-hardware-config > hosts/boxxo/hardware-configuration.nix
#
# (or run `nixos-generate-config` and copy the printed /etc/nixos/
# hardware-configuration.nix over this file), then commit before building.
# Building with this placeholder fails LOUDLY at eval time (the "root file
# system" assertion) — it can never silently produce an unbootable system.
{ lib, ... }:
{
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}