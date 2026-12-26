# Per-host shell entry, sourced from ~/.bashrc.
#
# Only machine-specific values belong here; the shared launchers and aliases
# live in shell/ (box, nyx, agent sessions, aliases).
NYX_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NYX_HOST=nixos

# Host policy: terminal boxes can reach the local AI services at host-loopback
# 8088 (llama-embed), 8090 (llama-vl), 8093 (llama-muse) and 8092
# (radiance-qwen4). `box -p PORT` adds more; BOX_DEFAULT_PORTS= (per invocation)
# disables the defaults.
BOX_DEFAULT_PORTS=8088,8090,8092,8093

. "$NYX_REPO/shell/box.sh"
. "$NYX_REPO/shell/nyx.sh"
. "$NYX_REPO/shell/agents.sh"
. "$NYX_REPO/shell/aliases.sh"
# boxxo: ssh + zmx-session attach to the server host (nixos-side convenience;
# useless from boxxo itself, so only this host sources it).
. "$NYX_REPO/shell/boxxo.sh"
# vpn: `vpn on` / `vpn off` — borrow boxxo as a Tailscale exit node. Only this
# host has an exit node to borrow (boxxo *is* the exit node), so only this host
# sources it.
. "$NYX_REPO/shell/vpn.sh"
