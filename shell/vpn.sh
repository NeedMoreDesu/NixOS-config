# vpn: route this machine's internet through the boxxo exit node, and back.
#
# nixos-only, and sourced from hosts/nixos/bashrc.sh alone: boxxo is the only
# exit node in the tailnet, and boxxo itself has nothing to route.
#
#   vpn             exit-node state, then the peer table
#   vpn on [NODE]   route all non-tailnet traffic through NODE (default
#                   boxxo), local network kept
#   vpn off         stop using an exit node
#
# `up` rather than `set`: both edit the same preferences, but `up` also works
# when tailscaled is not connected yet, so it is the one that cannot fail for
# a stale-state reason. The choice persists in /var/lib/tailscale/ across
# reboots and rebuilds — nothing in the Nix config resets it (hosts/nixos/
# default.nix sets no authKeyFile and no extraUpFlags, so there is no
# declarative preference to fight over).
#
# --exit-node-allow-lan-access keeps the local network reachable (printer,
# NAS, 192.168.0.x) while the exit node is up; without it Tailscale pushes
# *all* non-tailnet traffic into the tunnel and the LAN goes dark. It does
# NOT cover DNS: with an exit node in use the exit node is the resolver for
# every domain, so lookups go desktop -> boxxo -> NordVPN, and a nameserver
# that only exists on the LAN stops resolving until it is marked "Use with
# exit node" in the admin console.
vpn() {
  case "${1:-status}" in
    on)
      sudo tailscale up --exit-node="${2:-boxxo}" --exit-node-allow-lan-access=true
      ;;
    off)
      sudo tailscale up --exit-node="" --exit-node-allow-lan-access=false
      ;;
    status)
      _vpn_status
      ;;
    *)
      printf 'usage: vpn [on [node] | off | status]\n' >&2
      return 2
      ;;
  esac
}

# `tailscale status` is not enough to answer "am I on an exit node?": its
# Status column only marks peers that *offer* one ("offers exit node"), never
# which node this machine has *selected*. The selection lives in the daemon's
# preferences (ExitNodeID / ExitNodeAllowLANAccess), so read those, resolve the
# opaque stable ID to a machine name from the peer table, and print that as the
# first line — then the peer table for everything else.
#
# Read-only, so no sudo: tailscaled's socket is 0666 on Linux (it uses peer
# creds), which is why `tailscale status` works for a normal user at all. If
# the prefs read ever does get denied, the message says what to retry.
_vpn_status() {
  local prefs exit_id lan name
  if ! prefs=$(tailscale debug prefs 2>/dev/null); then
    printf 'vpn: cannot read tailscale prefs — is tailscaled running? (try: sudo tailscale debug prefs)\n' >&2
    return 1
  fi

  exit_id=$(jq -r '.ExitNodeID // empty' <<<"$prefs")
  if [[ -z $exit_id ]]; then
    printf 'vpn: no exit node — internet goes direct\n'
  else
    lan=$(jq -r '.ExitNodeAllowLANAccess' <<<"$prefs")
    # MagicDNS names carry a trailing dot; drop it for display. An unresolved
    # ID (peer not in the table) still prints, just as the raw ID.
    name=$(tailscale status --json 2>/dev/null |
      jq -r --arg id "$exit_id" '.Peer[] | select(.ID == $id) | .DNSName' |
      head -1)
    name=${name%.} # MagicDNS FQDNs carry a trailing dot
    printf 'vpn: exit node %s (lan access: %s)\n' "${name:-$exit_id}" "$lan"
  fi

  tailscale status
}
