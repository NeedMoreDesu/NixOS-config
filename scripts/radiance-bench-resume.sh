#!/usr/bin/env bash
set -euo pipefail

# radiance-bench-resume -- does a finished session's prefix survive an
# unrelated side session? A pi-shaped conversation is sent cold, an unrelated
# short request (an image question by default) runs in between, and the same
# conversation is sent again: `cached_tokens` and TTFT say whether the engine
# restored it or re-prefilled it. Three iterations per arm, prefix cache reset
# before each, so the answer is a rate and not one sample.
#
# Runs the same arms as radiance-bench-1seq (write them first with
# `radiance-bench-1seq configs`):
#
#   a = one slot:  max-num-seqs 1, max-model-len 131072, gpu-memory-mib 13312
#   c = deployed:  max-num-seqs 2, max-model-len 131072, gpu-memory-mib 13312
#
# usage: radiance-bench-resume <a|c> [...]
#
# Environment: RADIANCE, RADIANCE_BENCH_DIR, PORT, IMG (a PNG/JPEG for the side
# session; unset sends a short text question instead), ITERS (default 3),
# CONV (prompt file, default the 63.5k two-book prompt from the 1seq bench).
#
# Read together with the KV/state counters kept per iteration:
# `linear_cached_tokens` is how far a usable recurrent-state snapshot reaches,
# `hit_cuts.resumed_below`/`hit_cut_tokens` is what the restore had to drop,
# `kv_dropped.vram_to_host.reserve` shows finished conversations being copied
# out of VRAM into the host prefix tier (`prefix-cache-mib`), and
# `checkpoints_written`/`ckpt_evictions.retention` are the 24-slot state store.

RADIANCE=${RADIANCE:-radiance}
PORT=${PORT:-8094}
BASE=http://127.0.0.1:$PORT
ROOT=${RADIANCE_BENCH_DIR:-$HOME/.local/share/radiance-bench}
STATE=$ROOT/1seq
MODEL_ID=qwen4-35b-a3b-iq4r
CONV=${CONV:-$STATE/prompt-63554.txt}
IMG=${IMG:-}
ITERS=${ITERS:-3}
INSTRUCTION='Answer in a short paragraph.'

srv=
cur_arm=
die() { echo "radiance-bench-resume: $*" >&2; exit 2; }
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
now_ns() { date +%s%N; }
ms() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.0f", (b - a) / 1e6 }'; }

need() {
  local c
  for c in "$@"; do command -v "$c" >/dev/null || die "missing command: $c"; done
}

stop() {
  [[ -n $srv ]] || return 0
  kill -TERM "$srv" 2>/dev/null || true
  local i
  for i in $(seq 1 90); do kill -0 "$srv" 2>/dev/null || break; sleep 1; done
  kill -KILL "$srv" 2>/dev/null || true
  wait "$srv" 2>/dev/null || true
  srv=
}
trap stop EXIT

start() {
  local arm=$1
  cur_arm=$arm
  [[ -f $STATE/$arm.yaml ]] || die "missing $STATE/$arm.yaml (run: radiance-bench-1seq configs)"
  setsid "$RADIANCE" --config "$STATE/$arm.yaml" >>"$STATE/$arm.resume.log" 2>&1 &
  srv=$!
  local i
  for i in $(seq 1 300); do
    curl -fsS "$BASE/health" >/dev/null 2>&1 && return 0
    if ! kill -0 "$srv" 2>/dev/null; then
      tail -30 "$STATE/$arm.resume.log" >&2
      die "server exited while loading (arm $arm)"
    fi
    sleep 1
  done
  die "no /health within 300 s"
}

stats() { curl -fsS "$BASE/stats" >"$STATE/$1" 2>/dev/null || true; }

