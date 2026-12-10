# Agent session launchers. Shared across hosts.

# System-mode opencode in the repo with the short_summary prompt.
# Goes through oc, so its flags work here too (e.g. `nyoc -l` selects the
# local Qwen4 model); anything after the first unrecognised arg is passed to
# opencode, then the prompt is appended.
# Host default ports already include 8088 (llama-embed), 8089 (llama-inkling),
# 8090 (llama-vl), 8091 (llama-inkling-unbound) and 8092 (radiance-qwen4).
nyoc() {
  ( cd "$NYX_REPO" && oc -s "$@" --prompt "read short_summary.md" )
}

# Deprecated alias for nypi (formerly the opencode/nyoc launcher).
nyvibe() { nypi "$@"; }

# System-mode pi in the repo with the short_summary prompt. Takes the same
# box flags as oc plus -l/--local for Qwen4 (the default local model) and
# --ink for Inkling Unbound; everything after `--` (or the first other
# argument) goes to pi. The catalog is ~/.pi/agent/models.json (home/pi.nix).
# BOX_GUI=1 exposes /run/user so Pi can use wl-copy / the Wayland clipboard.
nypi() {
  local -a box_flags=(-s) pi_flags=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -s|--system|-x|--relaxed|-n|--network)
        box_flags+=("$1")
        shift
        ;;
      -d|--dir|-p|--port)
        if [ "$#" -lt 2 ]; then
          printf 'nypi: %s needs a value\n' "$1" >&2
          return 2
        fi
        box_flags+=("$1" "$2")
        shift 2
        ;;
      -l|--local)
        pi_flags+=(--model radiance-qwen4/qwen4-35b-a3b-iq4r)
        shift
        ;;
      --ink)
        pi_flags+=(--model inkling-unbound/inkling-2-mini-unbound)
        shift
        ;;
      --)
        shift
        break
        ;;
      *) break ;;
    esac
  done
  ( cd "$NYX_REPO" && BOX_GUI=1 box "${box_flags[@]}" pi "${pi_flags[@]}" "$@" "read short_summary.md" )
}

# opencode in a box. Parses the box flags -s/--system, -x/--relaxed,
# -n/--network, -d/--dir and -p/--port, plus oc's -l/--local and -h/--help,
# before the command; everything after `--` (or the first other argument)
# goes to opencode. `oc -s` is system mode: host root read-only with the
# system allowlists (~/models ro, /dev/kfd) plus any -p holes. `oc -x` is
# relaxed system mode (host namespaces/devices/journal, HOME still masked).
# `oc -l` selects the local Qwen4 model, `--ink` Inkling Unbound. Use
# `oc -- -s SESSION` to reach opencode's own -s/--session flag.
oc_help() {
  cat <<'EOF'
oc: opencode in a box (project mode by default)

Usage: oc [box flags] [-l] [--] [opencode args]

Box flags:
  -s, --system     system mode (host root read-only, ~/models ro, /dev/kfd)
  -x, --relaxed    relaxed system mode (host namespaces/devices/journal,
                   /run/user; $HOME still masked)
  -n, --network    keep the host network namespace (agent-browser CDP)
  -d, --dir DIR    read-write-bind host DIR (repeatable; relative to ~)
  -p, --port PORT  forward host-loopback TCP PORT (repeatable)

oc flags:
  -l, --local      use local Qwen4 (-m radiance-qwen4/qwen4-35b-a3b-iq4r)
  --ink            use local Inkling Unbound (-m inkling-unbound/inkling-2-mini-unbound)
  -h, --help       show this help and opencode's help

Everything after -- (or the first unrecognised argument) goes to opencode,
e.g. `oc -- -s SESSION`.
EOF
}

oc() {
  local -a box_flags=() oc_flags=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -s|--system|-x|--relaxed|-n|--network)
        box_flags+=("$1")
        shift
        ;;
      -d|--dir|-p|--port)
        if [ "$#" -lt 2 ]; then
          printf 'oc: %s needs a value\n' "$1" >&2
          return 2
        fi
        box_flags+=("$1" "$2")
        shift 2
        ;;
      -l|--local)
        oc_flags+=(-m radiance-qwen4/qwen4-35b-a3b-iq4r)
        shift
        ;;
      --ink)
        oc_flags+=(-m inkling-unbound/inkling-2-mini-unbound)
        shift
        ;;
      -h|--help)
        oc_help
        printf '\n'
        opencode --help
        return
        ;;
      --)
        shift
        break
        ;;
      *) break ;;
    esac
  done
  box "${box_flags[@]}" opencode "${oc_flags[@]}" "$@"
}

