# CPU bench (`cpu-bench`)

Repeatable CPU / thermal / efficiency harness for A/B-ing BIOS settings —
mainly AMD PBO **Curve Optimizer** — on this machine (Ryzen 7 9800X3D,
8C/16T, Tjmax 95 °C). It is *not* a benchmark for publishing scores: every
test runs under sustained load while a background sampler records Tctl/Tccd1,
package energy (when readable) and effective clock, so each run yields score,
wall time, joules, score/W, max/avg temperature and avg/max watts. Standard
benchmarks (Cinebench, Geekbench, …) are short, boost-dominated and rarely
report sustained clocks or temps, and Curve Optimizer failures can be silent
— so stability and perf are measured together here.

Script: [`scripts/cpu-bench.sh`](../scripts/cpu-bench.sh), packaged as
`cpu-bench` in `modules/packages.nix`. Design history: `plans/cpu-bench.md`
(transient; deleted once this page is complete).

## Curve Optimizer in one paragraph

Every core has a firmware voltage/frequency curve. PBO Curve Optimizer applies
a per-core offset to it; a **negative** offset (e.g. −20 counts, a few mV per
count) requests less voltage at every frequency. Since P ≈ C·V²·f, less
voltage at the same clock means less power and heat — and at a fixed
PPT/thermal budget the freed headroom goes into higher sustained clocks, so
all-core loads (compiles) benefit, not just idle. Too much negative offset
causes instability: reboots, WHEA/MCE errors, or *silent wrong results*.
CO lives in BIOS (Asus: PBO → Curve Optimizer → Negative, all-core or
per-core); the OS can only measure it. −20 is a conservative start, −30 is
aggressive.

## Usage

```
cpu-bench [min|perf|soak|full] [options]
```

| Mode | Default time | Contents |
| --- | --- | --- |
| `min` (default) | ~2–3 min | 60 s all-core `stress-ng --cpu N --verify`, 2× (sysbench ST + MT) |
| `perf` | ~5–8 min | all perf tests, 2 reps each, sampler; no soak |
| `soak` | 30 min (`-t`) | stability soak only (stress-ng; mprime if available), sampler, MCE check |
| `full` | ~1–2 h | `soak` + all perf ×2 + per-core light load (2 min per physical core) |

| Flag | Meaning |
| --- | --- |
| `-t, --time DUR` | soak duration (`Ns`/`Nm`/`Nh`; default 30m) |
| `-l, --label NAME` | result label, e.g. `stock`, `co20` |
| `-c, --cores N` | MT threads (default `nproc`) |
| `-p, --cpu N` | ST pin CPU (default first online) |
| `--engine E` | `auto`\|`stressng`\|`mprime` (soak/full; default auto) |
| `--real-cmd 'CMD'` | time an arbitrary command (e.g. a real compile) as one test |
| `--no-confirm` | skip the confirmation prompt for long modes |
| `--list` | print modes/tests and exit |

ST tests run pinned to one CPU (`taskset`); MT uses all threads. Modes over
~5 min ask for confirmation unless `--no-confirm` (or a non-tty stdin, which
proceeds with a note). A `flock` on the results file refuses concurrent runs;
a non-trivial system load warns but does not block.

Inside the box (tools not in the system closure until the next `nyx`):

```
nix shell nixpkgs#stress-ng nixpkgs#sysbench nixpkgs#p7zip nixpkgs#openssl \
    nixpkgs#zstd -c bash ~/nixos_config/scripts/cpu-bench.sh min -l stock
```

## What a run records

- **TSV**: `~/.local/share/cpu-bench/results.tsv`, columns
  `utc, label, mode, test, threads, score, unit, wall_s, joules, score_per_W,
  max_Tctl_C, avg_W, max_W, status`. Accumulates across reboots — A/B is
  label vs label.
- **Per run**: `<utc>-<label>-<mode>.log` (human table + environment),
  `-sampler.csv` (0.5 s samples: `ts, mhz_avg, Tctl_mC, tccd1_mC, energy_uj`),
  `-raw/<test>.txt` (tool output).
- **Stability**: stress-ng verify exit status per test; after the run,
  `journalctl -k` is grepped for `machine check|mce:|hardware error|edac`
  since the run started, and `ras-mc-ctl --errors` is consulted if
  rasdaemon is active.

Sampler sources: k10temp found **by name** (Tctl/Tccd1 located via their
labels, `temp1`/`temp3` fallback); package energy from powercap
`intel-rapl:*/energy_uj` (on AMD the driver is still named `intel-rapl`),
with `max_energy_range_uj` wrap handling; effective clock from
`/proc/cpuinfo` (always available). turbostat/cpupower are used when present
(turbostat needs root).

