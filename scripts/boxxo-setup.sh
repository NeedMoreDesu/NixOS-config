#!/usr/bin/env bash
# One-shot first-deploy of the boxxo server host (headless mini-PC, LAN
# 192.168.0.10). Run AS ROOT on the booted, installed boxxo system, from a
# USB stick holding this repo (or any checkout of it):
#
#   sudo bash /media/usb/nixos_config/scripts/boxxo-setup.sh [repo-dir]
#
# With no argument the repo is $PWD (if it looks like this repo) or auto-
# discovered under /media, /run/media and /mnt.
#
# What it does, in order (re-running aborts rather than clobbering):
#   1. copies the repo to /root/nixos_config (staging; /home/boxxo does not
#      exist until the first switch creates the user) and restores exec bits
#      from the git index — FAT/exFAT sticks lose them;
#   2. generates hardware-configuration.nix for THIS machine into
#      hosts/boxxo/ and git-adds it (the flake only sees committed/staged
#      files; nixos-generate-config may be missing on a bare system, in
#      which case it runs via nix-shell, same for git);
#   3. renames any pre-existing /etc/nixos aside (the flake is the source of
#      truth; the old dir is kept, not deleted);
#   4. runs nixos-rebuild switch --flake /root/nixos_config#boxxo with
#      NIX_CONFIG enabling flakes on a bare installed system. The first
#      build fetches the system closure (mostly from cache) — a few
#      minutes on a fresh machine; no seance/desktop stack is involved
#      (boxxo imports none of packages.nix);
#   5. moves the repo to /home/boxxo/nixos_config (chown boxxo:users) and
#      wires the per-host shell shim (hosts/boxxo/bashrc.sh) into
#      ~/.bashrc, so `nyx` works there afterwards;
#   6. prints the ssh endpoint.
#
# NOT for the live ISO: this switches the RUNNING system. If the current
# install is unusable, install first (or nixos-install against this flake),
# then run this on the booted result.
set -euo pipefail

HOST=boxxo
STAGE=/root/nixos_config
FINAL=/home/boxxo/nixos_config
# MAC of the mini-PC (arp 2026-12-18). Router DHCP reservation applied
# 2026-12-18: 00:a6:2b:cb:45:8b -> 192.168.0.10. Update if the NIC changes.
BOX_MAC="00:a6:2b:cb:45:8b"

die() { echo "boxxo-setup: $*" >&2; exit 1; }
info() { echo "boxxo-setup: $*"; }

# git, even when a freshly installed system does not ship one.
run_git() {
  if command -v git >/dev/null 2>&1; then
    git "$@"
  elif command -v nix >/dev/null 2>&1; then
    info "git not installed — running via nix-shell"
    local quoted="" a
    for a in "$@"; do quoted+="$(printf '%q ' "$a")"; done
    nix-shell -p git --run "git $quoted"
  else
    die "neither git nor nix available"
  fi
}

# --- 0. root ---
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null 2>&1 || die "must run as root"
  exec sudo bash "$0" "$@"
fi

