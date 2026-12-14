# bwrap agent sandboxes. Shared across hosts; sourced from
# hosts/<host>/bashrc.sh (which sets NYX_REPO/NYX_HOST).
#
# box [cmd]            project mode (default): runtime dirs + $PWD + one
#                      random /tmp + ~/temp rw. HOME is deny-by-default
#                      with a build cache allowlist (no credentials).
# box -s|--system [cmd] system mode: / read-only, $PWD + host /tmp +
#                      ~/temp writable, HOME rebuilt from the settings
#                      allowlist plus the project build-cache/toolchain
#                      lists. /dev/kfd (ROCm) is bound; ~/models is
#                      visible read-only.
# box -x|--relaxed [cmd] relaxed system mode: binds the host root read-write
#                      (host namespaces, /dev, journal and /run/user) and
#                      rebuilds only $HOME from the allowlist. Use it when the
#                      agent needs host processes, host networking, D-Bus or
#                      devices; it is a HOME lock, not a sandbox.
#
# All modes expose ~/Pictures/Screenshots read-only.
#
# -u|--unbox skips the sandbox entirely: the command runs directly in the
# current environment (no bwrap, no pasta, no HOME mask). Mode/network flags
# are inert with it. Mainly used through the oc/p/nypi wrappers.
#
# -d|--dir PATH may be repeated: read-write-bind an extra host directory at
# the same path, even one the HOME mask would otherwise hide. Relative paths
# resolve under $PWD (`-d ../sibling` -> the workspace's sibling); `~/` is
# expanded.
#
# -p|--port PORT may be repeated and/or given a comma-separated list; each
# port adds a host-loopback TCP hole into the egress-only pasta namespace
# (and nothing else). BOX_DEFAULT_PORTS (host policy, comma-separated) is
# forwarded first; `-p` appends to it. `-n` bypasses pasta, so ports have no
# effect there. Relaxed mode keeps the host network, so ports are irrelevant.
#
# The command defaults to `bash -i`. The home lists are policy: add only
# what the agent actually needs. Secrets are absent by default, which is
# the point - no blacklist to keep in sync as tools add new files.
# BOX_SECRETS=1 opts known credential paths back in read-only;
# BOX_GUI=1 binds /run/user (+ /dev/dri in project mode).
#
# Relaxed mode still uses bwrap's user namespace: it cannot sudo (no new
# privileges) and can only ptrace descendants (yama ptrace_scope=1, and the
# target's user namespace must match). It is not a stronger trust boundary
# than "the agent can run commands as mika"; hiding $HOME only keeps casual
# file reads out. /run/user exposes the host shell/keyring/agent sockets, so
# the SEANCE_/ZMX_ sockets are masked there even in relaxed mode.

# --- system mode: settings that are useful for investigating the box -----

_BOX_SYSTEM_RW=(
  .local/share/opencode
  .local/state/opencode
  .cache/opencode
  # opencode 2.x writes its client config (cli.json) and the background
  # service config (service.json) into the config dir, so it cannot be
  # read-only. Policy stays Nix: opencode.jsonc is a store symlink that
  # home-manager re-links on every activation (force = true).
  .config/opencode
  # pi agent state (models.json, sessions, auth)
  .pi
  .local/state/nix
  .cache/nix
  # Shared scratch/log handoff. Host rw in both modes; do not put
  # credentials here.
  temp
  # The config repo itself: system mode hides HOME behind a tmpfs, so
  # without this only the $PWD workspace bind (e.g. nyvibe) exposes it.
  # rw so an agent can edit and commit from any cwd.
  nixos_config
)

