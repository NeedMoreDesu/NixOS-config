#!/usr/bin/env bash
#
# cpu-bench — repeatable CPU / thermal / efficiency bench harness.
#
# Purpose: A/B comparison of BIOS Curve Optimizer settings (or anything else
# affecting sustained all-core behavior) on this machine — not a benchmark
# for publishing scores. Every test runs under load while a background
# sampler records Tctl/Tccd1 (k10temp, found by name), package energy
# (powercap, only if readable by the current user) and effective clock
# (/proc/cpuinfo), so each run yields score, wall time, joules, score/W,
# max/avg temperature and avg/max watts.
#
# Tool paths are injected at build time by modules/packages.nix via
# replaceVars (at-sign placeholders below). Run straight from the repo and
# the placeholders stay unresolved; the script then falls back to $PATH, so
# this also works:
#   nix shell nixpkgs#stress-ng nixpkgs#sysbench nixpkgs#p7zip \
#       nixpkgs#openssl nixpkgs#zstd -c cpu-bench min
#
# Design: plans/cpu-bench.md (durable docs: docs/cpu.md).
#
set -euo pipefail

PROG=${PROG:-cpu-bench}

# ---- tool placeholders (replaceVars keys); fallback = bare name on PATH ----
BIN_STRESSNG=@stress_ng@
BIN_SYSBENCH=@sysbench@
BIN_7Z=@7z@
BIN_ZSTD=@zstd@
BIN_OPENSSL=@openssl@
BIN_TASKSET=@taskset@
BIN_FLOCK=@flock@
BIN_TURBOSTAT=@turbostat@
BIN_CPUPOWER=@cpupower@
BIN_RASMCCTL=@ras_mc_ctl@
BIN_SENSORS=@sensors@

resolve_bin() { # $1 = placeholder value, $2 = fallback name on PATH
  local v=$1 name=$2
  case $v in
    @*) command -v "$name" 2>/dev/null || true ;;
    *)
      if command -v "$v" >/dev/null 2>&1; then printf '%s\n' "$v"
      else command -v "$name" 2>/dev/null || true
      fi
      ;;
  esac
}

STRESSNG=$(resolve_bin "$BIN_STRESSNG" stress-ng)
SYSBENCH=$(resolve_bin "$BIN_SYSBENCH" sysbench)
SEVENZ=$(resolve_bin "$BIN_7Z" 7z)
ZSTD=$(resolve_bin "$BIN_ZSTD" zstd)
OPENSSL=$(resolve_bin "$BIN_OPENSSL" openssl)
TASKSET=$(resolve_bin "$BIN_TASKSET" taskset)
FLOCK=$(resolve_bin "$BIN_FLOCK" flock)
TURBOSTAT=$(resolve_bin "$BIN_TURBOSTAT" turbostat)
CPUPOWER=$(resolve_bin "$BIN_CPUPOWER" cpupower)
RASMCCTL=$(resolve_bin "$BIN_RASMCCTL" ras-mc-ctl)
SENSORS=$(resolve_bin "$BIN_SENSORS" sensors)

# ------------------------------- defaults -----------------------------------
MODE=""
LABEL=""
THREADS=$(nproc)
ST_CPU=""
SOAK_TIME="30m"
ENGINE=auto
REAL_CMD=""
ASSUME_YES=0
DO_LIST=0

DATA_DIR=${XDG_DATA_HOME:-$HOME/.local/share}/cpu-bench
CACHE_DIR=${XDG_CACHE_HOME:-$HOME/.cache}/cpu-bench

usage() {
  cat <<EOF
$PROG — repeatable CPU/thermal bench (A/B for BIOS Curve Optimizer etc.)

Usage: $PROG [min|perf|soak|full] [options]

Modes (no mode = min):
  min    ~2-3 min  60 s all-core stress-ng (--cpu N --verify) + 2x (sysbench ST, MT)
  perf   ~5-8 min  all perf tests, 2 reps each, sampler; no soak
  soak   -t DUR    stability soak only (default 30m), MCE check
  full   ~1-2 h    soak + all perf x2 + per-core light load (2 min/core)

Options:
  -t, --time DUR     soak duration (Ns/Nm/Nh; default 30m)
  -l, --label NAME   result label, e.g. stock, co20 (default: unlabeled)
  -c, --cores N      MT threads (default: nproc = $THREADS)
  -p, --cpu N        ST pin CPU (default: first online)
      --engine E     auto|stressng|mprime (soak/full; default auto)
      --real-cmd CMD time an arbitrary command as one extra test
      --no-confirm   skip the confirmation prompt for long modes
      --list         print modes/tests and exit
  -h, --help         this help

Results: $DATA_DIR/results.tsv (+ one log per run).
EOF
}

