#!/run/current-system/sw/bin/bash
# Force quit (Cmd+Shift+Esc): SIGKILL the app that owns the ACTIVE window.
#
# KWin's own "Kill Window" action is interactive (pirate cursor, then click or
# Enter on the window under the cursor); this is the one-shot equivalent for
# the focused app. Called from xremap (assets/xremap/xremap.yml), so the
# shebang is absolute and PATH is set explicitly: the xremap unit's PATH has
# neither bash nor kdotool.
#
# The window->pid lookup goes through kdotool (KWin's scripting API; provided
# in modules/packages.nix). The session itself is never killed: kwin_wayland,
# plasmashell and kscreenlocker_greet are skipped even when active.
#
# SIGKILL, not SIGTERM: this is "force quit", not a polite close. No WM close
# protocol, no save prompts. See docs/keyboard.md ("Force quit").
set -euo pipefail

PATH=/run/current-system/sw/bin:/run/current-system/sw/sbin:$PATH
export PATH

win=$(kdotool getactivewindow 2>/dev/null) || exit 0
[ -n "$win" ] || exit 0

pid=$(kdotool getwindowpid "$win" 2>/dev/null) || exit 0
[ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null || exit 0

for proc in kwin_wayland plasmashell kscreenlocker_greet; do
  case " $(pidof "$proc" 2>/dev/null || true) " in
    *" $pid "*) exit 0 ;;
  esac
done

kill -KILL "$pid" 2>/dev/null || true
