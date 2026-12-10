#!/usr/bin/env bash
set -euo pipefail

# Local AI service toggle. The registry is intentionally plain data: keep it
# in sync with the systemd user services in home/local-ai.nix,
# home/embeddings.nix, home/local-vl.nix and home/radiance.nix.
#
#   unit|kind|rank|label|aliases|fetch-command|model-path
#
# rank is only used by -e/--embeddings and -l/--llm to pick the best service
# of that kind (lower wins).
services=(
  "radiance-qwen4|llm|5|Qwen4-35B-A3B IQ4R-V4|qwen4 qwen q4 iq4r radiance|fetch-qwen4|$HOME/models/qwen4-35b-a3b/qwen4-35b-a3b-iq4r-v4.rad"
  "llama-inkling-unbound|llm|10|Inkling 2 Mini Unbound|unbound inkling|fetch-inkling-unbound --vision|$HOME/models/inkling-2-mini-unbound/Inkling-2-Mini-Unbound-v3-Q4_K_M.gguf"
  "llama-inkling|llm|20|Inkling 2 Mini (original)|original orig incl|fetch-inkling --vision|$HOME/models/inkling-2-mini/Inkling-2-Mini-UD-Q4_K_M.gguf"
  "llama-vl|llm|30|LFM2.5-VL 1.6B|lfm lfm25 lfm2.5vl vl vlm vision|fetch-lfm25vl|$HOME/models/lfm2.5-vl-1.6b/LFM2.5-VL-1.6B-Q8_0.gguf"
  "llama-embed|embeddings|10|EmbeddingGemma 2|embeddinggemma embedding embed emb gemma|fetch-embeddinggemma2|$HOME/models/embeddinggemma-2/embeddinggemma-2-Q8_0.gguf"
)

usage() {
  cat <<'EOF'
usage: ai [on|off|r|restart|list] [TARGET...]

  on TARGET...         start for this session (target required)
  off [TARGET...]      stop (no target = all)
  r|restart TARGET...  restart; alias r (target required)
  list|ls [TARGET...]  show state; targets search/filter (no target = all)

  With no arguments, show this help and an overview of all services
  (unit, active, enabled, kind, label).

targets (on/off/r/list):
  -e, --embeddings     best embedding service
  -l, --llm            best LLM service
  NAME                 case-insensitive partial match on unit, label or alias
                       (e.g. gemma, InCl, lfm)

examples:
  ai
  ai list
  ai ls InCl
  ai on -e
  ai on -l
  ai on lfm
  ai off
  ai on gemma
  ai off incl
  ai r -l
EOF
}

die() {
  echo "ai: $*" >&2
  exit 2
}

declare -a sel=()

add() {
  local u
  for u in "${sel[@]}"; do
    [[ $u == "$1" ]] && return
  done
  sel+=("$1")
}

best_of_kind() {
  local want=$1 entry unit kind rank label aliases hint model best="" best_rank=""
  while IFS='|' read -r unit kind rank label aliases hint model; do
    [[ $kind == "$want" ]] || continue
    if [[ -z $best || $rank -lt $best_rank ]]; then
      best=$unit
      best_rank=$rank
    fi
  done <<<"$(printf '%s\n' "${services[@]}")"
  [[ -n $best ]] || die "no service of kind '$want' is configured"
  add "$best"
}

add_all() {
  local entry unit kind rank label aliases hint model
  while IFS='|' read -r unit kind rank label aliases hint model; do
    add "$unit"
  done <<<"$(printf '%s\n' "${services[@]}")"
}