# --------------------------------- parsing ----------------------------------
while [ $# -gt 0 ]; do
  case $1 in
    min|perf|soak|full) MODE=$1; shift ;;
    -t|--time) SOAK_TIME=${2:?-t needs a duration}; shift 2 ;;
    -l|--label) LABEL=${2:?-l needs a name}; shift 2 ;;
    -c|--cores) THREADS=${2:?-c needs a number}; shift 2 ;;
    -p|--cpu) ST_CPU=${2:?-p needs a cpu number}; shift 2 ;;
    --engine) ENGINE=${2:?--engine needs auto|stressng|mprime}; shift 2 ;;
    --real-cmd) REAL_CMD=${2:?--real-cmd needs a command}; shift 2 ;;
    --no-confirm|-y|--yes) ASSUME_YES=1; shift ;;
    --list) DO_LIST=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "$PROG: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ "$DO_LIST" = 1 ]; then
  cat <<EOF
Modes:
  min    ~2-3 min  stress-ng --cpu N --verify 60s (all-core); 2x sysbench cpu ST + MT
  perf   ~5-8 min  2 reps each of:
                     sysbench cpu   ST/MT  (events/s)
                     7z b          ST/MT  (MIPS rating)
                     zstd -b19     ST       (compression MB/s, ~10 s window; -b is single-threaded)
                     openssl sha256      ST/MT  (throughput, openssl units)
                     openssl aes-256-gcm ST/MT  (throughput, openssl units)
  soak   -t DUR    stability soak (stress-ng --cpu N --verify, or mprime if present)
  full             soak + perf x2 + per-core sysbench light load (2 min/core)
Tests tagged ST run pinned to one CPU (taskset); MT uses -c threads.
EOF
  exit 0
fi

MODE=${MODE:-min}
case $MODE in min|perf|soak|full) ;; *) echo "$PROG: bad mode: $MODE" >&2; exit 2 ;; esac
case $ENGINE in auto|stressng|mprime) ;; *) echo "$PROG: bad engine: $ENGINE" >&2; exit 2 ;; esac
if ! [[ $THREADS =~ ^[0-9]+$ ]] || [ "$THREADS" -lt 1 ]; then
  echo "$PROG: bad thread count: $THREADS" >&2; exit 2
fi
if ! [[ $SOAK_TIME =~ ^[0-9]+[smh]$ ]]; then
  echo "$PROG: bad duration: $SOAK_TIME (want e.g. 90s, 30m, 2h)" >&2; exit 2
fi
SOAK_UNIT=${SOAK_TIME: -1}
SOAK_SECS=${SOAK_TIME%?}
case $SOAK_UNIT in s) : ;; m) SOAK_SECS=$((SOAK_SECS * 60)) ;; h) SOAK_SECS=$((SOAK_SECS * 3600)) ;; esac

if [ -z "$ST_CPU" ]; then
  first_online=$(awk -F, '{print $1}' /sys/devices/system/cpu/online 2>/dev/null | cut -d- -f1)
  ST_CPU=${first_online:-0}
fi

LABEL_SAFE=$(printf '%s' "${LABEL:-unlabeled}" | tr -c 'A-Za-z0-9._-' '-')
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
RUN_NAME="$STAMP-$LABEL_SAFE-$MODE"
RESULTS_TSV="$DATA_DIR/results.tsv"
RUN_LOG="$DATA_DIR/$RUN_NAME.log"
CSV="$DATA_DIR/$RUN_NAME-sampler.csv"
RAW_OUT_DIR="$DATA_DIR/$RUN_NAME-raw"
WIN_TMP=$(mktemp)

mkdir -p "$DATA_DIR" "$CACHE_DIR" "$RAW_OUT_DIR"

# ------------------------------- concurrency --------------------------------
if [ -n "$FLOCK" ]; then
  exec 9>"$DATA_DIR/.lock"
  if ! "$FLOCK" -n 9; then
    echo "$PROG: another run holds the lock ($DATA_DIR/.lock); refusing" >&2
    exit 1
  fi
fi

