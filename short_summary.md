# short_summary.md

Entry point for this machine's NixOS config. Detailed manual lives in
[`docs/`](docs/). Repo: `~/nixos_config` (git-tracked; the flake only sees
committed/staged files, so `git add` before rebuilding after adding new
files).

Mode of operations for AI assistants: commit incrementally — each finished
change gets its own commit right away, don't batch up edits and don't wait to
be asked. This repo is often worked on in parallel, on tangentially different
areas, by several different AIs: commit carefully and stage only what you
wrote.

## You are in a box (and `nyx` is the user's)

This repo is normally worked on through `nyvibe` (pi) or `nyoc` (opencode);
both launch `box -s` (system mode) with this file as the prompt — see
[sandbox](docs/sandbox.md). In the box `/` is read-only and HOME is masked
behind a tmpfs holding only an allowlist: `~/nixos_config` and `~/temp`
read-write, `~/models` read-only, `~/.pi`, nix/opencode state. Anything else
under `$HOME` — `~/Documents`, and any `file://` flake input pointing outside
the allowlist — is not there, and `sudo` is blocked ("no new privileges"). The
host loopback AI-service ports (8088, 8090, 8092) are forwarded, so curl
reaches them even though the rest of the network is egress-only.

**`nyx` (the rebuild) is `sudo bash rebuild.sh`: only the user runs it — you
suggest it, never run it** (it fails in the box), and likewise anything needing
root or a masked path. A `file://` flake input outside the allowlist (e.g.
seance's `~/Documents/code/opensource/seance`) fails to *evaluate* in the box
yet builds fine on the host — an environment artifact, not your change; tell
the user to run `nyx`.

## What this system is

NixOS unstable (`nixpkgs#nixos-unstable`), configured hosts `nixos` (this
desktop) and `boxxo` (headless server mini-PC, 192.168.0.10 — server-shaped
module subset + SSH + Tailscale exit node; see [hosts](docs/hosts.md) and
[boxxo](docs/boxxo_short_summary.md)); multi-host-ready:
`nixosConfigurations.<name>` via `mkHost`.

KDE Plasma 6 + SDDM (Wayland), PipeWire, CUPS, NetworkManager, Bluetooth,
Tailscale (client — boxxo is the exit node; one-time `sudo tailscale up`).
User `mika`; AI CLIs (`opencode`, `pi`) from numtide's
`llm-agents.nix`. Emacs config is its own repo: a Prelude fork in
`~/.emacs.d` (GitHub, auto-cloned by `home/emacs.nix` on first activation).

## Rebuild

```
nyx
```

`nyx` → `rebuild.sh` → `nixos-rebuild switch` plus the xremap restart.
Flags: `-u` update, `-l` logout, `-r` reboot, `-k` re-apply Plasma to the
live session. See [rebuild](docs/rebuild.md) and
[update pins](docs/pins.md).

## Docs

| Doc | Subject |
| --- | --- |
| [rebuild](docs/rebuild.md) | `nyx`/`rebuild.sh`, flags, generations, GC, Nix eval gotchas. |
| [pins](docs/pins.md) | Flake updates, per-package holds, rollback, input policy. |
| [hosts](docs/hosts.md) | Hosts vs shared config; adding a host. |
| [layout](docs/layout.md) | File-by-file repository map. |
| [keyboard](docs/keyboard.md) | XKB, keyd, xremap, KWin shortcuts, all input debugging. |
| [plasma](docs/plasma.md) | Panel, top bar, custom plasmoids, kscreen, KWin remax. |
| [seance](docs/seance.md) | Terminal multiplexer config and keybinds. |
| [agent browser](docs/agent-browser.md) | Dedicated CDP Chromium, `ab`, skill copy. |
| [sandbox](docs/sandbox.md) | `box` project/system modes, pasta network, secrets. |
| [packages](docs/packages.md) | System packages, Steam, LLM CLIs, Syncthing. |
| [cpu](docs/cpu.md) | `cpu-bench` harness: Curve Optimizer A/B — sustained all-core load with Tctl/watt/clock sampling, stability checks. Stock baseline + CO −20 A/B done: **keep −20** (−13–19 °C, AES-NI MT +4.8 % at Tjmax, stable). |
| [AOC monitor](docs/aoc_agon_monitor.md) | AG326UD DDC/CI reverse engineering; exact Pixel Refresh packet and `i2ctransfer` command. |
| [embeddings](docs/embeddings.md) | llama.cpp ROCm embedding server (EmbeddingGemma 2 Q8), omni input; activation pending; vLLM/SGLang for video later. |
| [lfm-vl](docs/lfm-vl.md) | Local LFM2.5-VL-1.6B Q4_K_M vision-language sidecar on 8090, 5k context, `ai on lfm`; no autostart. |
| [radiance](docs/radiance.md) | Radiance 2.8.0 on gfx1201, Qwen4-35B-A3B IQ4R-V4, deployed at 1 x 128k / 13.5 GiB since 2026-12-12 (13 GiB before;cold prefill ~5,100 tok/s flat to the cap, 25.6 s for a 130k prompt, decode ~196 tok/s, no host-pool starvation over two sweeps; one agent thread; 2 x 128k is 12-45 % slower per request and only 1.2-1.3x faster with two different sessions in flight, 2 x 64k is fastest on eight short jobs), SSD-tier experts, port 8092, default `-l` local model in pi/opencode (`ai on qwen4`, no autostart). Full bench: [docs/locallama](docs/locallama/radiance_qwen4_bench.md). |
| [muse-glimmer](docs/muse-glimmer.md) | Local Muse-Glimmer-1.5-30B IQ3_S_RCO (uncensored, dense 30B) text-only sidecar on 8093, 128k at q8_0 KV, `ai on muse`; no autostart. Vision deferred (llama.cpp lacks the muse-glimmer-1.5 projector). Measured: decode ~34 tok/s flat to 28k, prefill ~98% KV-cache reuse. |

`docs/history/` holds setups that are no longer present:
[Inkling](docs/history/inkling.md),
[Bluetooth paging](docs/history/bluetooth-reconnect.md),
[Toshy](docs/history/toshy.md), [pasteboard](docs/history/pasteboard.md),
[Aerion](docs/history/aerion.md).

## Plans

`plans/` is transient implementation state, not documentation: one `.md` per
unfinished change (problem/evidence, chosen design, exact files, checklist).
When a plan lands, move the durable behavior and current state into the matching
`docs/` page and delete the plan file (don't delete plans/ folder). Rejected
ideas are buried under `plans/bad_ideas/` instead. Don't link plans as
long-term docs.

Open: `plans/cpu-bench.md` (harness implemented, `co20` A/B landed — keep −20;
free-closure verified; `full` mode intentionally skipped — plan ready to
archive); `plans/boxxo-services-monitoring.md` (not implemented, open questions pending); `plans/radiance-upstream-migration.md` (not implemented — Codeberg nuked the repo over its AI-code ToS ban; new home `git.radiance.stilldeadco.de/radiance/radiance-ro` located and verified, build currently broken on the dead tarball). The Inkling GPU-headroom plan was
rejected and moved to `plans/bad_ideas/inkling-gpu-headroom.md`; the
Qwen4/Radiance batching plan was measured. 1 x 128k at a 13 GiB cap is deployed
since 2026-12-11: a second slot measured 12-45 % slower on every request for
the one-thread workload, only 1.2-1.3x faster with two different sessions live
at once, and worse at resuming a parked session. 2 x 64k is still the fastest
on the eight short jobs. (The 2026-12-10 follow-up measured 3 x 128k + 1.5 GiB
of budget as faster than 2 x 128k with two streams, but it was reverted: with a
heavy desktop the 12 GiB cap backed only 71 % of the 3 x 128k carve and the
smaller slab starved the expert mover.) See [radiance](docs/radiance.md).

`ideas/` is for work that was considered and deliberately parked, not
scheduled: the write-up of what it would take, why not now, and what would have
to be true to revisit. A landed idea becomes a plan or a `docs/` page.
Currently: `ideas/disk-encryption.md` (full-disk LUKS, deferred 2026-12-05).

## Ground rules

- Git repo is the source of truth; `/etc/nixos/` is obsolete.
- XKB options are NixOS-managed (`modules/desktop.nix`) — don't use the
  Keyboard KCM. See [keyboard](docs/keyboard.md#kde-keyboard-kcm-hijacks-xkb-options-2026-11-08).
- Don't run `agent-browser install`. See [agent browser](docs/agent-browser.md#do-not-run-agent-browser-install).
- Local AI services (`llama-embed`, `llama-vl`, `llama-muse`, `radiance-qwen4`) have
  **no autostart**; start them by name with `ai on -l` / `ai on lfm` /
  `ai on muse` / `ai on qwen4`, stop with `ai off`. See [radiance](docs/radiance.md)
  and [muse-glimmer](docs/muse-glimmer.md).
- `stateVersion` is pinned in `hosts/nixos/default.nix` — never bump it.
