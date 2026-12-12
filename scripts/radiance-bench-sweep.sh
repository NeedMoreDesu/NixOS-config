#!/usr/bin/env bash
set -euo pipefail

# radiance-bench-sweep -- context sweep of the *deployed* Qwen4 service.
#
# radiance-bench.sh and radiance-bench-1seq.sh start their own server on a
# scratch port and A/B two configs. This one attaches to the running
# deployment (`ai on qwen4`, port 8092) and measures it exactly as configured:
# how cold prefill, decode and total time scale with context in 16k steps up to
# the 131072-token cap. It never starts, stops or reconfigures the service,
# which is also why it works from the sandbox (only the forwarded port is
# reachable) and why the numbers describe the config that is deployed, not a
# reconstructed one.
#
# Each context is measured twice, SWEEP_TOKENS out each: a *normal* request
# (no reset, so the prefix cache holds the previous point - the growing session
# a real agent has) and a *cold* one (prefix cache reset first, so `cached` is
# 0 and TTFT is pure prefill). The cold request leaves its prompt in the cache,
# which is what the next point's normal row inherits.
#
# The prompt is Oliver Twist (Gutenberg #730) cut at paragraph granularity and
# cycled to the target length; it is built once per target and reused across
# reps.
#
# Timings come from two clocks: the client (TTFT and wall time, including HTTP
# and the forwarded port) and the engine's `timings` chunk, which splits the
# request into prompt_n/prompt_ms (actual prefill, cache excluded) and
# predicted_per_second (decode), plus the MTP drafter's accept count. The TSV
# keeps both; the report shows the engine split and the client wall.
#
# usage: radiance-bench-sweep <command> [args]
#
#   corpus   fetch Gutenberg #730 and write ch01..ch08 (once)
#   check    confirm the service is up and what model/version it reports
#   prompts  build the prompt for every context in $CONTEXTS
#   sweep    per rep: reset, warm up, then normal+cold rows for every context
#   report   the markdown table from the collected TSV
#   bench    sweep, then report
#
# Environment: PORT (8092), MODEL_ID, CONTEXTS (16k steps to the cap; the last
# point leaves room for SWEEP_TOKENS under max-model-len 131072), SWEEP_TOKENS
# (512), REPS (1), RADIANCE_BENCH_DIR.
#
# Run it with the card otherwise idle: the desktop holds ~4 GiB and anything
# else on the NVMe (a build, a rebuild) is part of the timing.

PORT=${PORT:-8092}
BASE=http://127.0.0.1:$PORT
MODEL_ID=${MODEL_ID:-qwen4-35b-a3b-iq4r}
ROOT=${RADIANCE_BENCH_DIR:-$HOME/.local/share/radiance-bench}
STATE=$ROOT/sweep
CORPUS=$ROOT/corpus
GUTENBERG=https://www.gutenberg.org/cache/epub/730/pg730.txt
INSTRUCTION='Summarise this chapter in 3-6 paragraphs of markdown. No preamble, no title: start with the summary.'
# 16k steps. 130000 text tokens plus the template lands at ~130.05k prompt
# tokens, so 512 out still fits under max-model-len 131072.
CONTEXTS=${CONTEXTS:-"16384 32768 49152 65536 81920 98304 114688 130000"}
SWEEP_TOKENS=${SWEEP_TOKENS:-512}
REPS=${REPS:-1}

TSV=$STATE/sweep.tsv