# ------------------------------ environment ---------------------------------
CPU_MODEL=$(awk -F': ' '/^model name/ {print $2; exit}' /proc/cpuinfo)
KERNEL=$(uname -r)
HOST=$(hostname 2>/dev/null || echo unknown)

# k10temp by name (never by index); Tctl/Tccd1 located via labels.
HWMON=""
for h in /sys/class/hwmon/hwmon*; do
  [ -r "$h/name" ] || continue
  if [ "$(cat "$h/name" 2>/dev/null)" = "k10temp" ]; then HWMON=$h; break; fi
done
TCTL_FILE=""; TCCD_FILE=""
if [ -n "$HWMON" ]; then
  for f in "$HWMON"/temp*_label; do
    [ -e "$f" ] || continue
    lab=$(cat "$f" 2>/dev/null || true)
    base=${f%_label}
    case $lab in
      Tctl) TCTL_FILE="${base}_input" ;;
      Tccd1) TCCD_FILE="${base}_input" ;;
    esac
  done
  [ -n "$TCTL_FILE" ] || TCTL_FILE="$HWMON/temp1_input"
  [ -n "$TCCD_FILE" ] || TCCD_FILE="$HWMON/temp3_input"
fi

# Package energy from powercap (on AMD the driver is still named intel-rapl).
RAPL_DIR=""
for d in /sys/class/powercap/intel-rapl:*/; do
  d=${d%/}
  [ -e "$d/energy_uj" ] || continue
  if [ "$(cat "$d/name" 2>/dev/null)" = "package-0" ]; then RAPL_DIR=$d; break; fi
done
ENERGY_FILE=""; MAXRANGE=0; ENERGY_OK=0
if [ -n "$RAPL_DIR" ] && [ -r "$RAPL_DIR/energy_uj" ]; then
  ENERGY_FILE="$RAPL_DIR/energy_uj"
  MAXRANGE=$(cat "$RAPL_DIR/max_energy_range_uj" 2>/dev/null || echo 0)
  ENERGY_OK=1
fi

# Kernel-log access for the MCE/EDAC check (best effort; box may hide it).
JOURNAL_OK=0
if command -v journalctl >/dev/null 2>&1 && journalctl -k -n 1 --no-pager >/dev/null 2>&1; then
  JOURNAL_OK=1
fi
JOURNAL_SINCE=$(date -Is)

# ------------------------------- confirmation -------------------------------
est_min() {
  case $MODE in
    min) echo 3 ;;
    perf) echo 7 ;;
    soak) echo $(( (SOAK_SECS + 60) / 60 )) ;;
    full) echo $(( (SOAK_SECS + 60) / 60 + 12 + THREADS )) ;;
  esac
}
if [ "$ASSUME_YES" != 1 ] && [ "$(est_min)" -gt 5 ]; then
  if [ -t 0 ]; then
    printf '%s: mode %s takes ~%s min. Continue? [y/N] ' "$PROG" "$MODE" "$(est_min)"
    read -r ans
    case $ans in y|Y|yes|YES) ;; *) echo aborted; exit 1 ;; esac
  else
    echo "$PROG: note: long mode without --no-confirm; proceeding (non-tty)." >&2
  fi
fi

# load warning (warn, do not block)
load1=$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo 0)
if awk -v l="$load1" -v t="$THREADS" 'BEGIN { exit !(l > t * 0.5) }'; then
  echo "$PROG: warning: 1-min load $load1 is high for $THREADS threads; results may be noisy" >&2
fi

