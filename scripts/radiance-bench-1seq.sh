#!/usr/bin/env bash
set -euo pipefail

# radiance-bench-1seq -- single-stream A/B of the deployed Qwen4-35B-A3B shape
# against the same config with one sequence slot. The batched driver
# (radiance-bench.sh) answers "eight jobs, how much batching pays"; this one
# answers "one agent thread at a time, does the spare slot cost throughput".
#
#   c = deployed:  max-num-seqs 2, max-model-len 131072, gpu-memory-mib 13312
#   a = one slot:  max-num-seqs 1, max-model-len 131072, gpu-memory-mib 13312
#
# Every other YAML key is the deployed service's (see home/radiance.nix),
# including the sampled Qwen4 card sampler; the arms are checked to differ in
# `max-num-seqs` only. Per request thinking is off and the answer is streamed,
# so TTFT and decode are client-clock measurements of one stream.
#
# usage: radiance-bench-1seq <command> [args]
#
#   corpus             fetch Gutenberg #730 and write ch01..ch08 (once)
#   configs            write a.yaml and c.yaml, diff them, radiance --check
#   stream a|c         start that arm, measure, stop
#   pair a|c           start that arm, run two concurrent streams at each
#                      context plus one long + one short, stop
#   bench              stream c, then stream a, then report
#   report             the markdown tables from the collected TSVs
#
# Each arm measures, in one warm server: an ~11.6k warmup, the accumulated
# 32k/64k/96k/128k sweep (one prompt growing by whole chapters, so the prefix
# cache serves the start), the 64k point twice, a 592-756-token agent turn at
# ~11.6k, and a cold 128k first token (prefix cache reset) last.
#
# `pair` is the concurrency half: two streams in flight that share no prefix -
# the same chapters in forward order for one and reverse order for the other,
# so the token count matches and neither can hit the other's cache - 512
# tokens each at 32k/64k/96k/128k; then one 128k prompt (512 tokens)
# and one ~11.6k prompt (256 tokens) started 1 s behind it. On the two-slot arm the pair
# really runs together; on the one-slot arm the second request waits
# (`waiting` peak 1), which is the thing `max-num-seqs: 1` costs.
#
# Environment: RADIANCE, RADIANCE_MODEL, RADIANCE_BENCH_DIR, PORT, CONTEXTS,
# SWEEP_TOKENS, SHORT_TOKENS. Run it with the card otherwise idle: the desktop
# holds ~4 GiB and anything else on the NVMe (a build, a rebuild) is part of
# the timing. Results: docs/locallama/radiance_qwen4_bench.md#single-stream.

RADIANCE=${RADIANCE:-radiance}
PORT=${PORT:-8094}
BASE=http://127.0.0.1:$PORT
ROOT=${RADIANCE_BENCH_DIR:-$HOME/.local/share/radiance-bench}
STATE=$ROOT/1seq
CORPUS=$ROOT/corpus
MODEL=${RADIANCE_MODEL:-$HOME/models/qwen4-35b-a3b/qwen4-35b-a3b-iq4r-v4.rad}
MODEL_ID=qwen4-35b-a3b-iq4r
GUTENBERG=https://www.gutenberg.org/cache/epub/730/pg730.txt
INSTRUCTION='Summarise this chapter in 3-6 paragraphs of markdown. No preamble, no title: start with the summary.'
CONTEXTS=${CONTEXTS:-"31777 63554 95331 127108"}
SWEEP_TOKENS=${SWEEP_TOKENS:-512}
SHORT_TOKENS=${SHORT_TOKENS:-756}

srv_pid=
cur_arm=

die() {
  echo "radiance-bench-1seq: $*" >&2
  exit 2
}

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
now_ns() { date +%s%N; }
ms_since() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.0f", (b - a) / 1e6 }'; }

need() {
  local c
  for c in "$@"; do command -v "$c" >/dev/null || die "missing command: $c"; done
}

# ---------------------------------------------------------------- corpus

corpus() {
  need curl awk
  mkdir -p "$CORPUS"
  if [[ -s $CORPUS/ch08.md ]]; then
    echo "corpus ok: $CORPUS"
    return
  fi
  local raw=$ROOT/pg730.txt
  if [[ ! -s $raw ]]; then
    echo "fetching: $GUTENBERG"
    curl -fsSL --retry 5 --retry-delay 2 "$GUTENBERG" -o "$raw.part"
    mv "$raw.part" "$raw"
  fi
  awk -v dir="$CORPUS" '
    { sub(/\r$/, "") }
    /^ CHAPTER [IVX]+\.$/ {
      n++
      if (n > 8) exit
      f = sprintf("%s/ch%02d.md", dir, n)
      printf "# Oliver Twist, Chapter %d\n\n", n > f
      next
    }
    n >= 1 { print >> f }
  ' "$raw"
  echo "corpus: $(ls "$CORPUS"/ch0[1-8].md | wc -l) chapters"
}