die() {
  echo "radiance-bench-sweep: $*" >&2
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

# ---------------------------------------------------------------- service

require_server() {
  need curl
  if ! curl -fsS --max-time 5 "$BASE/health" >/dev/null 2>&1; then
    cat >&2 <<EOF
radiance-bench-sweep: no service at $BASE.

Start the deployed service first (it is not autostarted), then rerun:

  ai on qwen4

Nothing else should be using the card while the sweep runs.
EOF
    exit 2
  fi
}

check() {
  require_server
  echo "health: $(curl -fsS "$BASE/health")"
  echo "models:"
  curl -fsS "$BASE/v1/models" | jq -c '.data[]? | {id, owned_by}' 2>/dev/null ||
    curl -fsS "$BASE/v1/models"
  echo "stats (first 600 B):"
  curl -fsS "$BASE/stats" | head -c 600
  echo
}

reset_cache() {
  curl -fsS -X POST "$BASE/reset_prefix_cache" >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------- prompts

tokens_of_file() {
  jq -n --rawfile content "$1" '{content: $content}' |
    curl -fsS -H 'Content-Type: application/json' --data-binary @- "$BASE/tokenize" |
    jq -r '.tokens | length'
}

# The corpus paragraphs in one array, in reading order. Paragraph granularity
# keeps the prompt valid UTF-8 and makes the target length land within ~a few
# hundred tokens without any token-level truncation.
PARAS=()
paras_load() {
  [[ ${#PARAS[@]} -gt 0 ]] && return
  local f p
  for f in "$CORPUS"/ch0[1-8].md; do
    while IFS= read -r -d '' p; do
      (( ${#p} > 20 )) || continue
      PARAS+=("$p")
    done < <(awk 'BEGIN { RS = ""; ORS = "\0" } { gsub(/^\n+/, ""); print }' "$f")
  done
  (( ${#PARAS[@]} > 0 )) || die "no paragraphs in $CORPUS"
}

write_prompt() {
  local n=$1 file=$2 i np
  np=${#PARAS[@]}
  : >"$file.tmp"
  for ((i = 0; i < n; i++)); do
    printf '%s\n\n' "${PARAS[i % np]}" >>"$file.tmp"
  done
  mv "$file.tmp" "$file"
}

# build_prompt <target text tokens> -> prints the achieved token count. Cached
# in $STATE/prompt-<target>.txt so reps and reruns send identical bytes.
build_prompt() {
  local target=$1 file=$STATE/prompt-$1.txt n np all round_tok avg toks it
  if [[ -s $file ]]; then
    tokens_of_file "$file"
    return
  fi
  paras_load
  np=${#PARAS[@]}
  all=$STATE/.corpus.all
  cat "$CORPUS"/ch0[1-8].md >"$all"
  round_tok=$(tokens_of_file "$all")
  avg=$(( round_tok / np + 1 ))          # tokens per paragraph, roughly
  n=$(( (target + avg - 1) / avg ))      # first guess: paragraph count

  for it in $(seq 1 40); do
    (( n > np * 6 )) && n=$(( np * 6 ))
    (( n < 1 )) && n=1
    write_prompt "$n" "$file"
    toks=$(tokens_of_file "$file")
    if (( toks > target )); then
      n=$(( n - (toks - target + avg - 1) / avg ))
    elif (( toks < target - 64 )); then
      n=$(( n + (target - toks + avg - 1) / avg ))
    else
      break
    fi
  done
  toks=$(tokens_of_file "$file")
  printf '%s\n' "$toks" >"$STATE/prompt-$target.tok"
  echo "$toks"
}

prompts() {
  require_server
  corpus >/dev/null
  mkdir -p "$STATE"
  local ctx
  for ctx in $CONTEXTS; do
    printf '%-8s target %-7s text tok %s\n' "$ctx" "$ctx" "$(build_prompt "$ctx")"
  done
}

# ---------------------------------------------------------------- requests

# Radiance opens a stream with a role-only chunk with empty content; only a
# chunk carrying text is a first token.
is_content() {
  [[ $1 == *'"content":"'* && $1 != *'"content":""'* ]] ||
    [[ $1 == *'"reasoning_content":"'* && $1 != *'"reasoning_content":""'* ]]
}

# One streamed request, one TSV row:
#   label prompt_tok cached_tok completion_tok ttft_ms total_ms pp_tps tg_tps e2e_tps
run_one() {
  local label=$1 prompt_file=$2 max_tokens=$3
  local body bodyfile fifo t0 line data first="" last="" usage="" timings=""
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
    if [[ $data == *'"timings"'* ]]; then timings=$data; fi
  done <"$fifo"
  wait "$curlpid" || { cat "$STATE/.curl.err" >&2; die "request failed: $label"; }
  rm -f "$fifo" "$bodyfile"
  [[ -n $usage ]] || die "no usage chunk: $label"
  [[ -n $first ]] || die "no streamed content: $label"

  local pt ct cached ttft total srv
  pt=$(jq -r '.usage.prompt_tokens' <<<"$usage")
  ct=$(jq -r '.usage.completion_tokens' <<<"$usage")
  cached=$(jq -r '.usage.prompt_tokens_details.cached_tokens // 0' <<<"$usage")
  ttft=$(ms_since "$t0" "$first")
  total=$(ms_since "$t0" "$last")

  # The engine's own split of the request (the chunk that carries
  # finish_reason): prompt_n are the tokens actually prefilled, prompt_ms the
  # prefill, predicted_* the decode, and draft_* the MTP drafter. Client clock
  # is kept too; it adds HTTP/forwarding overhead and is the wall time.
  srv=""
  if [[ -n $timings ]]; then
    srv=$(jq -r '[.timings.cache_n, .timings.prompt_n, .timings.prompt_ms,
        .timings.predicted_n, .timings.predicted_ms, .timings.ttft_ms,
        .timings.total_ms, .timings.prompt_per_second,
        .timings.predicted_per_second, .timings.draft_n,
        .timings.draft_n_accepted] | @tsv' <<<"$timings" 2>/dev/null || true)
  fi
  if [[ -z $srv ]]; then
    srv=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
      - - - - - - - - - - -)
  fi
  # label pt cached ct client_ttft client_total + 11 engine fields
  printf '%s\t%d\t%d\t%d\t%d\t%d\t%s\n' "$label" "$pt" "$cached" "$ct" "$ttft" "$total" "$srv" |
    tee -a "$TSV"
}

# ---------------------------------------------------------------- sweep

sweep() {
  need curl jq awk
  require_server
  mkdir -p "$STATE"
  corpus >/dev/null
  paras_load
  : >"$TSV"

  local first_ctx ctx f rep toks
  first_ctx=${CONTEXTS%% *}
  toks=$(build_prompt "$first_ctx")

  # Two rows per point, in this order:
  #   <ctx>-normal  no reset: the prefix cache holds the previous point (and the
  #                 warmup's prompt for the first one), so this is the growing
  #                 session a real agent has;
  #   <ctx>-cold    reset first: cached 0, so TTFT is pure prefill.
  # The cold request leaves its own prompt in the cache, which is exactly what
  # the next point's normal row should inherit, so the order matters.
  for rep in $(seq 1 "$REPS"); do
    reset_cache
    toks=$(tokens_of_file "$STATE/prompt-$first_ctx.txt")
    log "rep $rep/$REPS warmup: $toks tok prompt, 16 tok out (cold engine)"
    run_one warmup "$STATE/prompt-$first_ctx.txt" 16 >/dev/null
    for ctx in $CONTEXTS; do
      f=$STATE/prompt-$ctx.txt
      toks=$(build_prompt "$ctx")
      log "rep $rep/$REPS: $toks tok prompt (target $ctx) normal, $SWEEP_TOKENS tok out"
      run_one "$ctx-normal" "$f" "$SWEEP_TOKENS" >/dev/null
      reset_cache
      log "rep $rep/$REPS: $toks tok prompt (target $ctx) cold, $SWEEP_TOKENS tok out"
      run_one "$ctx-cold" "$f" "$SWEEP_TOKENS" >/dev/null
      curl -fsS "$BASE/stats" >"$STATE/stats-$ctx-$rep.json" 2>/dev/null || true
    done
    (( rep == REPS )) || sleep 5
  done
  echo "wrote $TSV"
  report
}

# ---------------------------------------------------------------- report

# TSV columns: 1 label, 2 prompt, 3 cached, 4 out, 5 client_ttft, 6 client_wall,
# 7 cache_n, 8 prompt_n, 9 prompt_ms, 10 predicted_n, 11 predicted_ms,
# 12 ttft_ms, 13 total_ms, 14 prompt_per_s, 15 predicted_per_s, 16 draft_n,
# 17 draft_accepted.
# One table per mode, one row per rep: cache retention differs between reps, so
# a median across reps would average different cache states. The cold rows have
# cached 0 by construction and are the comparable series.
table() {
  local mode=$1
  echo "### $mode"
  echo
  if [[ $mode == cold ]]; then
    # cached is 0 by construction, so prompt and prefill are the same number and
    # one column named for what it is: the prefill of the whole prompt.
    echo '| target (tok) | rep | cold prefill tok | out tok | prefill s | prefill tok/s | decode s | decode tok/s | total s | draft acc |'
    echo '| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |'
    awk -F'\t' -v mode="-$mode" '
      length($1) > length(mode) && substr($1, length($1) - length(mode) + 1) == mode {
        ctx = substr($1, 1, length($1) - length(mode))
        rep[ctx]++
        printf "| %s | %d | %d | %d | %.2f | %.0f | %.2f | %.0f | %.2f | %s |\n",
               ctx, rep[ctx], $8, $4, $9 / 1000, $14, $11 / 1000, $15, $13 / 1000,
               ($16 > 0 ? sprintf("%.0f %%", 100 * $17 / $16) : "-")
      }' "$TSV"
  else
    echo '| target (tok) | rep | prompt tok | cached | prefill tok | out tok | prefill s | prefill tok/s | decode s | decode tok/s | total s | draft acc |'
    echo '| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |'
    awk -F'\t' -v mode="-$mode" '
      length($1) > length(mode) && substr($1, length($1) - length(mode) + 1) == mode {
        ctx = substr($1, 1, length($1) - length(mode))
        rep[ctx]++
        printf "| %s | %d | %d | %d | %d | %d | %.2f | %.0f | %.2f | %.0f | %.2f | %s |\n",
               ctx, rep[ctx], $2, $3, $8, $4, $9 / 1000, $14, $11 / 1000, $15, $13 / 1000,
               ($16 > 0 ? sprintf("%.0f %%", 100 * $17 / $16) : "-")
      }' "$TSV"
  fi
  echo
}

report() {
  local sum=$STATE/summary.md
  [[ -s $TSV ]] || die "no measurements yet (run sweep)"
  : >"$sum"
  {
    echo "# Qwen4 sweep: prefill and decode vs context, deployed service"
    echo
    echo "Generated $(date -Iseconds) against the deployed service on $BASE"
    echo "(one \`ai on qwen4\` service, no reconfiguration), $(grep -c . "$TSV") rows,"
    echo "REPS=$REPS, $SWEEP_TOKENS tokens out per point, thinking off per request."
    echo
    echo 'Two rows per context, once per rep:'
    echo
    echo '- **normal**: no cache reset, so the prefix cache holds the previous point' \
      '(the warmup prompt for the first one) - the growing session a real agent has.'
    echo '- **cold**: prefix cache reset first, so `cached` is 0 and TTFT is pure prefill.'
    echo
    echo 'prefill tok/s, decode tok/s, prefill s and total s come from the engine'
    echo 'timings chunk (prompt_n/prompt_ms/predicted_per_second); wall s is the'
    echo 'client clock, so it adds HTTP and forwarded-port overhead. prefill tok is what'
    echo 'was actually prefilled, i.e. prompt_tokens - cached_tokens.'
    echo 'Resume depth (`cached`) is not stable between reps: the 2048 MiB prefix'
    echo 'tier and the 72-slot checkpoint store evict different points, so read each'
    echo 'normal row with its own `cached`. The cold series is the stable comparison.'
    echo
    table normal
    table cold
    echo 'Warmup row (16 tok out, cold engine, not steady state):'
    echo
    awk -F'\t' '$1 == "warmup" {
      printf "- %d tok prompt, cached %d, prefill %d tok in %.2f s, decode %.1f tok/s\n",
             $2, $3, $8, $9/1000, $15
    }' "$TSV"
  } >"$sum"
  cat "$sum"
}

case "${1:-}" in
  corpus) corpus ;;
  check) check ;;
  prompts) prompts ;;
  sweep) sweep ;;
  report) report ;;
  bench)
    sweep
    ;;
  -h | --help | "") sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) die "unknown command: $1 (see --help)" ;;
esac
