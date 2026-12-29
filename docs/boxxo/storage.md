# boxxo: the `/data` SSD

boxxo's second disk — a **Kingston SNV3S4000G** NVMe (nominally 4 TB, 3.6 TiB
usable) — is mounted at `/data` as a plain, unencrypted ext4 data drive owned by
the `boxxo` user. It's bulk storage; nothing bootable lives on it.

The drive arrived from a Windows machine as NTFS with a leftover 16 MiB
`msftres` partition. It was wiped and re-laid out as a single Linux-filesystem
partition — the simplest "linux-style" drive: the whole disk is one ext4
filesystem, no boot bits, no reschedules.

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

ext4 records ownership on the filesystem itself, and `mkfs.ext4` leaves the root
directory `root:root` — so a freshly made drive is *not* writable by `boxxo`. A
oneshot service re-asserts ownership on every boot:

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
  filesystem ever being recreated. In practice it's a one-time change that is
  re-asserted.

## How it was set up

One-time, as root on the booted boxxo system, wiping the Windows NTFS layout:

```sh
# 1. Erase the old GPT + NTFS signatures, then lay a fresh single-partition GPT.
#    The `name=` line is what makes sfdisk create one partition filling the disk.
sudo wipefs -a /dev/nvme0n1
printf 'label: gpt\nname="data"\n' | sudo sfdisk /dev/nvme0n1

# 2. Clear any residual fs signature on the new partition, then make ext4.
sudo wipefs -a /dev/nvme0n1p1
sudo mkfs.ext4 -L data /dev/nvme0n1p1
```

`sfdisk` (util-linux) is used because `sgdisk`/`parted` aren't installed on the
stock boxxo system. After this, the `fileSystems` and `data-ownership` entries
above are committed and applied with a normal rebuild (`nyx`).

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