# ------------------------------- sampler ------------------------------------
SAMPLER_PID=""
mhz_avg() {
  awk -F: '/^cpu MHz/ { s += $NF; n++ } END { if (n) printf "%.0f", s / n; else print 0 }' /proc/cpuinfo
}
start_sampler() {
  [ -n "$CSV" ] || return 0
  printf 'ts,mhz_avg,tctl_mC,tccd1_mC,energy_uj\n' >"$CSV"
  (
    while :; do
      ts=$(date +%s.%N)
      mhz=$(mhz_avg)
      tctl=""; tccd=""
      [ -n "$TCTL_FILE" ] && [ -r "$TCTL_FILE" ] && tctl=$(cat "$TCTL_FILE" 2>/dev/null)
      [ -n "$TCCD_FILE" ] && [ -r "$TCCD_FILE" ] && tccd=$(cat "$TCCD_FILE" 2>/dev/null)
      energy=""
      [ "$ENERGY_OK" = 1 ] && energy=$(cat "$ENERGY_FILE" 2>/dev/null)
      printf '%s,%s,%s,%s,%s\n' "$ts" "$mhz" "$tctl" "$tccd" "$energy" >>"$CSV"
      sleep 0.5
    done
  ) 9>&- &   # don't leak the lock fd (9) into the sampler or its children:
             # a lingering grandchild would keep the flock's open file
             # description alive after the main script exits, making the
             # next run's `flock -n` fail (seen 2026-12-25: soak refused
             # right after a min run).
  SAMPLER_PID=$!
}
stop_sampler() {
  if [ -n "$SAMPLER_PID" ]; then
    kill "$SAMPLER_PID" 2>/dev/null || true
    wait "$SAMPLER_PID" 2>/dev/null || true
    SAMPLER_PID=""
  fi
}
cleanup() { stop_sampler; rm -f "$WIN_TMP"; }
trap cleanup EXIT

# ------------------------------ measurement ---------------------------------
now() { date +%s.%N; }
energy_read() {
  if [ "$ENERGY_OK" = 1 ]; then cat "$ENERGY_FILE" 2>/dev/null || true; fi
}
energy_joules() { # $1=e0 $2=e1 -> joules on stdout (empty if unknown)
  local e0=$1 e1=$2 d
  [ -n "$e0" ] && [ -n "$e1" ] || return 0
  d=$((e1 - e0))
  if [ "$d" -lt 0 ] && [ "$MAXRANGE" -gt 0 ]; then d=$((d + MAXRANGE)); fi
  awk -v d="$d" 'BEGIN { printf "%.1f", d / 1e6 }'
}
# window_stats t0 t1 -> "max_tctl_C avg_mhz avg_W max_W" (fields may be empty)
window_stats() {
  local t0=$1 t1=$2
  awk -F, -v t0="$t0" -v t1="$t1" 'NR > 1 && $1 + 0 >= t0 && $1 + 0 <= t1' "$CSV" >"$WIN_TMP"
  local maxt avgmhz wstats
  maxt=$(awk -F, '$3 != "" { if (!s || $3 + 0 > m) { m = $3 + 0; s = 1 } } END { if (s) printf "%.1f", m / 1000 }' "$WIN_TMP")
  avgmhz=$(awk -F, '$2 != "" && $2 + 0 > 0 { s += $2; n++ } END { if (n) printf "%.0f", s / n }' "$WIN_TMP")
  if [ "$ENERGY_OK" = 1 ] && [ -s "$WIN_TMP" ]; then
    wstats=$(awk -F, -v maxr="$MAXRANGE" '
      $5 != "" {
        if (pe != "") {
          d = $5 - pe; if (d < 0 && maxr > 0) d += maxr
          dt = $1 - pt
          if (dt > 0.05) { w = d / 1e6 / dt; sw += w; nw++; if (nw == 1 || w > mw) mw = w }
        }
        pe = $5; pt = $1
      }
      END { if (nw) printf "%.1f %.1f", sw / nw, mw; else print "" }' "$WIN_TMP")
  else
    wstats=""
  fi
  printf '%s %s %s %s\n' "$maxt" "$avgmhz" "${wstats% *}" "${wstats#* }"
}

# ------------------------------ result rows ---------------------------------
declare -a TSV_ROWS=() TABLE_ROWS=()
N_TESTS=0
N_FAIL=0
TSV_HEADER='utc	label	mode	test	threads	score	unit	wall_s	joules	score_per_W	max_Tctl_C	avg_W	max_W	status'

# end_test <score> <unit> <status> — closes the test opened by begin_test.
T0=""; E0=""
begin_test() {
  T0=$(now)
  E0=$(energy_read)
}
end_test() { # $1=test name $2=threads $3=score $4=unit $5=status
  local name=$1 threads=$2 score=$3 unit=$4 status=$5
  local t1 wall e1 joules maxt avgmhz av gw spw utc
  t1=$(now)
  wall=$(awk -v a="$T0" -v b="$t1" 'BEGIN { printf "%.1f", b - a }')
  e1=$(energy_read)
  joules=$(energy_joules "$E0" "$e1")
  local stats; stats=$(window_stats "$T0" "$t1")
  read -r maxt avgmhz av gw <<<"$stats"
  spw=""
  if [ -n "$score" ] && [ -n "$joules" ]; then
    spw=$(awk -v s="$score" -v j="$joules" 'BEGIN { if (j + 0 > 0) printf "%.1f", s / j }')
  fi
  utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  TSV_ROWS+=("$utc	$LABEL_SAFE	$MODE	$name	$threads	${score:-}	${unit:-}	$wall	${joules:-}	${spw:-}	${maxt:-}	${av:-}	${gw:-}	$status")
  TABLE_ROWS+=("$(printf '%-28s %4s %12s %10s %7s %8s %7s %6s %6s  %s' \
    "$name" "$threads" "${score:-—}" "${unit:-}" "$wall" "${joules:-—}" "${spw:-—}" \
    "${maxt:-—}" "${av:-—}" "$status")")
  N_TESTS=$((N_TESTS + 1))
  case $status in ok) ;; *) N_FAIL=$((N_FAIL + 1)) ;; esac
}