_BOX_SYSTEM_RO=(
  .bashrc
  .gitconfig
  .config/kdeglobals
  .config/kwinrc
  .config/kglobalshortcutsrc
  .config/kscreenlockerrc
  .config/klipperrc
  .config/kaccessrc
  .config/kded5rc
  .config/kded6rc
  .config/kdedefaults
  .config/KDE
  .config/plasma-workspace
  .config/kate
  .config/katerc
  .config/katevirc
  .config/konsolerc
  .config/mimeapps.list
  .config/gtkrc
  .config/gtkrc-2.0
  .config/gtk-3.0
  .config/gtk-4.0
  .config/fontconfig
  .config/autostart
  .config/environment.d
  .config/systemd
  .config/ghostty
  .config/seance
  .config/qtvirtualkeyboard
  .config/session
  .config/xsettingsd
  .local/share/plasma
  .local/share/kwin
  .local/share/konsole
  .local/share/kate
  .local/share/color-schemes
  .local/share/plasma-manager
  .local/share/wallpapers
  .emacs.d
  seance
  # Model weights for local inference (llama.cpp/ROCm). Read-only: the
  # agent may load them but must not replace the pinned files.
  models
)

# --- project mode: toolchain state, never credential files ---------------
# Compilers/toolchains themselves come from /nix/store and
# /run/current-system; these are the per-user caches and module stores that
# would otherwise be re-downloaded into the missing HOME. Credential files
# that sit next to them (.cargo/credentials.toml, .m2/settings.xml,
# .gradle/gradle.properties, .npmrc, .yarnrc.yml, .stack/config.yaml) are
# deliberately not mounted. The opencode entries below are the exception:
# its state dirs already carry auth.json (provider keys), and the config dir
# must be writable for 2.x (see the .config/opencode note).

_BOX_PROJECT_RW=(
  # opencode: auth/DB state plus the config dir, which 2.x writes at runtime
  # (cli.json = terminal client prefs migrated from tui.json; service.json =
  # background server config, incl. its generated localhost password).
  .local/share/opencode
  .local/state/opencode
  .cache/opencode
  .config/opencode
  # nix
  .local/state/nix
  .cache/nix
  # C/C++/Rust
  .cache/ccache
  .ccache
  .cache/sccache
  .cache/clangd
  .cache/rust-analyzer
  .cargo/registry
  .cargo/git
  # Go
  .cache/go-build
  .cache/gopls
  .go/pkg/mod
  .go/bin
  # JS/TS
  .npm
  .bun/install/cache
  .local/share/pnpm
  .yarn/berry/cache
  .cache/node
  .cache/typescript
  .cache/ms-playwright
  .cache/electron
  # Python
  .cache/pip
  .cache/uv
  .local/share/uv
  .cache/pypoetry
  .cache/pre-commit
  # JVM
  .m2/repository
  .gradle/caches
  .gradle/wrapper
  # Haskell
  .cabal/packages
  .cabal/store
  # misc
  .cache/zig
  .cache/huggingface
  .cache/torch
  .local/share/direnv
  # shared scratch/log handoff (host rw; not a credential path)
  temp
)

_BOX_PROJECT_RO=(
  .gitconfig
  .config/git
  .cargo/config.toml
  .rustup
  .ghcup
  .local/share/nix
  .nix-profile
  .nix-defexpr
  .local/bin
)

# User data exposed read-only in BOTH modes. Screenshots are inputs for UI
# work; the agent may read them but must not overwrite/delete them.
_BOX_SHARED_RO=(
  Pictures/Screenshots
)

# Opt-in only: known credential stores, read-only (BOX_SECRETS=1). Read-only
# means git push works, but adding known_hosts / signing-key edits do not.
_BOX_SECRETS=(
  .ssh
  .gnupg
  .aws
  .kube
  .docker
  .netrc
  .git-credentials
  .npmrc
  .config/gh
  .config/gcloud
)