# Partial, case-insensitive match on unit + label + aliases. Hyphens,
# underscores and spaces are ignored so "embeddinggemma" also matches
# "embedding-gemma". Too-short names are rejected: use -e/-l instead of a
# one-letter pattern that would match half the registry. `on`/`restart` also
# reject an ambiguous match, so a broad name cannot accidentally start every
# model.
add_name() {
  local q=${1,,} entry unit kind rank label aliases hint model hay compact
  local -a matches=()
  if [[ ${#q} -gt 1 ]]; then
    while IFS='|' read -r unit kind rank label aliases hint model; do
      hay="${unit,,} ${label,,} ${aliases,,}"
      compact=${hay//[-_ ]/}
      if [[ $hay == *"$q"* || $compact == *"${q//[-_ ]/}"* ]]; then
        matches+=("$unit")
      fi
    done <<<"$(printf '%s\n' "${services[@]}")"
    if ((${#matches[@]} == 0)); then
      die "no service matches '$1'"
    fi
    if ((${#matches[@]} > 1)) && [[ $action == on || $action == restart ]]; then
      printf "ai: '$1' matches multiple services:\n" >&2
      do_list >&2
      die "choose one target"
    fi
    for unit in "${matches[@]}"; do add "$unit"; done
  else
    die "target '$1' is too short; use -e/--embeddings or -l/--llm"
  fi
}

resolve_targets() {
  local t
  for t in "$@"; do
    case "$t" in
      -e | --embedding | --embeddings) best_of_kind embeddings ;;
      -l | --llm | --llms) best_of_kind llm ;;
      -a | --all | all | everything | '*')
        die "targeting every service was removed; name one service (see 'ai')"
        ;;
      *) add_name "$t" ;;
    esac
  done
}

info() {
  local unit=$1 entry kind rank label aliases hint model
  while IFS='|' read -r entry_unit kind rank label aliases hint model; do
    [[ $entry_unit == "$unit" ]] || continue
    printf '  %-14s %s  (%s)\n' "$unit" "$label" "$hint"
    if [[ ! -e $model ]]; then
      printf '    model missing: %s\n    fetch with: %s\n' "$model" "$hint"
    fi
    return
  done <<<"$(printf '%s\n' "${services[@]}")"
}

overview_row() {
  local unit=$1 entry kind rank label aliases hint model active enabled unit_file
  while IFS='|' read -r entry kind rank label aliases hint model; do
    [[ $entry == "$unit" ]] || continue
    unit_file="$HOME/.config/systemd/user/$unit.service"
    if [[ ! -e $unit_file ]]; then
      active=missing
      enabled=missing
    else
      active=$(systemctl --user is-active "$unit" 2>/dev/null || true)
      enabled=$(systemctl --user is-enabled "$unit" 2>/dev/null || true)
      active=${active:-unknown}
      enabled=${enabled:-unknown}
    fi
    printf '%-14s %-9s %-9s %-11s %s\n' "$unit" "$active" "$enabled" "$kind" "$label"
    return
  done <<<"$(printf '%s\n' "${services[@]}")"
}

do_overview() {
  local unit
  printf '%-14s %-9s %-9s %-11s %s\n' UNIT ACTIVE ENABLED KIND LABEL
  if ((${#sel[@]})); then
    for unit in "${sel[@]}"; do overview_row "$unit"; done
  else
    for unit in "${services[@]%%|*}"; do overview_row "$unit"; done
  fi
}

do_list() {
  local unit kind rank label aliases hint model
  printf '%-14s %-11s %s\n' UNIT KIND LABEL
  while IFS='|' read -r unit kind rank label aliases hint model; do
    printf '%-14s %-11s %s\n' "$unit" "$kind" "$label"
  done <<<"$(printf '%s\n' "${services[@]}")"
}

action=${1:-}
[[ $action == r ]] && action=restart
[[ $action == ls ]] && action=list
case "$action" in
  on | off | restart)
    shift
    if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
      die "run as your user, not root/sudo (systemctl --user target)"
    fi
    if ! systemctl --user show-environment >/dev/null 2>&1; then
      die "cannot reach the systemd user manager (no user session bus?)"
    fi
    resolve_targets "$@"
    # No target: `on` and `restart` must name a service; show the registry so
    # the choice is obvious. `off` without a target still means everything.
    if ((${#sel[@]} == 0)); then
      if [[ $action == on || $action == restart ]]; then
        printf "ai: '%s' needs a target; choose one of:\n" "$action" >&2
        do_list >&2
        exit 2
      fi
      add_all
    fi
    ;;
  list)
    shift
    if ! systemctl --user show-environment >/dev/null 2>&1; then
      die "cannot reach the systemd user manager (no user session bus?)"
    fi
    resolve_targets "$@"
    do_overview
    exit 0
    ;;
  status)
    die "'status' was removed; use 'ai list' (alias 'ai ls')"
    ;;
  "")
    usage
    if systemctl --user show-environment >/dev/null 2>&1; then
      printf '\n'
      do_overview
    else
      printf '\nai: cannot reach the systemd user manager; overview unavailable\n' >&2
    fi
    exit 0
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac

failed=0
for unit in "${sel[@]}"; do
  echo "== $unit"
  info "$unit"
  unit_file="$HOME/.config/systemd/user/$unit.service"
  case "$action" in
    on)
      if [[ ! -e $unit_file ]]; then
        echo "ai: $unit is not installed at $unit_file" >&2
        echo "ai: run 'nyx' to relink the home-manager unit" >&2
        failed=1
        continue
      fi
      systemctl --user daemon-reload
      if systemctl --user start "$unit"; then
        if ! systemctl --user is-active --quiet "$unit"; then
          echo "ai: $unit did not become active (missing model? see hint above)" >&2
          failed=1
        fi
      else
        failed=1
      fi
      ;;
    off)
      # The units have no [Install] section, so they never autostart. Just
      # stop the running process; never `systemctl disable` a home-manager
      # unit symlink (it removes the unit file and breaks the next `ai on`).
      systemctl --user stop "$unit" || failed=1
      ;;
    restart)
      if [[ ! -e $unit_file ]]; then
        echo "ai: $unit is not installed at $unit_file" >&2
        echo "ai: run 'nyx' to relink the home-manager unit" >&2
        failed=1
        continue
      fi
      systemctl --user daemon-reload
      if systemctl --user restart "$unit"; then
        if ! systemctl --user is-active --quiet "$unit"; then
          echo "ai: $unit did not become active (missing model? see hint above)" >&2
          failed=1
        fi
      else
        failed=1
      fi
      ;;
  esac
done

exit "$failed"