# ------------------------------- test runners --------------------------------
# Each run_* sets SCORE/UNIT/RC and appends raw output to $RAW_OUT_DIR.
SCORE=""; UNIT=""; RC=0; RAW=""

pin_prefix() { # $1 = ST|MT -> sets PIN_CMD (taskset pin for ST)
  declare -g -a PIN_CMD=()
  if [ "$1" = ST ] && [ -n "$TASKSET" ]; then
    PIN_CMD=("$TASKSET" -c "$ST_CPU")
  fi
}

run_sysbench() { # $1 = ST|MT
  local tag=$1 threads out rc=0
  threads=1; [ "$tag" = MT ] && threads=$THREADS
  pin_prefix "$tag"
  out=$("${PIN_CMD[@]}" "$SYSBENCH" cpu --threads="$threads" --time=10 run 2>&1) || rc=$?
  SCORE=$(printf '%s\n' "$out" | awk '/events per second/ { print $NF }')
  UNIT="events/s"
  RC=$rc
  RAW="$out"
}

run_7z() { # $1 = ST|MT
  local tag=$1 threads out rc=0
  threads=1; [ "$tag" = MT ] && threads=$THREADS
  pin_prefix "$tag"
  out=$("${PIN_CMD[@]}" "$SEVENZ" b -mmt="$threads" 2>&1) || rc=$?
  SCORE=$(printf '%s\n' "$out" | awk '/^Tot:/ { print $NF }')
  UNIT="MIPS"
  RC=$rc
  RAW="$out"
}

run_zstd() { # $1 = ST|MT — loop the built-in benchmark for ~10 s
  local tag=$1 threads last r rates=() start rc=0
  threads=1; [ "$tag" = MT ] && threads=$THREADS
  pin_prefix "$tag"
  start=$SECONDS
  while [ $((SECONDS - start)) -lt 10 ]; do
    last=$("${PIN_CMD[@]}" "$ZSTD" -b19 -T"$threads" 2>&1 | tail -1) || true
    r=$(printf '%s\n' "$last" | grep -oE '[0-9]+(\.[0-9]+)? MB/s' | head -1 | grep -oE '^[0-9.]+') || true
    [ -n "$r" ] && rates+=("$r")
  done
  if [ ${#rates[@]} -gt 0 ]; then
    SCORE=$(printf '%s\n' "${rates[@]}" | awk '{ s += $1; n++ } END { printf "%.2f", s / n }')
    RC=0
  else
    SCORE=""; RC=1
  fi
  UNIT="MB/s"
  RAW=$(printf '%s\n' "${rates[@]}")
}

run_openssl() { # $1 = algo name, $2 = ST|MT
  local algo=$1 tag=$2 threads out rc=0 al
  local -a EVP=()
  threads=1; [ "$tag" = MT ] && threads=$THREADS
  case $algo in *-gcm) EVP=("-evp") ;; esac
  pin_prefix "$tag"
  out=$("${PIN_CMD[@]}" "$OPENSSL" speed -seconds 5 -multi "$threads" "${EVP[@]}" "$algo" 2>&1) || rc=$?
  # shellcheck disable=SC2018,SC2019
  al=$(printf '%s' "$algo" | tr 'a-z' 'A-Z')
  SCORE=$(printf '%s\n' "$out" | awk -v a="$al" '
    tolower($0) ~ "^" tolower(a) { last = $NF }
    END { gsub(/k$/, "", last); print last }')
  UNIT="kB/s"
  RC=$rc
  RAW="$out"
}

run_stress() { # $1 = duration, $2 = test name (for RAW file)
  local dur=$1 name=$2 out rc=0
  out=$("$STRESSNG" --cpu "$THREADS" --verify --metrics-brief --timeout "$dur" 2>&1) || rc=$?
  if [ $rc -ne 0 ]; then
    if printf '%s\n' "$out" | grep -qiE 'verify.*fail|failed'; then
      RC=2 # correctness failure: the interesting kind
    else
      RC=$rc
    fi
  else
    RC=0
  fi
  SCORE=""; UNIT=""
  RAW="$out"
}

run_mprime() { # best effort; mprime is unfree and not a declared dep
  local rc=0
  if command -v timeout >/dev/null 2>&1; then
    timeout "$SOAK_SECS"s mprime -t >"$RAW_OUT_DIR/mprime.log" 2>&1
    rc=$?
    [ $rc -eq 124 ] && rc=0 # timeout-ended is the expected exit
  else
    mprime -t >"$RAW_OUT_DIR/mprime.log" 2>&1 || rc=$?
  fi
  RC=$rc
  SCORE=""; UNIT=""
  RAW="see $RAW_OUT_DIR/mprime.log"
}

run_real_cmd() {
  local out rc=0
  out=$(eval "$REAL_CMD" 2>&1) || rc=$?
  RC=$rc
  SCORE=""; UNIT=""
  RAW="$out"
}

status_of() { # maps RC to the status column
  case $1 in
    0) echo ok ;;
    2) echo VERIFY-FAIL ;;
    *) echo "FAIL(rc=$1)" ;;
  esac
}