# ---------------------------------------------------------------- configs

config_for() {
  local arm=$1 max_seqs
  case $arm in
    c) max_seqs=2 ;;
    a) max_seqs=1 ;;
    *) die "arm must be a (1 seq) or c (2 seq)" ;;
  esac
  mkdir -p "$STATE"
  cat >"$STATE/$arm.yaml" <<EOF
# radiance-bench-1seq arm $arm -- generated, not hand-edited.
# The deployed service's config (home/radiance.nix) except max-num-seqs.
server:
  host: 127.0.0.1
  port: $PORT
  log: info
memory:
  gpu-memory-mib: 13312
models:
  $MODEL_ID:
    model: $MODEL
    tp: 1
    max-num-seqs: $max_seqs
    max-model-len: 131072
    host-pool-mib: 10752
    placement: expert_tiered
    kv-cache-dtype: i4r
    state-cache-dtype: f32
    ngram-placement: disk
    weights-disk-tier: true
    max-num-batched-tokens: 4096
    prefix-cache-mib: 2048
    checkpoint-slots: 24
    checkpoint-interval: 2048
    num-speculative-tokens: 2
    draft-window: adaptive
    vision-tower-placement: ram
    documents: true
    temp: 1.0
    top-p: 0.95
    top-k: 20
    min-p: 0.0
    presence-penalty: 0.0
    repetition-penalty: 1.0
    thinking-token-budget: 8192
EOF
}

configs() {
  need diff
  [[ -s $MODEL ]] || die "model missing: $MODEL (run fetch-qwen4)"
  config_for c
  config_for a
  diff -u <(grep -v '^#' "$STATE/c.yaml") <(grep -v '^#' "$STATE/a.yaml") \
    >"$STATE/config.diff" || true
  local keys
  keys=$(grep -E '^[-+][[:space:]]+[a-z]' "$STATE/config.diff" |
    sed -E 's/^[-+][[:space:]]+([a-z-]+):.*/\1/' | sort -u | tr '\n' ' ')
  echo "yaml keys that differ between arms: ${keys:-<none>}"
  [[ $keys == "max-num-seqs " ]] || die "unintended config difference: $keys"
  local arm
  for arm in a c; do
    "$RADIANCE" --config "$STATE/$arm.yaml" --check >"$STATE/$arm.check" 2>&1 ||
      die "--check failed for arm $arm (see $STATE/$arm.check)"
  done
  echo "--check ok for both arms"
}

# ---------------------------------------------------------------- prompts

tokenize_file() {
  jq -n --rawfile content "$1" '{content: $content}' |
    curl -fsS -H 'Content-Type: application/json' --data-binary @- "$BASE/tokenize" |
    jq -r '.tokens | length'
}

# At most TARGET raw tokens, appended as whole chapters: the text stays valid
# UTF-8 and every larger prompt starts with every smaller one, so the prefix
# cache serves the shared start. Cached in $STATE so both arms send the same
# bytes and the cache ratio is comparable.
build_prompt() {
  local f=$1 target=$2 order=${3:-"01 02 03 04 05 06 07 08"} round i next t
  [[ -s $f ]] && { tokenize_file "$f"; return; }
  : >"$f"
  for round in 1 2 3 4 5 6; do
    for i in $order; do
      next=$STATE/.prompt.next
      cp "$f" "$next"
      cat "$CORPUS/ch$i.md" >>"$next"
      t=$(tokenize_file "$next")
      if ((t > target)); then rm -f "$next"; break 2; fi
      mv "$next" "$f"
    done
  done
  rm -f "$STATE/.prompt.next"
  tokenize_file "$f"
}

# ---------------------------------------------------------------- requests

# Radiance opens a stream with a role-only chunk with empty content; only a
# chunk carrying text is a first token.
is_content() {
  [[ $1 == *'"content":"'* && $1 != *'"content":""'* ]] ||
    [[ $1 == *'"reasoning_content":"'* && $1 != *'"reasoning_content":""'* ]]
}

