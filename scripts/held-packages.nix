# Packages frozen against the `nixpkgs-held` flake input instead of
# moving with nixpkgs. One nixpkgs attribute name per line. This list
# is imported by modules/held-packages.nix (the overlay) and read by
# scripts/flake-update.sh + scripts/flake-rollback.sh.
#
# Add/remove via scripts/flake-rollback.sh --hold/--release (re-pins
# nixpkgs-held to the last known-good nixpkgs rev and edits this file).
# Safe here ONLY for standalone binaries (zmx-style): the held
# derivation drags its old-tree dependencies into the closure beside
# the new ones. NOT for shared libraries (ABI), interpreter ecosystems,
# or packages with NixOS/home-manager modules — those belong in the
# HOLD_INPUTS list in flake-update.sh or an upstream fix.
[
  # Empty: the last hold (zmx 0.8.1) was released 2026-12-05 to test
  # nixpkgs' zmx 1.0.2, which contains the shutdown-abort fix (upstream
  # f5d604e / PR #316 is an ancestor of tag v1.0.2). nixpkgs-held stays
  # parked as the fallback anchor; re-hold with:
  #   scripts/flake-rollback.sh --hold zmx <ref>
]