# ------------------------------ mode runners --------------------------------
do_sysbench_pair() { # one rep
  local tag
  for tag in ST MT; do
    local name="sysbench-cpu-$tag"
    begin_test
    run_sysbench "$tag"
    printf '%s\n' "$RAW" >"$RAW_OUT_DIR/$name.txt"
    end_test "$name" "$([ "$tag" = MT ] && echo "$THREADS" || echo 1)" "$SCORE" "$UNIT" "$(status_of "$RC")"
  done
}

do_perf_tests() { # one rep of every perf test
  local tag name
  for tag in ST MT; do
    name="sysbench-cpu-$tag";  begin_test; run_sysbench "$tag"; printf '%s\n' "$RAW" >"$RAW_OUT_DIR/$name.txt"; end_test "$name" "$([ "$tag" = MT ] && echo "$THREADS" || echo 1)" "$SCORE" "$UNIT" "$(status_of "$RC")"
    name="7z-b-$tag";          begin_test; run_7z "$tag";        printf '%s\n' "$RAW" >"$RAW_OUT_DIR/$name.txt"; end_test "$name" "$([ "$tag" = MT ] && echo "$THREADS" || echo 1)" "$SCORE" "$UNIT" "$(status_of "$RC")"
    # zstd -b ignores -T (single-threaded benchmark corpus), so an "MT" run
    # would just duplicate ST — run zstd ST-only.
    if [ "$tag" = ST ]; then
      name="zstd-b19-$tag";      begin_test; run_zstd "$tag";      printf '%s\n' "$RAW" >"$RAW_OUT_DIR/$name.txt"; end_test "$name" 1 "$SCORE" "$UNIT" "$(status_of "$RC")"
    fi
    name="openssl-sha256-$tag";  begin_test; run_openssl sha256 "$tag";      printf '%s\n' "$RAW" >"$RAW_OUT_DIR/$name.txt"; end_test "$name" "$([ "$tag" = MT ] && echo "$THREADS" || echo 1)" "$SCORE" "$UNIT" "$(status_of "$RC")"
    name="openssl-aes256gcm-$tag"; begin_test; run_openssl aes-256-gcm "$tag"; printf '%s\n' "$RAW" >"$RAW_OUT_DIR/$name.txt"; end_test "$name" "$([ "$tag" = MT ] && echo "$THREADS" || echo 1)" "$SCORE" "$UNIT" "$(status_of "$RC")"
  done
}