## Interpreting results

Compare **label vs label** (e.g. `stock` vs `co20`) at similar ambient temp:

- Keep −20 if max Tctl drops ~5 °C or more, the sustained MT score is not
  lower, and stability is clean.
- Treat score differences as noise: <1 % for sysbench/zstd/openssl, <2.5 %
  for 7z b (2 reps, shared machine).
- Any verify failure, MCE, reboot or WHEA → back off 5 counts and rerun
  `soak`. **Never tune on a single `min` run.**
- Do not compare to published benchmark numbers; this is a relative harness.

## Baseline (this machine)

Recorded 2026-12-25, stock BIOS (no CO offset), `min` mode, label `stock`:

| test | threads | score | max Tctl | status |
| --- | --- | --- | --- | --- |
| stress-ng all-core 60 s | 16 | — | **89.2 °C** | ok |
| sysbench cpu ST | 1 | 6052.75 / 6057.91 events/s | 82.6 / 56.0 °C | ok |
| sysbench cpu MT | 16 | 49741.04 / 49810.88 events/s | 57.1 / 54.5 °C | ok |

Rep-to-rep spread <0.2 %. 0 verify failures, 0 MCE/EDAC lines. Under the
60 s all-core load Tccd1 spikes first (41→80 °C in 0.5 s) and Tctl lags ~1 s
before peaking — max Tctl is the headline number.

Soak baseline, same day, label `stock`, 30 min:

| test | threads | wall | max Tctl | max Tccd1 | status |
| --- | --- | --- | --- | --- | --- |
| stress-ng `--cpu 16 --verify` | 16 | 1800 s | **85.1 °C** | 87.6 °C | ok |

0 verify failures over 30 min, 0 MCE/EDAC lines. Note the run-to-run
temperature spread: the same load peaked at 89.2 °C (Tctl) in the 60 s run
but 85.1 °C in the 30 min run — ~4 °C of ambient/hysteresis noise. The
"keep −20 if ≥5 °C cooler" threshold is therefore near the noise floor:
compare same-mode runs and prefer two runs per label before believing a
small delta.

Perf baseline, same day, label `stock`, `perf` mode (2 reps each; clean
re-run after the zstd `-T` fix — the first run's zstd MT rows duplicated ST
and were dropped):

| test | threads | rep 1 | rep 2 | spread | max Tctl |
| --- | --- | --- | --- | --- | --- |
| sysbench cpu ST | 1 | 6029.77 | 6032.16 events/s | 0.0 % | 46 / 94 °C |
| sysbench cpu MT | 16 | 49667.20 | 49611.22 events/s | 0.1 % | 70 / 69 °C |
| 7z b ST | 1 | 7304 | 7152 MIPS | 2.1 % | 54 / 56 °C |
| 7z b MT | 16 | 81743 | 80633 MIPS | 1.4 % | 81 / 79 °C |
| zstd -b19 ST | 1 | 4.09 | 4.07 MB/s | 0.5 % | 58 / 57 °C |
| openssl sha256 ST | 1 | 2 535 889 | 2 534 379 kB/s | 0.1 % | 58 / 56 °C |
| openssl sha256 MT | 16 | 30 162 000 | 30 318 723 kB/s | 0.5 % | 93 / 92 °C |
| openssl aes-256-gcm ST | 1 | 23 962 567 | 24 301 892 kB/s | 1.4 % | 70 / 70 °C |
| openssl aes-256-gcm MT | 16 | 198 499 094 | 199 394 692 kB/s | 0.5 % | **95.2 / 95.1 °C** |

Findings:

- **AES-NI MT is thermally capped**: 95.1–95.2 °C = Tjmax in every rep of
  every run — the hottest test in the suite, hotter than the all-core stress
  soak (85–89 °C). This is where a negative CO offset should pay off most:
  less voltage → less throttling at Tjmax → potentially a *higher* sustained
  MT score, not just a lower temperature.
- **ST scores are temperature-insensitive**: sysbench ST scored 6029.77 cold
  (46 °C) and 6032.16 on a ~94 °C hot package — 0.0 % apart. Package heat
  does not dent single-core throughput here; only the maxT column is
  context-dependent (an ST test following an MT block starts hot).
- **Scaling**: sysbench MT ≈ 8.2× ST (near-linear on 8 cores); 7z MT ≈ 11×.
- **Noise floor**: ≤0.5 % for sysbench/zstd/openssl, ~1.4–2.1 % for 7z b.
- zstd runs ST-only: `zstd -b` ignores `-T` (single-threaded benchmark
  corpus); 7z b covers MT compression.