# One streamed request, one TSV row:
# arm label ttft_ms total_ms prompt_tok cached_tok completion_tok pp_tps tg_tps
run_one() {
  local arm=$1 label=$2 prompt_file=$3 max_tokens=$4
  local out=${5:-$STATE/stream-$arm.tsv}
  local body bodyfile fifo t0 line data first="" last="" usage=""
  body=$(jq -n --rawfile text "$prompt_file" --arg model "$MODEL_ID" \
    --arg instr "$INSTRUCTION" --argjson mt "$max_tokens" '{
      model: $model,
      messages: [{role: "user", content: ($text + "\n\n" + $instr)}],
      max_tokens: $mt,
      chat_template_kwargs: {enable_thinking: false},
      stream: true,
      stream_options: {include_usage: true},
      timings_per_token: true
    }')
  bodyfile=$(mktemp "$STATE/.body.XXXXXX")
  printf '%s' "$body" >"$bodyfile"
  fifo=$(mktemp -u "$STATE/.stream.XXXXXX")
  mkfifo "$fifo"

  t0=$(now_ns)
  curl -sS -N --max-time 3600 -H 'Content-Type: application/json' \
    --data-binary "@$bodyfile" "$BASE/v1/chat/completions" >"$fifo" 2>"$STATE/.curl.err" &
  local curlpid=$!
  while IFS= read -r line; do
    [[ $line == data:* ]] || continue
    data=${line#data: }
    [[ $data == "[DONE]" ]] && continue
    [[ -n $first ]] || is_content "$data" || continue
    [[ -n $first ]] || first=$(now_ns)
    last=$(now_ns)
    if [[ $data == *'"usage"'* ]]; then usage=$data; fi
  done <"$fifo"
  wait "$curlpid" || { cat "$STATE/.curl.err" >&2; die "request failed: $arm/$label"; }
  rm -f "$fifo" "$bodyfile"
  [[ -n $usage ]] || die "no usage chunk: $arm/$label"
  [[ -n $first ]] || die "no streamed content: $arm/$label"

  local pt ct cached ttft total
  pt=$(jq -r '.usage.prompt_tokens' <<<"$usage")
  ct=$(jq -r '.usage.completion_tokens' <<<"$usage")
  cached=$(jq -r '.usage.prompt_tokens_details.cached_tokens // 0' <<<"$usage")
  ttft=$(ms_since "$t0" "$first")
  total=$(ms_since "$t0" "$last")
  # pp is the uncached tail over its share of TTFT; tg is decode from the first
  # token to the last. Cached tokens are reported so a prefix-cache difference
  # between arms cannot be read as a prefill difference.
  awk -v arm="$arm" -v l="$label" -v t="$ttft" -v tot="$total" -v pt="$pt" \
    -v ca="$cached" -v ct="$ct" 'BEGIN {
      dec = tot - t; if (dec <= 0) dec = 1
      printf "%s\t%s\t%d\t%d\t%d\t%d\t%d\t%.1f\t%.1f\n", arm, l, t, tot, pt, ca, ct,
             (pt - ca) * 1000.0 / (t > 0 ? t : 1), ct * 1000.0 / dec
    }' | tee -a "$out"
}

# ---------------------------------------------------------------- server

wait_health() {
  local i
  for i in $(seq 1 900); do
    curl -fsS "$BASE/health" >/dev/null 2>&1 && return 0
    if [[ -n $srv_pid ]] && ! kill -0 "$srv_pid" 2>/dev/null; then
      tail -40 "$STATE/$cur_arm.log" >&2
      die "server exited while loading"
    fi
    sleep 1
  done
  die "no /health within 900 s"
}

start() {
  local arm=$1 t0
  cur_arm=$arm
  rm -f "$STATE/$arm.log"
  t0=$(now_ns)
  setsid "$RADIANCE" --config "$STATE/$arm.yaml" >"$STATE/$arm.log" 2>&1 &
  srv_pid=$!
  wait_health
  log "arm $arm up: $(( ($(now_ns) - t0) / 1000000000 )) s to /health (pid $srv_pid)"
  curl -fsS "$BASE/stats" >"$STATE/$arm.stats-start.json" 2>/dev/null || true
  # The startup ledger is the explanation for every ratio below.
  grep -Ei 'already held|claimable|elastic|arena:|slab slots|carve|weights by tier|device allocations|pinned by this process' \
    "$STATE/$arm.log" >"$STATE/$arm.ledger.txt" || true
}

stop() {
  [[ -n $srv_pid ]] || return 0
  kill -TERM "$srv_pid" 2>/dev/null || true
  local i
  for i in $(seq 1 90); do kill -0 "$srv_pid" 2>/dev/null || break; sleep 1; done
  kill -KILL "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  srv_pid=
  log "server stopped"
}

cleanup() { stop; }
trap cleanup EXIT

# ---------------------------------------------------------------- measurement