run_soak_body() {
  local engine=$ENGINE name status
  if [ "$ENGINE" = auto ] && command -v mprime >/dev/null 2>&1; then engine=mprime; fi
  if [ "$engine" = mprime ] && ! command -v mprime >/dev/null 2>&1; then
    echo "$PROG: mprime not on PATH; falling back to stress-ng" >&2
    engine=stressng
  fi
  if [ "$engine" = mprime ]; then
    name="soak-mprime"
    begin_test
    run_mprime
    status=$(status_of "$RC")
  else
    name="soak-stress-ng-verify"
    begin_test
    run_stress "${SOAK_SECS}s" "$name"
    status=$(status_of "$RC")
  fi
  printf '%s\n' "$RAW" >"$RAW_OUT_DIR/$name.txt" 2>/dev/null || true
  end_test "$name" "$THREADS" "" "" "$status"
}

# ------------------------------- run header ---------------------------------
{
  echo "cpu-bench run: $RUN_NAME"
  echo "utc:        $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "label:      ${LABEL:-unlabeled}"
  echo "mode:       $MODE"
  echo "host:       $HOST"
  echo "cpu:        $CPU_MODEL"
  echo "threads:    $THREADS (ST pinned to cpu $ST_CPU)"
  echo "kernel:     $KERNEL"
  echo "k10temp:    ${HWMON:-not found} (Tctl: ${TCTL_FILE:-?}, Tccd1: ${TCCD_FILE:-?})"
  if [ "$ENERGY_OK" = 1 ]; then
    echo "rapl:       $RAPL_DIR (readable)"
  else
    echo "rapl:       ${RAPL_DIR:-not found} — energy not readable by uid $(id -u); power columns will be empty"
  fi
  echo "journal:    $([ "$JOURNAL_OK" = 1 ] && echo available || echo unavailable)"
  echo "turbostat:  ${TURBOSTAT:-not on PATH}"
  echo "sensors:    ${SENSORS:-not on PATH}"
  echo "tools:      stress-ng=${STRESSNG:-missing} sysbench=${SYSBENCH:-missing} 7z=${SEVENZ:-missing} zstd=${ZSTD:-missing} openssl=${OPENSSL:-missing}"
  if [ -n "$CPUPOWER" ]; then
    "$CPUPOWER" frequency-info 2>/dev/null | sed -n '1,6p' >>"$RUN_LOG" || true
  fi
} >"$RUN_LOG"

require_tool() { # $1 = resolved path, $2 = what it is
  if [ -z "$1" ]; then
    echo "$PROG: $MODE mode needs $2 — not found on PATH." >&2
    echo "$PROG: e.g. nix shell nixpkgs#<pkg> -c $PROG ... or install it in the system." >&2
    exit 1
  fi
}

case $MODE in
  min)
    require_tool "$STRESSNG" "stress-ng (nixpkgs#stress-ng)"
    require_tool "$SYSBENCH" "sysbench (nixpkgs#sysbench)"
    ;;
  perf)
    require_tool "$SYSBENCH" "sysbench (nixpkgs#sysbench)"
    require_tool "$SEVENZ" "7z (nixpkgs#p7zip)"
    require_tool "$ZSTD" "zstd (nixpkgs#zstd)"
    require_tool "$OPENSSL" "openssl (nixpkgs#openssl)"
    ;;
  soak)
    if [ "$ENGINE" != mprime ]; then require_tool "$STRESSNG" "stress-ng (nixpkgs#stress-ng)"; fi
    ;;
  full)
    require_tool "$SYSBENCH" "sysbench (nixpkgs#sysbench)"
    require_tool "$SEVENZ" "7z (nixpkgs#p7zip)"
    require_tool "$ZSTD" "zstd (nixpkgs#zstd)"
    require_tool "$OPENSSL" "openssl (nixpkgs#openssl)"
    if [ "$ENGINE" != mprime ]; then require_tool "$STRESSNG" "stress-ng (nixpkgs#stress-ng)"; fi
    ;;
esac

start_sampler

# optional one-shot clock/power summary (needs root for MSR/RAPL access)
if [ -n "$TURBOSTAT" ]; then
  if "$TURBOSTAT" --Summary --quiet --show Bzy_MHz,PkgWatt,Busy% >>"$RUN_LOG" 2>&1; then
    :
  else
    echo "turbostat: unavailable (often needs root); continuing" >>"$RUN_LOG"
  fi
fi