# One streamed request; TSV row: arm label prompt_tok cached_tok out_tok
# ttft_ms total_ms.
run_body() {
  local arm=$1 label=$2 body=$3 out=$STATE/resume-$1.tsv
  local fifo t0 line data first="" last="" usage=""
  fifo=$(mktemp -u "$STATE/.rs.XXXXXX")
  mkfifo "$fifo"
  t0=$(now_ns)
  curl -sS -N --max-time 3600 -H 'Content-Type: application/json' \
    --data-binary "@$body" "$BASE/v1/chat/completions" >"$fifo" &
  local pid=$!
  while IFS= read -r line; do
    [[ $line == data:* ]] || continue
    data=${line#data: }
    [[ $data == "[DONE]" ]] && continue
    if [[ -z $first ]]; then
      [[ $data == *'"content":"'* && $data != *'"content":""'* ]] ||
        [[ $data == *'"reasoning_content":"'* && $data != *'"reasoning_content":""'* ]] || continue
      first=$(now_ns)
    fi
    last=$(now_ns)
    [[ $data == *'"usage"'* ]] && usage=$data
  done <"$fifo"
  wait "$pid" || die "request failed: $arm/$label"
  rm -f "$fifo"
  [[ -n $usage ]] || die "no usage chunk: $arm/$label"
  [[ -n $first ]] || die "no streamed content: $arm/$label"
  local pt ca ct
  pt=$(jq -r '.usage.prompt_tokens' <<<"$usage")
  ca=$(jq -r '.usage.prompt_tokens_details.cached_tokens // 0' <<<"$usage")
  ct=$(jq -r '.usage.completion_tokens' <<<"$usage")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$arm" "$label" "$pt" "$ca" "$ct" \
    "$(ms "$t0" "$first")" "$(ms "$t0" "$last")" | tee -a "$out"
}

body_text() { # prompt_file max_tokens out
  jq -n --rawfile text "$1" --arg model "$MODEL_ID" --arg instr "$INSTRUCTION" \
    --argjson mt "$2" '{model: $model,
      messages: [{role: "user", content: ($text + "\n\n" + $instr)}],
      max_tokens: $mt, chat_template_kwargs: {enable_thinking: false},
      stream: true, stream_options: {include_usage: true}}' >"$3"
}

body_image() { # image max_tokens out
  local b64 mime
  b64=$(base64 -w0 "$1")
  case ${1,,} in
    *.png) mime=image/png ;;
    *.jpg | *.jpeg) mime=image/jpeg ;;
    *.webp) mime=image/webp ;;
    *) mime=image/png ;;
  esac
  jq -n --arg model "$MODEL_ID" --arg b64 "$b64" --arg mime "$mime" --argjson mt "$2" '{
      model: $model,
      messages: [{role: "user", content: [
        {type: "text", text: "What is on this screen? One sentence."},
        {type: "image_url", image_url: {url: ("data:" + $mime + ";base64," + $b64)}}
      ]}],
      max_tokens: $mt, chat_template_kwargs: {enable_thinking: false},
      stream: true, stream_options: {include_usage: true}}' >"$3"
}

probe() {
  local arm=$1 i
  need jq curl awk
  : >"$STATE/resume-$arm.tsv"
  log "arm $arm: start (side session: ${IMG:-text question})"
  start "$arm"

  body_text "$CONV" 64 "$STATE/.resume-conv.json"
  if [[ -n $IMG ]]; then
    [[ -s $IMG ]] || die "no such image: $IMG"
    body_image "$IMG" 64 "$STATE/.resume-side.json"
  else
    jq -n --arg model "$MODEL_ID" --argjson mt 64 '{model: $model,
      messages: [{role: "user", content: "Name three colours, comma separated."}],
      max_tokens: $mt, chat_template_kwargs: {enable_thinking: false},
      stream: true, stream_options: {include_usage: true}}' >"$STATE/.resume-side.json"
  fi

  for i in $(seq 1 "$ITERS"); do
    curl -fsS -X POST "$BASE/reset_prefix_cache" >/dev/null 2>&1 || true
    log "arm $arm iter $i: cold turn"
    run_body "$arm" "i$i-cold" "$STATE/.resume-conv.json"
    log "arm $arm iter $i: side session"
    run_body "$arm" "i$i-side" "$STATE/.resume-side.json"
    log "arm $arm iter $i: the same turn again"
    run_body "$arm" "i$i-resume" "$STATE/.resume-conv.json"
    stats "$arm-i$i-resume.stats.json"
    jq -r '"    state: lin_cached=\(.linear_cached_tokens) lin_hit=\((.linear_hit_rate*1000|floor)/1000) ckpt_written=\(.checkpoints_written // "n/a") ckpt_ev_retention=\(.ckpt_evictions.retention // "n/a") snapshots_dropped=\(.snapshots_dropped.retention // "n/a") cut_nosnap=\(.hit_cuts.no_snapshot // "n/a") cut_below=\(.hit_cuts.resumed_below // "n/a") cut_tokens=\(.hit_cut_tokens) kv_cached=\(.kv_tokens_cached)"' \
      "$STATE/$arm-i$i-resume.stats.json"
  done

  stop
  log "arm $arm: done ($STATE/resume-$arm.tsv)"
}

[[ $# -gt 0 ]] || die "usage: radiance-bench-resume <a|c> [...]"
for arm in "$@"; do probe "$arm"; sleep 5; done
