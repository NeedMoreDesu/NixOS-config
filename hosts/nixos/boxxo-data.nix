# Mount parts of boxxo's /data SSD on this desktop over SSHFS, so they show up
# as plain local paths that Dolphin and any other app can read/write:
#
#   /mnt/boxxo-mika        -> boxxo:/data/mika     (mika's private area)
#   /mnt/boxxo-public-wr   -> boxxo:/data/public   (the public drop-box, admin view)
#
# This replaces the earlier single all-of-/data mount at /mnt/boxxo-data: /data
# is now split into per-purpose directories on boxxo (see hosts/boxxo/default.nix
# — data-layout), and only the two we actually want on the desktop are mounted.
#
# Why SSHFS + a systemd automount (rather than using the FTP share here):
#   * boxxo already runs sshd (key-only) and owns /data; SSH is already there,
#     already encrypted, and already trusted from this host — no extra daemon,
#     auth, or firewall rule on the desktop side.
#   * A `fileSystems` entry with `x-systemd.automount` gives mount-on-first-
#     access semantics: nothing mounts at boot (a powered-off boxxo can never
#     slow boot or hang a mount unit), and the first touch of the path — e.g.
#     opening it in Dolphin — triggers the mount. After it sits idle it unmounts
#     again, so there's never a stale, hanging mountpoint.
#   * Both mounts run as `boxxo`, the owner of /data, so this side is fully
#     read-write. The anonymous guest (read-only) view of /data/public is a
#     separate thing, served over FTP by boxxo and reached as
#     ftp://boxxo.minuet-liberty.ts.net — the `-wr` suffix here marks this as
#     the writable/admin view, not the guest one.
#
# Identity — the mount unit runs as ROOT (systemd does the mounting), so it
# cannot lean on mika's ~/.ssh/config or default keys. We therefore supply the
# login user (boxxo@boxxo) and the key (IdentityFile) explicitly. The hostname
# "boxxo" resolves system-wide through Tailscale MagicDNS (getent hosts boxxo),
# not merely via the user's ssh config, so root's ssh reaches it too. The key
# file is 0600 and mika-owned; root may read it and ssh accepts a 0600 private
# key regardless of who owns it.
#
# Ownership — sshfs defaults to `idmap=none`, i.e. files keep their REMOTE
# uid/gid. /data is owned by `boxxo`, which is uid 1000 on boxxo (its only
# user), and mika is uid 1000 here as well — so the files present as
# mika:users and are fully readable/writable by mika with no remapping.
# `allow_other` lets the non-root Dolphin process into the root-mounted FUSE
# filesystem, and `default_permissions` makes the kernel enforce file modes.
{ pkgs, ... }:
let
  # Options shared by both mounts. Everything host/key-specific lives here so
  # the two fileSystems entries stay a one-liner each.
  sshfsOpts = [
    # Mount on first access, not at boot; it is a network filesystem, so order
    # it after the network is up.
    "noauto"
    "_netdev"
    "x-systemd.automount"
    # Unmount after 5 min unused so a powered-off boxxo never leaves a stale,
    # hanging mountpoint. Raise or drop this to keep it mounted persistently.
    "x-systemd.idle-timeout=300"
    # Let non-root (Dolphin, as mika) into the root-mounted FUSE fs, and have
    # the kernel enforce the file permissions.
    "allow_other"
    "default_permissions"
    # Resilience: ride out a brief boxxo/network blip, and notice a truly dead
    # connection instead of hanging forever.
    "reconnect"
    "ServerAliveInterval=15"
    "ServerAliveCountMax=3"
    # Root-run mount => give user + key explicitly (root has no ~/.ssh).
    "IdentityFile=/home/mika/.ssh/id_ed25519_boxxo"
    # First connection TOFU-accepts boxxo's host key into root's known_hosts.
    "StrictHostKeyChecking=accept-new"
  ];
in
{
  # sshfs is not pulled in by anything else on this host; the `fuse.sshfs`
  # mount type needs its binary on PATH. Kept here (not in packages.nix) so the
  # mount and its one dependency live together. (boxxo needs the same package
  # as the remote half — see hosts/boxxo/default.nix.)
  environment.systemPackages = [ pkgs.sshfs ];

  # allow_other is used by the mounts below. They are mounted by root (systemd),
  # which may use allow_other without any fuse.conf change, but enabling
  # user_allow_other too means a manual/`gvfs` mount by mika would not be
  # silently refused — belt and braces.
  programs.fuse.enable = true;
  programs.fuse.userAllowOther = true;

  # The mountpoints do not exist by default — /mnt isn't even present on this
  # host — so create them for the automounts to attach to. Root-owned like the
  # rest of /mnt; the mounted filesystem itself is what mika accesses
  # (allow_other).
  systemd.tmpfiles.rules = [
    "d /mnt 0755 root root -"
    "d /mnt/boxxo-mika 0755 root root -"
    "d /mnt/boxxo-public-wr 0755 root root -"
  ];

  fileSystems."/mnt/boxxo-mika" = {
    device = "boxxo@boxxo:/data/mika";
    fsType = "fuse.sshfs";
    # No fsck for a remote/FUSE mount: without this NixOS writes pass=2 into
    # /etc/fstab (fuse.sshfs is not in its skip-check list) and systemd would
    # try to fsck a non-existent block device at boot. noCheck => pass 0.
    noCheck = true;
    options = sshfsOpts;
  };

  fileSystems."/mnt/boxxo-public-wr" = {
    device = "boxxo@boxxo:/data/public";
    fsType = "fuse.sshfs";
    noCheck = true;
    options = sshfsOpts;
  };
}