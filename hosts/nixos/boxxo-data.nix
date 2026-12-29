# Mount boxxo's /data SSD on this desktop over SSHFS, so it shows up as a plain
# local path (/mnt/boxxo-data) that Dolphin and any other app can read/write.
#
# Why sshfs + a systemd automount (rather than a separate file server):
#   * boxxo already runs sshd (key-only) and owns /data; SSH is already there,
#     already encrypted, and already trusted from this host — no SMB/NFS daemon
#     to stand up, authenticate, or firewall.
#   * A `fileSystems` entry with `x-systemd.automount` gives mount-on-first-
#     access semantics: nothing mounts at boot (a powered-off boxxo can never
#     slow boot or hang a mount unit), and the first touch of the path — e.g.
#     opening it in Dolphin — triggers the mount. After it sits idle it
#     unmounts again, so there's never a stale, hanging mountpoint.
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
{
  # sshfs is not pulled in by anything else on this host; the `fuse.sshfs`
  # mount type needs its binary on PATH. Kept here (not in packages.nix) so the
  # mount and its one dependency live together.
  environment.systemPackages = [ pkgs.sshfs ];

  # The mountpoint does not exist by default — /mnt isn't even present on this
  # host — so create it for the automount to attach to. Root-owned like the rest
  # of /mnt; the mounted filesystem itself is what mika accesses (allow_other).
  systemd.tmpfiles.rules = [
    "d /mnt 0755 root root -"
    "d /mnt/boxxo-data 0755 root root -"
  ];

  fileSystems."/mnt/boxxo-data" = {
    device = "boxxo@boxxo:/data";
    fsType = "fuse.sshfs";
    # No fsck for a remote/FUSE mount: without this NixOS writes pass=2 into
    # /etc/fstab (fuse.sshfs is not in its skip-check list) and systemd would
    # try to fsck a non-existent block device at boot. noCheck => pass 0.
    noCheck = true;
    options = [
      # Mount on first access, not at boot; it is a network filesystem, so
      # order it after the network is up.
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
  };
}