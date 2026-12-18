#!/usr/bin/env bash
# One-shot first deploy of the boxxo server host (headless mini-PC, LAN
# 192.168.0.10). Run AS ROOT on the booted, installed boxxo system, AFTER the
# repo has been cloned into the boxxo user's home:
#
#   git clone https://github.com/NeedMoreDesu/NixOS-config ~/nixos_config
#   sudo bash ~/nixos_config/scripts/boxxo-setup.sh
#
# The repo is expected to already sit at ~/nixos_config; the flake is built
# straight from there — no staging copy and no repo relocation. (An earlier
# version staged the repo under /root and moved it to /home/boxxo afterwards;
# when that move never ran it left an orphaned /root/nixos_config behind and
# never wired the shell, which is why the shim now lives in the nix config —
# see hosts/boxxo/default.nix — instead of being appended here.)
#
# What it does, in order (re-running aborts rather than clobbering):
#   1. locates the repo (first argument, else the checkout this script lives
#      in, else /home/boxxo/nixos_config) and checks it is this repo;
#   2. generates hardware-configuration.nix for THIS machine into
#      hosts/boxxo/ and git-adds it, as the boxxo user so the file and the git
#      index stay boxxo-owned (the flake only sees committed/staged files;
#      nixos-generate-config may be missing on a bare system, in which case it
#      runs via nix-shell, same for git);
#   3. renames any pre-existing /etc/nixos aside (the flake is the source of
#      truth; the old dir is kept, not deleted);
#   4. runs nixos-rebuild switch --flake <repo>#boxxo with NIX_CONFIG enabling
#      flakes. The first build fetches the system closure (mostly from cache)
#      — a few minutes on a fresh machine; no seance/desktop stack is involved
#      (boxxo imports none of packages.nix). The switch's activation scripts
#      write boxxo's ~/.bashrc + ~/.bash_profile (nix-managed shell init), so
#      `nyx` works over SSH afterwards with no manual wiring here.
#   5. prints the ssh endpoint.
#
# NOT for the live ISO: this switches the RUNNING system. If the current
# install is unusable, install first (or nixos-install against this flake),
# then run this on the booted result.
set -euo pipefail

HOST=boxxo
HOME_DIR=/home/$HOST
REPO_DEFAULT="$HOME_DIR/nixos_config"
# MAC of the mini-PC (arp 2026-12-18). Router DHCP reservation applied
# 2026-12-18: 00:a6:2b:cb:45:8b -> 192.168.0.10. Update if the NIC changes.
BOX_MAC="00:a6:2b:cb:45:8b"

die() { echo "boxxo-setup: $*" >&2; exit 1; }
info() { echo "boxxo-setup: $*"; }

# --- 0. root ---
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null 2>&1 || die "must run as root"
  exec sudo bash "$0" "$@"
fi

# --- 1. locate the repo ---
# Prefer the checkout this script lives in (the user runs it from within
# ~/nixos_config); fall back to the conventional location. An explicit
# argument wins.
REPO_SRC="${1:-}"
if [ -z "$REPO_SRC" ]; then
  REPO_SRC="$(cd "$(dirname "$0")/../.." 2>/dev/null && pwd)" || REPO_SRC=""
fi
if [ -z "$REPO_SRC" ] || [ ! -f "$REPO_SRC/flake.nix" ] || [ ! -d "$REPO_SRC/hosts" ]; then
  REPO_SRC="$REPO_DEFAULT"
fi
[ -n "$REPO_SRC" ] || die "no repo found — clone it into $REPO_DEFAULT first, or pass the path as the first argument"
[ -f "$REPO_SRC/flake.nix" ] && [ -d "$REPO_SRC/hosts" ] || die "$REPO_SRC is not this repo (no flake.nix + hosts/)"
REPO_SRC="$(cd "$REPO_SRC" && pwd)"
getent passwd "$HOST" >/dev/null || die "user $HOST does not exist — is this a freshly installed boxxo?"
[ -d "$HOME_DIR" ] || die "$HOME_DIR does not exist — clone the repo into the $HOST user's home first"
info "repo: $REPO_SRC"

# The flake only sees committed/staged files: warn if the source tree is
# dirty, because the build will use HEAD + staged, not the working copy.
# Run git as the repo's owner (root + a foreign-owned repo trips safe.directory).
if [ -d "$REPO_SRC/.git" ]; then
  if [ -n "$(sudo -u "$HOST" -H git -C "$REPO_SRC" status --porcelain 2>/dev/null)" ]; then
    info "WARNING: source repo has uncommitted changes — the build uses HEAD + staged only"
  fi
fi

# --- 2. hardware config for THIS machine ---
# Generated + staged AS the boxxo user: root would leave a root-owned git
# index (and a root-owned hardware config) behind in the user's checkout.
HW="hosts/$HOST/hardware-configuration.nix"
[ -f "$REPO_SRC/$HW" ] || die "missing $REPO_SRC/$HW — is this checkout's hosts/$HOST intact?"
if command -v nixos-generate-config >/dev/null 2>&1; then
  GEN_CMD="nixos-generate-config --show-hardware-config"
elif command -v nix >/dev/null 2>&1; then
  info "nixos-generate-config not installed — running via nix-shell"
  GEN_CMD="nix-shell -p nixos-install-tools --run 'nixos-generate-config --show-hardware-config'"
else
  die "neither nixos-generate-config nor nix available"
fi
if ! command -v git >/dev/null 2>&1 && ! command -v nix >/dev/null 2>&1; then
  die "neither git nor nix available"
fi
sudo -u "$HOST" -H bash -lc "cd '$REPO_SRC' && $GEN_CMD > '$HW'" \
  || die "hardware config generation failed"
grep -q 'fileSystems' "$REPO_SRC/$HW" || die "generated hardware config has no fileSystems — refusing to continue"
sudo -u "$HOST" -H git -C "$REPO_SRC" add "$HW" || die "git add failed"
info "hardware configuration generated + staged"

# --- 3. rename the old /etc/nixos aside ---
if [ -d /etc/nixos ]; then
  mv /etc/nixos "/etc/nixos.pre-flake.$(date +%Y%m%d%H%M%S)"
  info "old /etc/nixos renamed aside"
fi

# --- 4. first switch ---
info "nixos-rebuild switch --flake $REPO_SRC#$HOST (first build fetches the closure — a few minutes)"
NIX_CONFIG="experimental-features = nix-command flakes" \
  nixos-rebuild switch --flake "$REPO_SRC#$HOST"

# --- done ---
IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
[ -n "$IP" ] || IP="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
info "done."
info "Next: give $HOST its sudo password — 'sudo passwd $HOST' (root needs no old password)"
info "Then, from another machine:"
info "  ssh $HOST@${IP:-<ip>}   (router-reserved address: $BOX_MAC -> 192.168.0.10)"
info "And: commit + push $HW from boxxo once its content is verified"