## CO −20 result (2026-12-25): keep it

Same suite (`min` + 30 min `soak` + `perf`), same day, label `co20`, after a
reboot with BIOS Curve Optimizer −20 (all-core). Stock medians of 2 reps vs
cO −20 medians:

| test | stock | co20 | Δ score | max Tctl stock → co20 |
| --- | --- | --- | --- | --- |
| stress-ng all-core 60 s (`min`) | — | — | — | **89.2 → 70.4 °C (−18.8)** |
| stress-ng `--cpu 16 --verify` 30 min | — | — | — | **85.1 → 72.0 °C (−13.1)**; Tccd1 87.6 → 73.9 |
| sysbench cpu ST | 6030.97 | 6037.78 events/s | +0.1 % | 46–94 → 50–93 °C |
| sysbench cpu MT | 49639.21 | 49660.77 events/s | +0.0 % | 70/69 → 60/59 °C |
| 7z b ST | 7228 | 7418 MIPS | +2.6 % | 54–56 → 51–54 °C |
| 7z b MT | 81188 | 81208 MIPS | +0.0 % | 81/79 → 66/66 °C |
| zstd -b19 ST | 4.08 | 4.13 MB/s | +1.2 % | 57–58 → 51 °C |
| openssl sha256 ST | 2 535 134 | 2 533 194 kB/s | −0.1 % | 56–58 → 50–51 °C |
| openssl sha256 MT | 30 240 362 | 30 344 271 kB/s | +0.3 % | **93/92 → 80 °C (−13)** |
| openssl aes-256-gcm ST | 24 132 229 | 24 016 314 kB/s | −0.5 % | 70 → 60 °C |
| openssl aes-256-gcm MT | 198 946 894 | **208 475 238 kB/s** | **+4.8 %** | 95.2/95.1 → 95.2/95.2 °C (both Tjmax) |

Stability: 0 stress-ng verify failures (60 s + 1800 s), 0 MCE/EDAC lines in
any of the three runs.

Mechanism check from the samplers: during the 30 min soak the average
`/proc/cpuinfo` clock is identical stock vs co20 (5200 vs 5202 MHz — the
all-core boost ceiling is reached either way), so −20 buys **pure thermal
headroom** under sustained all-core load: 13.1 °C cooler at the same clocks.
Under the thermally capped tests the freed headroom converts to throughput:
AES-NI MT — pinned at Tjmax 95.2 °C in every rep of every run — scores
**+4.8 %** (well above the ≤0.5 % openssl noise floor), and sha256 MT drops
13 °C (93 → 80 °C) at equal score. 7z MT also runs 15 °C cooler (81 → 66 °C).

Verdict against the keep-thresholds: max Tctl down ≥5 °C — yes (−13 to −19 °C,
3–5× the ~4 °C run-to-run noise floor); sustained MT scores not lower — yes
(all within noise except AES MT +4.8 %); stability clean — yes. **Keep CO −20.**

Caveats: one run per mode for `co20` (stock had 2 for `perf`); the deltas that
matter (temperatures, AES MT) are far outside noise, so a single run settles
the verdict — but re-run `soak` after any future BIOS change before trusting a
smaller delta. The `co20` perf run started with a stale 1-min-load warning
decaying from the soak that immediately preceded it; its rep spreads (<1 %)
show the tests themselves ran clean. Ambient conditions: same day, hours
apart, one reboot between — the same caveats as the baseline comparison.

## Caveats

- **Power needs root.** powercap `energy_uj` is 0400 root, so unprivileged
  runs leave `joules`/`score_per_W`/watt columns empty; temps, clocks and
  scores work fine. The harness picks the counter up automatically once it
  is readable (e.g. a udev rule or a root run) — if you want watts, add one.
- `stress-ng --verify` is a *flag* (result verification), not a worker-count
  stressor; the all-core load is `--cpu N --verify`.
- Tctl ≥ Tccd1 normally; a brief inversion at load onset is sensor lag during
  the steepest part of the ramp, not a bug.
- In the box, `journalctl -k` has no journal and `dmesg` is restricted — the
  MCE check degrades to "unavailable". Run on the host for the real check.
- `mprime` is unfree and **not** a declared dependency: soak/full use it only
  if already on PATH (`--engine auto`), else stress-ng. Its output lands in
  the raw dir; check `prime95.txt` for completed rounds.
- No fan control (the `asus` hwmon exposes none), no EPP/frequency writes, no
  services or daemons — the harness touches nothing but its own result files.