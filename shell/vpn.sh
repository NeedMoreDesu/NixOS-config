# vpn: route this machine's internet through the boxxo exit node, and back.
#
# nixos-only, and sourced from hosts/nixos/bashrc.sh alone: boxxo is the only
# exit node in the tailnet, and boxxo itself has nothing to route.
#
#   vpn             tailnet status (no sudo: tailscaled's socket is 0666 on
#                   Linux — PlatformUsesPeerCreds — so any local user may read
#                   it; only the network-changing commands need root)
#   vpn on          route all non-tailnet traffic through boxxo, LAN kept
#   vpn on NODE     same, through a different exit node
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
      sudo tailscale up --exit-node="${2:-boxxo}" --exit-node-allow-lan-access
      ;;
    off)
      sudo tailscale up --exit-node=
      ;;
    status)
      tailscale status
      ;;
    *)
      printf 'usage: vpn [on [node] | off | status]\n' >&2
      return 2
      ;;
  esac
}