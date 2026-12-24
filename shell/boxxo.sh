# boxxo: ssh into the boxxo server and attach/start its zmx session, named
# after this terminal's own zmx session ($ZMX_SESSION) so the two line up.
# zmx's `attach` creates the session if it doesn't exist yet, so there is
# nothing to set up on the boxxo side ahead of time.
#
# Outside a zmx session there is no name to match, so this degrades to a plain
# ssh. The `boxxo` ssh alias (host/user/key) lives in ~/.ssh/config, not here.
boxxo() {
  if [ -n "${ZMX_SESSION:-}" ]; then
    command ssh -t boxxo "zmx attach $(printf '%q' "$ZMX_SESSION")"
  else
    command ssh boxxo
  fi
}

# nyxboxxo: one-shot deploy of this checkout to boxxo — push the config repo
# to origin, then pull + rebuild on boxxo (`nyx -p`) and drop back here. Any
# extra args pass straight to nyx: -r (reboot after the switch), -u (bump
# flake inputs first), -l (end the graphical session instead of rebooting),
# -k (restart plasma).
#
# A plain `ssh boxxo "nyx ..."` would not work: boxxo's non-interactive shell
# never sources ~/.bashrc (only login/interactive shells do, bridged by
# ~/.bash_profile), so `nyx` is undefined there — the remote command sources
# the per-host shell entry itself to define it. The trailing path is boxxo's
# own checkout; the push uses this machine's repo ($NYX_REPO).
nyxboxxo() {
  local remote=". \$HOME/nixos_config/hosts/boxxo/bashrc.sh && nyx -p"
  if (( $# )); then remote+=" $(printf '%q ' "$@")"; fi
  git -C "${NYX_REPO:-.}" push && ssh -t boxxo "$remote"
}