# Resolve a --dir argument to a host path. Relative paths resolve under the
# host $PWD (the workspace the box chdirs to) so `-d ..` / `-d ../sibling`
# mean what they look like; `~`/`~/` expand under $HOME, absolute paths pass
# through.
_box_dir_path() {
  case "$1" in
    "~") printf '%s' "$HOME" ;;
    "~/"*) printf '%s/%s' "$HOME" "${1#"~/"}" ;;
    /*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$PWD" "$1" ;;
  esac
}

# Refuse a workspace that would shadow a special mount or re-expose a
# masked path. The workspace bind is applied last, so PWD=/tmp would shadow
# the project-mode private /tmp (and is pointless with the system-mode host
# /tmp bind), PWD=$HOME would re-expose the hidden home, etc.
_box_guard_pwd() {
  local pwd_real mask mask_real
  pwd_real=$(realpath -- "$PWD") || return 1
  if [ "$pwd_real" = / ]; then
    printf 'box: refusing workspace /\n' >&2
    return 1
  fi
  for mask in "$HOME" /tmp /dev /dev/shm /proc /sys \
              /var/log/journal /run/log/journal "/run/user/$(id -u)"; do
    mask_real=$(realpath -- "$mask" 2>/dev/null) || continue
    case "$mask_real" in
      "$pwd_real"|"$pwd_real"/*)
        printf 'box: refusing workspace %s (it would shadow/re-expose %s)\n' \
          "$PWD" "$mask" >&2
        return 1
        ;;
    esac
  done
  return 0
}

box_help() {
  cat <<'EOF'
box: bwrap agent sandbox

Usage: box [flags] [cmd]

Modes:
  (default)        project mode: runtime dirs + $PWD + one random /tmp +
                   ~/temp rw. HOME is deny-by-default with a build-cache
                   allowlist (no credentials).
  -s, --system     system mode: / read-only, $PWD + host /tmp + ~/temp
                   writable, HOME rebuilt from the settings allowlist plus
                   the project build-cache/toolchain lists. /dev/kfd (ROCm)
                   is bound; ~/models is visible read-only.
  -x, --relaxed    relaxed system mode: binds the host root read-write
                   (host namespaces, /dev, journal and /run/user) and
                   rebuilds only $HOME from the allowlist. Use it when the
                   agent needs host processes, host networking, D-Bus or
                   devices; it is a HOME lock, not a sandbox.

Flags:
  -u, --unbox      run the command directly, no sandbox (bwrap/pasta are
                   skipped; mode and network flags are inert)
  -n, --network    keep the host network namespace (agent-browser CDP)
  -d, --dir PATH   read-write-bind host DIR (repeatable; relative to PWD)
  -p, --port PORT  forward host-loopback TCP PORT (repeatable, or comma-
                   separated; BOX_DEFAULT_PORTS is forwarded first)
  -h, --help       show this help

The command defaults to `bash -i`. All modes expose ~/Pictures/Screenshots
read-only. Secrets are absent by default; BOX_SECRETS=1 opts known credential
paths back in read-only. BOX_GUI=1 binds /run/user (+ /dev/dri in project
mode). Relaxed mode keeps the host network, so ports are inert there.
EOF
}

box() {
  local mode=project network=0 relaxed=0 unbox=0
  local -a port_specs=() dir_specs=()
  [ -n "${BOX_DEFAULT_PORTS:-}" ] && port_specs+=("$BOX_DEFAULT_PORTS")
  while :; do
    case "${1:-}" in
      -s|--system)
        mode=system
        shift
        ;;
      -x|--relaxed)
        mode=system
        relaxed=1
        shift
        ;;
      -u|--unbox)
        unbox=1
        shift
        ;;
      -n|--network)
        network=1
        shift
        ;;
      -d|--dir)
        if [ "$#" -lt 2 ]; then
          printf 'box: %s needs a directory\n' "$1" >&2
          return 2
        fi
        dir_specs+=("$2")
        shift 2
        ;;
      --dir=*)
        dir_specs+=("${1#*=}")
        shift
        ;;
      -p|--port)
        if [ "$#" -lt 2 ]; then
          printf 'box: %s needs a port\n' "$1" >&2
          return 2
        fi
        port_specs+=("$2")
        shift 2
        ;;
      --port=*)
        port_specs+=("${1#*=}")
        shift
        ;;
      -h|--help)
        box_help
        return
        ;;
      --)
        shift
        break
        ;;
      *) break ;;
    esac
  done

  local -a flags cmd=("$@")
  [ "${#cmd[@]}" -eq 0 ] && cmd=(bash -i)

  # -u|--unbox: no sandbox at all. Run the command in the current
  # environment -- no bwrap, no pasta, no HOME mask, no tty watcher,
  # no workspace guard. Mode and network flags given alongside it are
  # inert (-u wins), so wrappers like `nyoc -s ... -u` just work.
  if [ "$unbox" -eq 1 ]; then
    "${cmd[@]}"
    return $?
  fi

  # --new-session detaches the boxed command from the PTY's foreground
  # process group, so resize SIGWINCH never reaches TUIs. Wrap interactive
  # commands with the in-box watcher (resolved on the host; its absolute
  # /nix/store path is passed into the sandbox). BOX_NO_TTY_WATCH=1 opts out.
  local -a run_cmd=("${cmd[@]}")
  local tty_watch=""
  if [ "${BOX_NO_TTY_WATCH:-0}" != 1 ] && [ -t 0 ]; then
    tty_watch=$(command -v box-tty-watch 2>/dev/null) || tty_watch=""
  fi
  [ -n "$tty_watch" ] && run_cmd=("$tty_watch" -- "${cmd[@]}")

  _box_guard_pwd || return 1

  # Relaxed mode is about using the host, not about network isolation: keep
  # the host netns (and make -p/--port inert).
  [ "$relaxed" -eq 1 ] && network=1

  # Shared scratch/log handoff in both modes. Create it on the host so the
  # --bind-try in the HOME allowlists always has a source.
  mkdir -p "$HOME/temp" 2>/dev/null || true

  if [ "$network" -eq 0 ] && [ ! -e /dev/net/tun ]; then
    printf 'box: /dev/net/tun missing: load tun (sudo modprobe tun) or use -n/--network\n' >&2
    return 1
  fi

  if [ "$mode" = system ]; then
    local p
    if [ "$relaxed" -eq 1 ]; then
      # Relaxed: bind the whole host root read-write (so /dev, /proc, /sys,
      # /run, /tmp and the network are all the host's) and then hide only
      # $HOME. bwrap still creates a user namespace and maps mika's uid.
      # --dev-bind, not --bind: --bind recursively remounts every submount
      # nodev, which makes /dev/null etc. unusable (EACCES).
      flags+=(
        --dev-bind / /
        --unshare-user
        --uid "$(id -u)"
        --gid "$(id -g)"
        # Home is deny-by-default, then the allowlist above is layered in.
        --tmpfs "$HOME"
      )
    else
      flags+=(
        # Whole system readable; devices are a FRESH minimal /dev (no
        # /dev/input, so the input group cannot snoop keystrokes).
        --ro-bind / /
        --dev /dev
        --tmpfs /dev/shm
        --dev-bind-try /dev/dri /dev/dri
        # AMD KFD interface for ROCm compute. /dev/dri alone only gives
        # rendering; HIP/rocminfo need /dev/kfd.
        --dev-bind-try /dev/kfd /dev/kfd
        --proc /proc
        # Host /tmp is rw: scratch/log files written here are visible outside
        # the box. systemd-tmpfiles cleans it after 10 days. /dev/shm stays
        # private.
        --bind /tmp /tmp
        # Keep the sandbox's mika identity even when `box` is wrapped by pasta
        # (which runs its child as userns-root). PID/IPC/UTS are unshared for
        # the same reason project mode does it: host /proc is not an oracle.
        --unshare-user
        --uid "$(id -u)"
        --gid "$(id -g)"
        --unshare-pid --unshare-ipc --unshare-uts
        # Home is deny-by-default, then the allowlist above is layered in.
        --tmpfs "$HOME"
      )
      # The host journal is otherwise readable through the ro-bind of /. Mask
      # it: the sandbox has no legitimate use for host logs.
      [ -d /var/log/journal ] && flags+=(--tmpfs /var/log/journal)
      [ -d /run/log/journal ] && flags+=(--tmpfs /run/log/journal)
    fi

    if [ "$relaxed" -eq 1 ]; then
      if [ -d "/run/user/$(id -u)" ]; then
        # D-Bus, Wayland, audio, polkit agent, SSH agent and keyring. The
        # host shell multiplexers are masked: drive them and the HOME lock
        # is meaningless (a host pane can read ~/.ssh).
        flags+=(--bind "/run/user/$(id -u)" "/run/user/$(id -u)")
        flags+=(
          --tmpfs "/run/user/$(id -u)/seance"
          --tmpfs "/run/user/$(id -u)/zmx"
        )
      fi
      flags+=(
        --unsetenv SEANCE_SOCKET_PATH
        --unsetenv ZMX_SESSION
      )
    elif [ "${BOX_GUI:-0}" -eq 1 ] && [ -d "/run/user/$(id -u)" ]; then
      # Wayland/D-Bus/audio. Also exposes keyring/SSH-agent/KWin-Scripting,
      # so this is opt-in for GUI work only.
      flags+=(--bind "/run/user/$(id -u)" "/run/user/$(id -u)")
    else
      [ -d "/run/user/$(id -u)" ] && flags+=(--tmpfs "/run/user/$(id -u)")
      flags+=(
        --unsetenv XDG_RUNTIME_DIR
        --unsetenv DBUS_SESSION_BUS_ADDRESS
        --unsetenv SSH_AUTH_SOCK
      )
    fi

    for p in "${_BOX_SYSTEM_RW[@]}"; do
      flags+=(--bind-try "$HOME/$p" "$HOME/$p")
    done
    for p in "${_BOX_SYSTEM_RO[@]}"; do
      flags+=(--ro-bind-try "$HOME/$p" "$HOME/$p")
    done
    # Build caches + toolchain state ride along too: / is read-only here,
    # so this only saves re-downloads. Re-binds of shared entries are
    # harmless (same source over same target).
    for p in "${_BOX_PROJECT_RW[@]}"; do
      flags+=(--bind-try "$HOME/$p" "$HOME/$p")
    done
    for p in "${_BOX_PROJECT_RO[@]}"; do
      flags+=(--ro-bind-try "$HOME/$p" "$HOME/$p")
    done
  else
    local tmp
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/box.XXXXXXXX") || return 1
    chmod 700 "$tmp"
    flags+=(
      # Runtime only: no host /home, no /run/user. /etc is NixOS state, not
      # user data. The network namespace is provided by pasta (host loopback
      # unreachable) unless -n/--network is given.
      --ro-bind /nix/store /nix/store
      --ro-bind /run/current-system /run/current-system
      --ro-bind /etc /etc
      --ro-bind /usr /usr
      --ro-bind /bin /bin
      --ro-bind /lib64 /lib64
      --ro-bind /sys /sys
      --ro-bind-try /nix/var/nix/profiles/default /nix/var/nix/profiles/default
      --ro-bind-try /nix/var/nix/daemon-socket /nix/var/nix/daemon-socket
      --dev /dev
      --tmpfs /dev/shm
      --proc /proc
      --bind "$tmp" /tmp
      --dir "$HOME"
      --unshare-user --disable-userns
      --uid "$(id -u)"
      --gid "$(id -g)"
      --unshare-pid --unshare-ipc --unshare-uts --hostname box
    )

    if [ "${BOX_GUI:-0}" -eq 1 ] && [ -d "/run/user/$(id -u)" ]; then
      flags+=(
        --bind "/run/user/$(id -u)" "/run/user/$(id -u)"
        --dev-bind-try /dev/dri /dev/dri
        --ro-bind-try /run/opengl-driver /run/opengl-driver
        --ro-bind-try /run/opengl-driver-32 /run/opengl-driver-32
      )
    else
      flags+=(
        --unsetenv XDG_RUNTIME_DIR
        --unsetenv DBUS_SESSION_BUS_ADDRESS
        --unsetenv SSH_AUTH_SOCK
      )
    fi

    for p in "${_BOX_PROJECT_RW[@]}"; do
      flags+=(--bind-try "$HOME/$p" "$HOME/$p")
    done
    for p in "${_BOX_PROJECT_RO[@]}"; do
      flags+=(--ro-bind-try "$HOME/$p" "$HOME/$p")
    done
  fi

  # User data shared by both modes (read-only).
  for p in "${_BOX_SHARED_RO[@]}"; do
    flags+=(--ro-bind-try "$HOME/$p" "$HOME/$p")
  done

  if [ "${BOX_SECRETS:-0}" -eq 1 ]; then
    local p
    for p in "${_BOX_SECRETS[@]}"; do
      flags+=(--ro-bind-try "$HOME/$p" "$HOME/$p")
    done
  fi

  # Extra host directories requested with -d/--dir. Applied after the HOME
  # mask/allowlists so it can override both; last one wins.
  local q
  for q in "${dir_specs[@]}"; do
    q=$(_box_dir_path "$q")
    if [ ! -d "$q" ]; then
      printf 'box: --dir %s is not a directory\n' "$q" >&2
      return 2
    fi
    # Canonicalize `..`/symlinks so the bind destination is a clean absolute
    # path (bwrap creates it inside the sandbox, where masked parents are
    # absent).
    q=$(realpath -- "$q")
    flags+=(--bind "$q" "$q")
  done

  # Workspace last, so a read-only allowlist parent cannot shadow it.
  flags+=(--bind "$PWD" "$PWD")
  flags+=(--die-with-parent --new-session --chdir "$PWD")

  # Egress-only network namespace by default: pasta supplies the tap/NAT but
  # the namespace cannot reach host loopback (no gateway mapping, no local
  # splice path). -n/--network skips pasta and keeps the host netns, which is
  # what agent-browser needs to reach the dedicated Chromium on 127.0.0.1:9222.
  # Each -p/--port punches one guest->host-loopback TCP hole through pasta;
  # everything else stays egress-only.
  local -a net=()
  local -a host_forward=() _box_ports=()
  local spec port port_list=""
  for spec in "${port_specs[@]}"; do
    IFS=, read -ra _box_ports <<< "$spec"
    for port in "${_box_ports[@]}"; do
      [ -n "$port" ] || continue
      if [[ ! "$port" =~ ^[0-9]+$ ]] ||
         (( 10#$port < 1 || 10#$port > 65535 )); then
        printf 'box: %s must be a TCP port number\n' "$port" >&2
        return 2
      fi
      port=$((10#$port))
      case ",$port_list," in
        *",$port,"*) continue ;;
      esac
      port_list="${port_list:+$port_list,}$port"
    done
  done
  # -T is loopback-only by design: it takes no listening address, and the
  # splice path preserves the guest's 127.0.0.1 destination.
  if [ -n "$port_list" ]; then
    host_forward=(-T "$port_list")
  else
    host_forward=(-T none)
  fi
  if [ "$network" -eq 0 ]; then
    net=(pasta -f --config-net --no-map-gw --no-splice --quiet \
         -t none -u none "${host_forward[@]}" -U none --)
  fi

  if [ "$mode" = project ]; then
    # The single random /tmp directory dies with the session.
    ( trap 'rm -rf -- "$tmp"' EXIT; "${net[@]}" bwrap "${flags[@]}" -- "${run_cmd[@]}" )
  else
    "${net[@]}" bwrap "${flags[@]}" -- "${run_cmd[@]}"
  fi
}
