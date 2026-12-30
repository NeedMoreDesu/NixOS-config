# boxxo: the `/data` SSD

boxxo's second disk — a **Kingston SNV3S4000G** NVMe (nominally 4 TB, 3.6 TiB
usable) — is mounted at `/data` as a plain, unencrypted ext4 data drive. The
drive root is **`root:root 0755`**: it is the `chroot()` jail for boxxo's SFTP
account (see [How it's shared](#how-its-shared)), and sshd refuses a jail that
isn't root-owned. The writable areas are subdirectories owned by `boxxo`.
It's bulk storage; nothing bootable lives on it. The whole disk is a single
ext4 filesystem: one GPT partition filling the drive, no boot bits, no
reschedules — the simplest "linux-style" data-drive layout.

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

## Ownership: root-owned root, writable subdirectories

`/data` is the `ChrootDirectory` jail for the SFTP account (below), and sshd
checks the jail **unconditionally** (StrictModes or not): every component of
the path must be a root-owned directory that is not writable by group or
others (`session.c` `safely_chroot`, fatal `bad ownership or modes` — the test
is `st_uid != 0 || mode & 022`). So the drive root stays `root:root 0755`.
A oneshot service re-asserts that on every boot:

```nix
systemd.services.data-ownership = {
  description = "Keep /data root:root 0755 (sshd SFTP jail)";
  wantedBy = [ "multi-user.target" ];
  after = [ "local-fs.target" ];
  serviceConfig = {
    Type = "oneshot";
    RemainAfterExit = true;
    ExecStart = pkgs.writeShellScript "data-ownership" ''
      ${pkgs.coreutils}/bin/chown root:root /data
      ${pkgs.coreutils}/bin/chmod 0755 /data
    '';
  };
};
```

- **Ordered after `local-fs.target`** so `/data` is already mounted when the
  chown runs. Otherwise it would chown the empty mountpoint directory in the root
  filesystem, which the mount then shadows — a silent no-op. (`data.mount` is
  part of `local-fs.target`, so this ordering is sound.)
- **Non-recursive**: only the mountpoint itself is reset; the service never
  stomps on nested contents.
- Idempotent and re-runs every boot, so it survives the filesystem ever being
  recreated (mkfs leaves `root:root` anyway).

Consequence: **creating top-level entries directly under `/data` is a root-only
operation** now — the layout/inbox services own that. `boxxo`'s writable areas
are `/data/public` and `/data/mika` (below).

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
| `/data/public` | `0775` | shared drop-box — read-only for guests |
| `/data/public/inbox` | `0777` | the guest-writable corner of the drop-box |
| `/data/mika` | `0775` | mika's private area — never shared |

`public` and `mika` are **group-writable**: group `users` holds exactly the two
accounts that manage `/data` — `boxxo` (shell) and `sftp` (the jailed SFTP
account below) — so the SFTP account keeps the same write access `boxxo` had
when SFTP ran as `boxxo` itself. Guests are unaffected either way: FTP
sessions are chrooted to `/data/public` and run as `ftp`, who is not in group
`users`, so they only ever see the `other` `r-x` bits.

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
- **`/data` over SFTP — jailed to a dedicated account.** SFTP on boxxo exists
  *only* as the `sftp` account's session, whose filesystem root **is** `/data`
  (sshd `Match User sftp` + `ChrootDirectory /data` + `ForceCommand
  internal-sftp`; the session starts at the jail root, so the drive shows up
  as `/public` and `/mika`). Desktop bookmarks: `sftp://sftp@boxxo/mika` and
  `sftp://sftp@boxxo/public` — same key as `ssh boxxo` (the boxxo-specific
  ed25519 key; a leak reaches `/data` and nothing else). The `boxxo` account
  itself is **shell-only**: `allowSFTP = false` removes the module's global
  subsystem and a gate script takes its place that refuses every session, so
  there is no unjailed SFTP path left to bypass the jail. (sshd `Match` blocks
  key on user/host/address only — a `ChrootDirectory` can't be scoped to the
  subsystem alone, which is exactly why the jail needs its own account:
  jailing `boxxo` would chroot its shell sessions too.) Deliberately no mount:
  the sshfs mounts these replace made Dolphin "delete" by moving files into a
  `.Trash-1000` directory on the remote, which the read-only root of
  `/data/public` then refused; the SFTP KIO slave removes files in place, so
  no trash directory is ever involved.

## Verification

```sh
findmnt /data                          # /dev/nvme0n1p1 on /data, ext4, rw,noatime
ls -ld /data                           # drwxr-xr-x root root ... (the sshd jail)
ls -ld /data/public /data/mika         # drwxrwxr-x boxxo users ... (group-writable)
systemctl status data-ownership        # active (exited)
sftp sftp@boxxo                        # lands in the jail: ls -> public mika
sftp boxxo@boxxo                       # refused: gate script points to sftp@boxxo
```

If `/data` is ever not root-owned (e.g. the filesystem was recreated and the
service hasn't run yet), `sudo systemctl start data-ownership` re-asserts the
jail ownership without a reboot.