stream() {
  local arm=$1 ctx f
  need jq curl awk
  mkdir -p "$STATE"
  [[ -f $STATE/$arm.yaml ]] || die "missing $STATE/$arm.yaml (run configs)"
  corpus >/dev/null
  : >"$STATE/stream-$arm.tsv"
  start "$arm"
  build_prompt "$STATE/prompt-11611.txt" 11611 >/dev/null # 3 chapters, ~11.6k

  log "arm $arm: warmup (11.6k prompt, 16 tok)"
  run_one "$arm" warmup "$STATE/prompt-11611.txt" 16

  for ctx in $CONTEXTS; do
    f=$STATE/prompt-$ctx.txt
    build_prompt "$f" "$ctx" >/dev/null
    log "arm $arm: sweep $(tokenize_file "$f") tok prompt, $SWEEP_TOKENS tok out"
    run_one "$arm" "sweep-$ctx" "$f" "$SWEEP_TOKENS"
    curl -fsS "$BASE/stats" >"$STATE/$arm.stats-$ctx.json"
  done

  # Second sample of one point: the run-to-run spread of the warm-cache rows.
  log "arm $arm: repeat 64k point"
  run_one "$arm" sweep-63554-repeat "$STATE/prompt-63554.txt" "$SWEEP_TOKENS"

  log "arm $arm: agent turn (11.6k prompt, $SHORT_TOKENS tok)"
  run_one "$arm" shortturn "$STATE/prompt-11611.txt" "$SHORT_TOKENS"

  # Cold last: one long prompt with the prefix cache reset is a clean prefill
  # measurement (cached 0 is the point), and it must not disturb the sweep.
  log "arm $arm: cold 128k control (prefix cache reset, 8 tok)"
  curl -fsS -X POST "$BASE/reset_prefix_cache" >/dev/null 2>&1 || true
  run_one "$arm" cold-128k "$STATE/prompt-127108.txt" 8

  curl -fsS "$BASE/stats" >"$STATE/$arm.stats-end.json" || true
  stop
}

# --------------------------------------------------------------- concurrency

# /stats samples while a pair runs, for the peak `running`/`waiting` counts:
# the evidence that the two streams overlapped (or that one queued).
sample_stats() {
  local out=$1 stop_at=$2
  : >"$out"
  while (($(now_ns) < stop_at)); do
    curl -fsS "$BASE/stats" 2>/dev/null >>"$out" || true
    sleep 0.5
  done
}

peak_of() { grep -o "\"$1\":[0-9]*" "$2" | cut -d: -f2 | sort -n | tail -1; }

aggregate_row() {
  local arm=$1 label=$2 wall_ms=$3
  local tok
  # rows carry <label>-a/-b (or mixed-long/-short): match the group by prefix
  tok=$(awk -F'\t' -v a="$arm" -v l="$label" \
    '$1 == a && index($2, l) == 1 { s += $7 } END { print s + 0 }' \
    "$STATE/pair-$arm.tsv")
  printf '%s\t%s\t%s\t%s\n' "$arm" "$label" "$wall_ms" "$tok" >>"$STATE/pair-agg-$arm.tsv"
  printf 'pair %s %s: wall %6.2f s, %4d tok, aggregate %6.1f tok/s\n' \
    "$arm" "$label" "$(awk -v w="$wall_ms" 'BEGIN { print w / 1000 }')" "$tok" \
    "$(awk -v w="$wall_ms" -v t="$tok" 'BEGIN { printf "%.1f", t / (w / 1000) }')"
}