# --------------------------------- the run ----------------------------------
case $MODE in
  min)
    name="stress-ng-verify-60s"
    begin_test
    run_stress 60s "$name"
    printf '%s\n' "$RAW" >"$RAW_OUT_DIR/$name.txt"
    end_test "$name" "$THREADS" "" "" "$(status_of "$RC")"
    do_sysbench_pair   # rep 1
    do_sysbench_pair   # rep 2
    ;;
  perf)
    do_perf_tests      # rep 1
    do_perf_tests      # rep 2
    ;;
  soak)
    run_soak_body
    ;;
  full)
    run_soak_body
    do_perf_tests
    do_perf_tests
    # per-core light load: one physical core at a time, 2 min each
    # one leader per physical core: first sibling id of each unique sibling list
    leaders=$(cat /sys/devices/system/cpu/cpu*/topology/thread_siblings_list 2>/dev/null \
      | sort -u | cut -d, -f1 | cut -d- -f1 | sort -n | tr '\n' ' ' || true)
    [ -n "${leaders// /}" ] || leaders=$(seq 0 $((THREADS - 1)))
    for c in $leaders; do
      name="per-core-c$c"
      begin_test
      PIN_CMD=()
      if [ -n "$TASKSET" ]; then PIN_CMD=("$TASKSET" -c "$c"); fi
      out=$("${PIN_CMD[@]}" "$SYSBENCH" cpu --threads=1 --time=120 run 2>&1) || RC=$?
      RC=${RC:-0}
      SCORE=$(printf '%s\n' "$out" | awk '/events per second/ { print $NF }')
      UNIT="events/s"
      RAW="$out"
      printf '%s\n' "$RAW" >"$RAW_OUT_DIR/$name.txt"
      end_test "$name" 1 "$SCORE" "$UNIT" "$(status_of "$RC")"
      RC=0
    done
    ;;
esac

if [ -n "$REAL_CMD" ]; then
  name="real-cmd"
  begin_test
  run_real_cmd
  printf '%s\n' "$RAW" >"$RAW_OUT_DIR/$name.txt"
  end_test "$name" 1 "$SCORE" "$UNIT" "$(status_of "$RC")"
fi

stop_sampler

# ------------------------------ error check ---------------------------------
ERR_NOTE=""
if [ "$JOURNAL_OK" = 1 ]; then
  mce_lines=$(journalctl -k --since "$JOURNAL_SINCE" --no-pager 2>/dev/null \
    | grep -icE 'machine check|mce:|hardware error|edac ' || true)
  ERR_NOTE="journal: ${mce_lines:-0} MCE/EDAC lines since run start"
  if [ "${mce_lines:-0}" -gt 0 ]; then
    journalctl -k --since "$JOURNAL_SINCE" --no-pager 2>/dev/null \
      | grep -iE 'machine check|mce:|hardware error|edac ' | head -20 >>"$RUN_LOG"
  fi
else
  ERR_NOTE="journal: unavailable in this environment"
fi
if [ -n "$RASMCCTL" ]; then
  ras_out=$("$RASMCCTL" --errors 2>&1 | head -20) || true
  ERR_NOTE="$ERR_NOTE; ras-mc-ctl: $(printf '%s' "$ras_out" | head -1)"
  printf '%s\n' "$ras_out" >>"$RUN_LOG"
fi

# --------------------------------- output -----------------------------------
{
  echo ""
  echo "== results ($MODE, label: ${LABEL:-unlabeled}) =="
  printf '%-28s %4s %12s %10s %7s %8s %7s %6s %6s  %s\n' \
    test threads score unit wall_s joules score/W maxT avgW status
  for row in "${TABLE_ROWS[@]}"; do echo "$row"; done
  echo ""
  echo "errors: $ERR_NOTE"
  if [ "$ENERGY_OK" != 1 ]; then
    echo "note: powercap energy not readable (uid $(id -u)); joules/W columns empty."
    echo "      Run with sudo (or a udev rule for powercap) to include power."
  fi
  echo "run log:  $RUN_LOG"
  echo "raw out:  $RAW_OUT_DIR"
  echo "sampler:  $CSV"
} | tee -a "$RUN_LOG"

# append TSV under the lock
new_file=0
[ -s "$RESULTS_TSV" ] || new_file=1
{
  [ "$new_file" = 1 ] && printf '%s\n' "$TSV_HEADER"
  for row in "${TSV_ROWS[@]}"; do printf '%s\n' "$row"; done
} >>"$RESULTS_TSV"

if [ "$N_FAIL" -gt 0 ]; then
  echo "$PROG: $N_FAIL of $N_TESTS test(s) did not pass cleanly — see run log" >&2
  exit 1
fi