# pi in a box. Same flags as oc (-s/--system, -x/--relaxed, -n/--network,
# -d/--dir, -p/--port, -l/--local, -h/--help); everything after `--` (or the
# first other argument) goes to pi. No repo cd and no short_summary prompt, so
# this is `nypi` without the repo convention.
# Two pi-specific bits: ~/.pi (models.json, auth, sessions) is bound rw because
# project mode's HOME mask hides it, and BOX_GUI=1 exposes /run/user so pi can
# use wl-copy (set BOX_GUI=0 to opt out).
p_help() {
  cat <<'EOF'
p: pi in a box (project mode by default)

Usage: p [box flags] [-l] [--] [pi args]

Box flags:
  -s, --system     system mode (host root read-only, ~/models ro, /dev/kfd)
  -x, --relaxed    relaxed system mode (host namespaces/devices/journal,
                   /run/user; $HOME still masked)
  -n, --network    keep the host network namespace
  -d, --dir DIR    read-write-bind host DIR (repeatable; relative to ~)
  -p, --port PORT  forward host-loopback TCP PORT (repeatable)

p flags:
  -l, --local      use local Qwen4 (--model radiance-qwen4/qwen4-35b-a3b-iq4r)
  --ink            use local Inkling Unbound (--model inkling-unbound/inkling-2-mini-unbound)
  -h, --help       show this help and pi's help

Everything after -- (or the first unrecognised argument) goes to pi, e.g.
`p -- -p 'fix the build'` for pi's own -p/--print.
EOF
}

p() {
  local -a box_flags=() pi_flags=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -s|--system|-x|--relaxed|-n|--network)
        box_flags+=("$1")
        shift
        ;;
      -d|--dir|-p|--port)
        if [ "$#" -lt 2 ]; then
          printf 'p: %s needs a value\n' "$1" >&2
          return 2
        fi
        box_flags+=("$1" "$2")
        shift 2
        ;;
      -l|--local)
        pi_flags+=(--model radiance-qwen4/qwen4-35b-a3b-iq4r)
        shift
        ;;
      --ink)
        pi_flags+=(--model inkling-unbound/inkling-2-mini-unbound)
        shift
        ;;
      -h|--help)
        p_help
        printf '\n'
        pi --help
        return
        ;;
      --)
        shift
        break
        ;;
      *) break ;;
    esac
  done
  # pi's state (auth, models.json, sessions) lives in ~/.pi; project mode
  # rebuilds HOME from a cache allowlist, so bind it back explicitly.
  [ -d "$HOME/.pi" ] && box_flags+=(-d .pi)
  BOX_GUI=${BOX_GUI:-1} box "${box_flags[@]}" pi "${pi_flags[@]}" "$@"
}

# Agent-browser session: project-mode opencode with the host network so the
# agent-browser skill can drive the host's dedicated Chromium (CDP 9222).
# Results live in a stable workspace outside the repo. Remaining args are the
# first prompt (joined); no args starts the TUI without one.
ab() {
  local dir="$HOME/ab_workspace" prompt="$*"
  mkdir -p "$dir" || return 1
  # Ensure the dedicated host Chromium is up, then drop the helper session:
  # the browser is externally owned and stays, but the daemon (and its tab)
  # do not linger. The wrapper disables the stream server on the way out.
  agent-browser --session ab tab list >/dev/null 2>&1 || true
  agent-browser --session ab close >/dev/null 2>&1 || true
  local -a oc=(opencode)
  [ -n "$prompt" ] && oc+=(--prompt "$prompt")
  ( cd "$dir" && AGENT_BROWSER_CDP=9222 box -n bash -c '
      mkdir -p -m 700 "$HOME/.run" || exit 1
      export XDG_RUNTIME_DIR="$HOME/.run"
      exec "$@"
    ' ab "${oc[@]}" )
}