# --- 1. locate the repo ---
REPO_SRC="${1:-}"
if [ -z "$REPO_SRC" ]; then
  if [ -f "$PWD/flake.nix" ] && [ -d "$PWD/hosts" ]; then
    REPO_SRC="$PWD"
  else
    for d in /media/* /run/media/* /mnt/*; do
      if [ -f "$d/flake.nix" ] && [ -d "$d/hosts" ]; then
        REPO_SRC="$d"; break
      fi
      if [ -f "$d/nixos_config/flake.nix" ] && [ -d "$d/nixos_config/hosts" ]; then
        REPO_SRC="$d/nixos_config"; break
      fi
    done
  fi
fi
[ -n "$REPO_SRC" ] || die "no repo found — pass it as the first argument or plug in the USB stick"
[ -f "$REPO_SRC/flake.nix" ] && [ -d "$REPO_SRC/hosts" ] || die "$REPO_SRC is not this repo (no flake.nix + hosts/)"
REPO_SRC="$(cd "$REPO_SRC" && pwd)"
info "repo: $REPO_SRC"

# The flake only sees committed/staged files: warn if the source tree is
# dirty, because the build will use HEAD + staged, not the working copy.
if command -v git >/dev/null 2>&1 && [ -d "$REPO_SRC/.git" ]; then
  if [ -n "$(git -C "$REPO_SRC" status --porcelain)" ]; then
    info "WARNING: source repo has uncommitted changes — the build uses HEAD + staged only"
  fi
fi

# --- 2. stage the copy ---
[ -e "$STAGE" ] && die "$STAGE already exists — remove it first if you really mean to redo this"
mkdir -p /root
cp -a "$REPO_SRC" "$STAGE"
# Restore exec bits lost on FAT/exFAT sticks (the git index remembers them).
if [ -d "$STAGE/.git" ]; then
  while IFS= read -r f; do
    [ -n "$f" ] && chmod +x "$STAGE/$f"
  done < <(run_git -C "$STAGE" ls-files -s | awk '$1 == "100755" { print $4 }')
fi

# --- 3. hardware config for THIS machine ---
HW="hosts/$HOST/hardware-configuration.nix"
[ -f "$STAGE/$HW" ] || die "missing $STAGE/$HW — is this checkout's hosts/$HOST intact?"
if command -v nixos-generate-config >/dev/null 2>&1; then
  nixos-generate-config --show-hardware-config > "$STAGE/$HW"
elif command -v nix >/dev/null 2>&1; then
  info "nixos-generate-config not installed — running via nix-shell"
  nix-shell -p nixos-install-tools --run 'nixos-generate-config --show-hardware-config' > "$STAGE/$HW"
else
  die "neither nixos-generate-config nor nix available"
fi
grep -q 'fileSystems' "$STAGE/$HW" || die "generated hardware config has no fileSystems — refusing to continue"
run_git -C "$STAGE" add "$HW"
info "hardware configuration generated + staged"

# --- 4. rename the old /etc/nixos aside ---
if [ -d /etc/nixos ]; then
  mv /etc/nixos "/etc/nixos.pre-flake.$(date +%Y%m%d%H%M%S)"
  info "old /etc/nixos renamed aside"
fi

# --- 5. first switch ---
info "nixos-rebuild switch --flake $STAGE#$HOST (first build fetches the closure — a few minutes)"
NIX_CONFIG="experimental-features = nix-command flakes" \
  nixos-rebuild switch --flake "$STAGE#$HOST"

# --- 6. relocate the repo + wire the shell shim ---
getent passwd "$HOST" >/dev/null || die "user $HOST does not exist after the switch — unexpected"
mkdir -p "/home/$HOST"
[ -e "$FINAL" ] && die "$FINAL already exists — refusing to overwrite"
mv "$STAGE" "$FINAL"
chown -R "$HOST:users" "/home/$HOST"
BASHRC="/home/$HOST/.bashrc"
if ! grep -q "hosts/$HOST/bashrc.sh" "$BASHRC" 2>/dev/null; then
  echo "[ -f $FINAL/hosts/$HOST/bashrc.sh ] && . $FINAL/hosts/$HOST/bashrc.sh" >> "$BASHRC"
fi
chown "$HOST:users" "$BASHRC"
info "repo now at $FINAL, shell shim wired into $BASHRC"

# --- done ---
IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
[ -n "$IP" ] || IP="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
info "done."
info "Next: give boxxo its sudo password — 'sudo passwd boxxo' (root needs no old password)"
info "Then, from another machine:"
info "  ssh $HOST@${IP:-<ip>}   (router-reserved address: $BOX_MAC -> 192.168.0.10)"
info "And: commit + push $HW from boxxo once its content is verified"