pair() {
  local arm=$1 ctx f t0 t1 stop spid p1 p2 pt
  need jq curl awk
  mkdir -p "$STATE"
  [[ -f $STATE/$arm.yaml ]] || die "missing $STATE/$arm.yaml (run configs)"
  corpus >/dev/null
  : >"$STATE/pair-$arm.tsv"
  : >"$STATE/pair-agg-$arm.tsv"

  start "$arm"
  # Both prompt files are already tokenized from `stream`; build if missing.
  build_prompt "$STATE/prompt-11611.txt" 11611 >/dev/null
  for ctx in $CONTEXTS; do build_prompt "$STATE/prompt-$ctx.txt" "$ctx" >/dev/null; done

  for ctx in $CONTEXTS; do
    f=$STATE/prompt-$ctx.txt
    build_prompt "$STATE/prompt-$ctx-rev.txt" "$ctx" "08 07 06 05 04 03 02 01" >/dev/null
    log "arm $arm: pair at $(tokenize_file "$f") / $(tokenize_file "$STATE/prompt-$ctx-rev.txt") tok, $SWEEP_TOKENS tok each"
    stop=$(( $(now_ns) + 1800 * 1000000000 ))
    sample_stats "$STATE/pair-$arm-$ctx.stats" "$stop" &
    spid=$!
    t0=$(now_ns)
    run_one "$arm" "pair-$ctx-a" "$f" "$SWEEP_TOKENS" "$STATE/pair-$arm.tsv" &
    p1=$!
    run_one "$arm" "pair-$ctx-b" "$STATE/prompt-$ctx-rev.txt" "$SWEEP_TOKENS" "$STATE/pair-$arm.tsv" &
    p2=$!
    wait "$p1"
    wait "$p2"
    t1=$(now_ns)
    kill "$spid" 2>/dev/null || true
    wait "$spid" 2>/dev/null || true
    aggregate_row "$arm" "pair-$ctx" "$(ms_since "$t0" "$t1")"
    printf '    running peak %s, waiting peak %s\n' \
      "$(peak_of running "$STATE/pair-$arm-$ctx.stats")" \
      "$(peak_of waiting "$STATE/pair-$arm-$ctx.stats")"
    curl -fsS "$BASE/stats" >"$STATE/pair-$arm-$ctx.stats-after.json" || true
  done

  # A long turn already decoding when a short one arrives: the deployed mix.
  log "arm $arm: long 128k (512 tok) + short 11.6k (256 tok), short sent 1 s later"
  stop=$(( $(now_ns) + 1800 * 1000000000 ))
  sample_stats "$STATE/pair-$arm-mixed.stats" "$stop" &
  spid=$!
  t0=$(now_ns)
  run_one "$arm" mixed-long "$STATE/prompt-127108.txt" 512 "$STATE/pair-$arm.tsv" &
  p1=$!
  sleep 1
  run_one "$arm" mixed-short "$STATE/prompt-11611.txt" 256 "$STATE/pair-$arm.tsv" &
  p2=$!
  wait "$p1"
  wait "$p2"
  t1=$(now_ns)
  kill "$spid" 2>/dev/null || true
  wait "$spid" 2>/dev/null || true
  aggregate_row "$arm" mixed "$(ms_since "$t0" "$t1")"
  printf '    running peak %s, waiting peak %s\n' \
    "$(peak_of running "$STATE/pair-$arm-mixed.stats")" \
    "$(peak_of waiting "$STATE/pair-$arm-mixed.stats")"

  curl -fsS "$BASE/stats" >"$STATE/$arm.stats-pair-end.json" || true
  stop
}

report() {
  local sum=$STATE/summary.md arm
  {
    echo "# Qwen4 single stream: 2 slots (c) vs 1 slot (a), 13 GiB"
    echo
    echo "Generated $(date -Iseconds); arms differ in max-num-seqs only."
    echo
    echo '| arm | label | prompt tok | cached | out tok | TTFT | tg tok/s | uncached pp tok/s |'
    echo '| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |'
    for arm in c a; do
      [[ -s $STATE/stream-$arm.tsv ]] || continue
      awk -F'\t' -v a="$arm" '{
        printf "| %s | %s | %d | %d | %d | %.2f s | %.1f | %.0f |\n",
               a, $2, $5, $6, $7, $3/1000, $9, $8 }' "$STATE/stream-$arm.tsv"
    done
    for arm in c a; do
      [[ -s $STATE/pair-$arm.tsv ]] || continue
      echo
      echo "## concurrency, arm $arm"
      echo
      echo '| label | prompt tok | cached | out tok | TTFT | tg tok/s |'
      echo '| --- | ---: | ---: | ---: | ---: | ---: |'
      awk -F'\t' '{
        printf "| %s | %d | %d | %d | %.2f s | %.1f |\n", $2, $5, $6, $7, $3/1000, $9
      }' "$STATE/pair-$arm.tsv"
      [[ -s $STATE/pair-agg-$arm.tsv ]] || continue
      echo
      echo '| group | wall | tokens | aggregate tok/s |'
      echo '| --- | ---: | ---: | ---: |'
      awk -F'\t' '{
        printf "| %s | %.2f s | %d | %.1f |\n", $2, $3/1000, $4, $4 / ($3/1000)
      }' "$STATE/pair-agg-$arm.tsv"
    done
  } >"$sum"
  cat "$sum"
}

case "${1:-}" in
  corpus) corpus ;;
  configs) configs ;;
  stream) shift; stream "${1:?arm a|c}" ;;
  pair) shift; pair "${1:?arm a|c}" ;;
  bench)
    configs
    stream c
    sleep 10 # let the driver release the card and the pinned pools
    stream a
    report
    ;;
  report) report ;;
  -h | --help | "") sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) die "unknown command: $1 (see --help)" ;;
esac
