# Full disk encryption (deferred 2026-12-05)

**Status: not started, parked deliberately.** Revisit only together with the
consistency checklist at the bottom — partial disk encryption on this machine
would be security theatre, not hardening.

## Why it came up

Aerion (since removed; see `docs/history/aerion.md`) wrote all synced mail
bodies into a plaintext SQLite file (`~/.local/share/aerion/aerion.db`). That
prompted the question of whether the whole root filesystem should be
LUKS-encrypted.

## State as of parking (measured, 2026-12-05)

| Fact | Value |
| --- | --- |
| Disk | `nvme0n1` 953.9 G Kingston `SFYR2S1T0`, NVMe |
| Layout | `p1` 1 G vfat `/boot` (ESP, systemd-boot), `p2` 952.9 G ext4 `/` |
| Encryption | none — no LUKS, no LVM, no TPM2 enrollment, no Secure Boot |
| Swap | none (`swapDevices = []`), so no hibernation and no swap leak |
| OS | NixOS 27.05 unstable, kernel 6.18.64, cryptsetup 2.8.8 |
| CPU crypto | Ryzen 7 9800X3D: AES-NI + VAES + AVX-512; `/proc/crypto` exposes `xts(aes)` as `xts-aes-vaes-avx512`, priority 800 |
| Unencrypted baseline (fio, io_uring, `O_DIRECT`) | seq read 1 M QD16 **6 693 MiB/s**; seq write 1 M QD8 **2 310 MiB/s**; 4 k randread QD32×2 **529 k + 408 k IOPS** |
| Crypto headroom (same silicon, `openssl speed -evp aes-256-xts`, one core) | 32.3 GB/s @8 K, 21.8 GB/s @1 K, 8.5 GB/s @256 B |

Perf verdict, if it is ever done: cipher ~3–5× faster than the drive, so
expect ~0–3 % on sequential, ~5–10 % fewer 4 k IOPS at high queue depth, and
+5–15 µs per I/O at QD1. Desktop-irrelevant. `bypassWorkqueues = true` on the
LUKS device recovers most of the random-IO cost.

## Why parked

- **Backups are the actual weak link.** The external USB SSDs holding backups
  are unencrypted; encrypting the internal disk while the copies sit in a
  drawer in the clear buys nothing against the realistic threats.
- **Partial coverage looks like protection but isn't.** Consistency checklist
  below must be part of the same piece of work.
- Desktop, not a laptop: no commute/theft scenario. Threat model that remains
  is "disk RMA'd / sold / machine left unattended with a live USB".

## Route A — clean re-layout (preferred when it happens)

Backup → live USB → wipe `p2` → `luksFormat` → `mkfs.ext4` → restore.

- Backup volume needed is small: `du` accounts for ~135 G total, of which
  `/nix` (48 G) is rebuildable from cache.nixos.org, `~/models` (36 G) is
  re-downloadable, and `/tmp/opencode` (38 G) is disposable. Irreplaceable
  data is a few tens of gigs → a 250 G external SSD suffices.
- `df` reports ~480 G used against that ~135 G of `du` output — unresolved
  (deleted-but-open files or unreadable dirs). Re-check before sizing a
  backup drive.
- Optional during the reinstall: LVM under the fs (snapshots, future `/home`
  split, swap-for-hibernation), and a bigger ESP.
- **Increase ESP headroom / lower `configurationLimit`**: currently 20
  generations on a 1 G ESP (42 M used today). LUKS-capable initrds are
  bigger; 8–10 generations is safer if initrd features (network, ssh,
  plymouth) are ever added.

## Route B — encrypt the existing ext4 in place

Supported since cryptsetup 2.3.7 (have 2.8.8). Unmounted device, live USB:

```bash
e2fsck -f /dev/nvme0n1p2
resize2fs /dev/nvme0n1p2 940G      # ensure the tail ≥32 MiB is unused
cryptsetup reencrypt --encrypt --type luks2 \
  --cipher aes-xts-plain64 --key-size 512 --pbkdf argon2id \
  --reduce-device-size 64m /dev/nvme0n1p2
cryptsetup open /dev/nvme0n1p2 cryptroot
resize2fs /dev/mapper/cryptroot    # grow back into the mapper
```

Then `nixos-enter` into the mapped root, flip the config (below),
`nixos-rebuild boot`, reboot into the unlock prompt.

- Resumable: `SIGINT` is safe, re-run to continue; abrupt power loss needs
  `cryptsetup repair`. The man page's "ALWAYS BE SURE YOU HAVE RELIABLE
  BACKUP" is not boilerplate — `resize2fs` shrink is the risky step.
- Leaves stale plaintext in sectors the data shift skipped; `fstrim` on the
  mapper afterwards.
- Wall clock ≈ 1–2 h (fsck + shrink + one full 950 G rewrite at ~1.5 GB/s);
  Route A is 2–4 h but mostly unattended copying and gives a clean layout.

## NixOS side

```nix
# hosts/nixos/hardware-configuration.nix
boot.initrd.luks.devices."cryptroot".device = "/dev/disk/by-uuid/<luks-uuid>";
fileSystems."/" = { device = "/dev/mapper/cryptroot"; fsType = "ext4"; };
# /boot stays the plaintext vfat ESP
```

Scripted stage 1 no longer exists in this nixpkgs (`preLVM` throws,
"Scripted stage 1 has been removed"), so this is systemd-initrd +
`systemd-cryptsetup`. Useful options on the device: `allowDiscards`
(default false — TRIM inside LUKS leaks which blocks are free; prefer a
periodic `fstrim`), `bypassWorkqueues`, `crypttabExtraOpts`.

**`/boot` stays plaintext with systemd-boot.** Kernel, initrd and cmdline are
editable by anyone with physical access, so an evil maid can capture the
passphrase. Doing this properly means `lanzaboote` (Secure Boot) plus TPM2
auto-unlock sealed to the signed chain:

```bash
systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 /dev/nvme0n1p2
```

Without Secure Boot, TPM2 sealing to PCR 7 is theatre — skip the TPM and use a
passphrase (LUKS2 argon2id). Adding a TPM2 keyslot does not remove the
passphrase slot (do not lock yourself out of your own disk).

## Consistency checklist (must all be true or the work is pointless)

- [ ] Backup USB SSDs encrypted (LUKS + LVM, or at minimum a vault file per
      backup generation) — today they are plaintext.
- [ ] Backups not kept permanently plugged into the running machine; the
      mapping key is in RAM while mounted.
- [ ] Swap story decided. No swap today; if it is ever added, it must be
      encrypted (or zram-only) — a plaintext swap partition silently
      exfiltrates mail.
- [ ] Hibernation not blindly enabled later (writes RAM, incl. the LUKS key,
      to disk).
- [ ] Suspend: S3 keeps the volume key in RAM (cold-boot/DMA). Accept or
      disable.
- [ ] Other removable media and cloud sync paths (`~/temp`, opencode caches,
      Screenshots dir) reviewed — they are all inside `/home`, so they are
      covered once the root is, but anything copied out is not.
- [ ] Single-user/rescue boot path re-tested: no initrd rescue shell that
      silently gives a root shell on an unencrypted `/`.
- [ ] Existing plaintext remnants after Route B: `fstrim` pass, or accept.
- [ ] Verified restore from backup *before* wiping anything.

## Threat model reminder

FDE protects data at rest (powered off, disk removed, resale). It does not
protect a running system: every process running as `mika` (including AI agents
with shell access) reads decrypted mail exactly as before, and it does nothing
for an attacker who can edit `/boot`.
