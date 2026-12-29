# boxxo: the `/data` SSD

boxxo's second disk — a **Kingston SNV3S4000G** NVMe (nominally 4 TB, 3.6 TiB
usable) — is mounted at `/data` as a plain, unencrypted ext4 data drive owned by
the `boxxo` user. It's bulk storage; nothing bootable lives on it. The whole
disk is a single ext4 filesystem: one GPT partition filling the drive, no boot
bits, no reschedules — the simplest "linux-style" data-drive layout.

## Layout

| | |
| --- | --- |
| Disk | `/dev/nvme0n1` — KINGSTON SNV3S4000G, 3.6 TiB |
| Partition table | GPT, one `Linux filesystem` entry |
| Partition | `/dev/nvme0n1p1`, filling the disk (from sector 2048) |
| Filesystem | ext4, label `data` |
| UUID | `a5be6724-0e74-47e9-8763-da275ceca582` |
| Mount point | `/data`, options `noatime` |

## Why no encryption

The drive is **not** LUKS-encrypted, deliberately. The key for an encrypted data
drive would have to live on boxxo itself — an always-on, unattended server — so
encryption would add passphrase/file friction and an extra failure mode without
really protecting the data against an attacker who already has the machine. If
the threat model ever changes (e.g. the drive gets removed from the box), re-lay
it out with LUKS and keep the key off-box.

## The mount

From `hosts/boxxo/default.nix`:

```nix
fileSystems."/data" = {
  device = "/dev/disk/by-uuid/a5be6724-0e74-47e9-8763-da275ceca582";
  fsType = "ext4";
  options = [ "noatime" ];
};
```

- Mounted **by UUID**, not `/dev/nvme0n1p1`, so the mount is stable across device
  renaming and controller re-enumeration.
- `noatime` — a data store doesn't need access-time updates; this skips a write
  on every read.
- NixOS writes this into the generated `/etc/fstab`; systemd's fstab-generator
  turns it into `data.mount`, which is pulled in by `local-fs.target`, so the
  drive is up early in boot (before multi-user services). Confirm with
  `systemctl list-dependencies local-fs.target`.

## Ownership: writable by `boxxo`

ext4 records ownership on the filesystem itself, and a fresh `mkfs.ext4` leaves
the root directory `root:root` — so the drive isn't writable by `boxxo` out of
the box. A oneshot service re-asserts ownership on every boot:

```nix
systemd.services.data-ownership = {
  description = "Make /data writable by boxxo";
  wantedBy = [ "multi-user.target" ];
  after = [ "local-fs.target" ];
  serviceConfig = {
    Type = "oneshot";
    RemainAfterExit = true;
    ExecStart = "${pkgs.coreutils}/bin/chown boxxo:users /data";
  };
};
```

- **Ordered after `local-fs.target`** so `/data` is already mounted when the
  chown runs. Otherwise it would chown the empty mountpoint directory in the root
  filesystem, which the mount then shadows — a silent no-op. (`data.mount` is
  part of `local-fs.target`, so this ordering is sound.)
- **Non-recursive**: only the mountpoint's ownership is reset; directories
  `boxxo` creates underneath inherit his ownership, and the service never stomps
  on nested contents.
- The chown is idempotent and re-runs every boot, so ownership survives the
  filesystem ever being recreated.

`lost+found` stays `root:root 0700` — that's the ext4/fsck convention (fsck runs
as root and uses the directory to stash orphaned inodes after a crash). The
non-recursive chown deliberately leaves it alone; boxxo never needs to write to
it.

## What lives on it

`data-layout` (a oneshot ordered after `local-fs.target`,
`data-ownership.service`, and `systemd-tmpfiles-setup.service`) carves `/data`
into three directories, all `boxxo:users`:

| Directory | Mode | Purpose |
| --- | --- | --- |
| `/data/public` | `0755` | shared drop-box — read-only for guests |
| `/data/public/inbox` | `0777` | the guest-writable corner of the drop-box |
| `/data/mika` | `0755` | mika's private area — never shared |

The read/write split is enforced purely by these modes, not inside any daemon,
so it holds for every transport — FTP, SFTP, or local.

`/data/public/inbox` is the mountpoint of a **capped 300 GiB** area: a sparse
ext4 loopback image (`/data/inbox.img`) that a `data-inbox` oneshot mounts and
then `chmod 0777`s. The cap *is* the image size; `mke2fs` runs once
(marker-guarded) and an already-present mount is skipped, so restarts never
wipe the inbox.

## How it's shared

No accounts, no passwords — two transports:

- **`/data/public` — anonymous FTP, tailnet-only.** Port 21 and the passive
  range 50000-50100 open on `tailscale0` only, so the Tailscale ACL is the gate
  and FTP never touches the LAN; Tailscale is WireGuard, so the plaintext
  payload is already encrypted in transit — the only reason FTP is acceptable
  here. vsftpd `chroot()`s every anonymous session to `/data/public`, so a guest
  can't reach `/data/mika`. The Unix guest is `ftp`; attribution is by the
  client's Tailscale IP, recorded per transfer in
  `/home/boxxo/logs/ftp/xferlog` — one line per real upload/download, folder
  browsing never logged. Connection events go to `journalctl -u vsftpd`. From
  the desktop the guest view is `ftp://boxxo.minuet-liberty.ts.net`.
- **`/data/mika`, plus a writable view of `/data/public` — SFTP**, reached from
  the desktop as Dolphin bookmarks: `sftp://boxxo@boxxo/data/mika` and
  `sftp://boxxo@boxxo/data/public` (the same key-only `boxxo@boxxo` login as
  `ssh boxxo`). Deliberately no mount: the sshfs mounts these replace made
  Dolphin "delete" by moving files into a `.Trash-1000` directory on the
  remote, which the read-only root of `/data/public` then refused; the SFTP KIO
  slave removes files in place, so no trash directory is ever involved.

## Verification

```sh
findmnt /data                          # /dev/nvme0n1p1 on /data, ext4, rw,noatime
ls -ld /data                           # drwxr-xr-x boxxo users ...
sudo -u boxxo touch /data/.w && sudo rm /data/.w   # writable by boxxo
systemctl status data-ownership        # active (exited)
```

If `/data` is ever root-owned again (e.g. the filesystem was recreated and the
service hasn't run yet), `sudo systemctl start data-ownership` re-asserts
ownership without a reboot.