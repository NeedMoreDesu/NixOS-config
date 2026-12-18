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