#!/usr/bin/env python3
"""Generate the wsgidav Tailscale IP -> username map.

Usage:  tailscale status --json | gen_ipmap.py <settings.json> <out.json>

Reads `tailscale status --json` on stdin and the user-managed privileges file
(argv[1]), and atomically writes a {tailscale_ip: username} JSON map to
(argv[2]). This is the identity backbone for the WebDAV gate middleware:

    peer TailscaleIPs -> peer.UserID -> User[UserID].LoginName
    join with settings.json  (login -> username)
    -> { "100.93.12.85": "mika", "100.124.239.113": "goneweird", ... }

The whole chain is derivable on-box from `tailscale status --json` (peers
carry UserID; the top-level User map resolves UserID -> LoginName), so no
admin API or OAuth is involved. See
plans/boxxo-tailscale-identity-file-access.md (D2/D5).

IPs that resolve to no settings.json entry are simply absent from the map;
the gate middleware gives unknown IPs the default (public, read-only) — Q2.
Tailscale IPs are stable per device and the mesh is NAT-free, so the map
rarely changes; the systemd timer is belt-and-braces for new devices.
"""

import json
import os
import sys


def _login_of(node, user_map):
    """UserID -> LoginName for one Self/Peer node, or None."""
    uid = node.get("UserID")
    if uid is None:
        return None
    # JSON object keys are strings; Peer.UserID is a number, so normalise.
    user = user_map.get(str(uid)) or {}
    return user.get("LoginName")


def _logins_of(entry):
    """Every login name a privileges entry maps to.

    Accepts both forms so one person can have several tailnet logins (a
    primary plus a backup) that all resolve to the same user:
        "login": "someone@example.com"           (one login)
        "logins": ["a@example.com", "b@github"]  (several)
    "logins" may also be a bare string. An empty/unknown entry yields [].
    """
    entry = entry or {}
    out = []
    single = entry.get("login")
    if isinstance(single, str) and single:
        out.append(single)
    multi = entry.get("logins")
    if isinstance(multi, str):
        multi = [multi]
    if isinstance(multi, list):
        out.extend(x for x in multi if isinstance(x, str) and x)
    return list(dict.fromkeys(out))  # dedupe, keep order


def main():
    if len(sys.argv) != 3:
        print(f"usage: {sys.argv[0]} <settings.json> <out.json>", file=sys.stderr)
        return 2

    settings_path, out_path = sys.argv[1], sys.argv[2]

    try:
        ts = json.load(sys.stdin)
    except ValueError as e:
        print(f"gen_ipmap: bad tailscale status JSON on stdin: {e}", file=sys.stderr)
        return 1

    try:
        with open(settings_path) as f:
            settings = json.load(f)
    except (OSError, ValueError) as e:
        print(f"gen_ipmap: cannot read settings {settings_path}: {e}", file=sys.stderr)
        return 1

    user_map = ts.get("User") or {}

    # login -> set of Tailscale IPs belonging to that login (a login may own
    # several devices, e.g. mika's desktop *and* boxxo itself).
    login_to_ips = {}

    def add_node(node):
        if not isinstance(node, dict):
            return
        login = _login_of(node, user_map)
        if not login:
            return
        ips = login_to_ips.setdefault(login, set())
        for ip in node.get("TailscaleIPs") or []:
            ips.add(ip)

    # Include Self so local testing (curl from boxxo to its own tailscale IP)
    # resolves too; Peer covers every remote device.
    add_node(ts.get("Self"))
    for peer in (ts.get("Peer") or {}).values():
        add_node(peer)

    # Join: username -> (one or more logins) -> their IPs.
    ip_map = {}
    for username, entry in settings.items():
        for login in _logins_of(entry):
            for ip in login_to_ips.get(login, ()):
                ip_map[ip] = username

    # Atomic write (temp + os.replace) so a concurrent reader never sees a
    # half-written map. 0644: the wsgidav service (a different user) reads it.
    out_dir = os.path.dirname(out_path) or "."
    os.makedirs(out_dir, exist_ok=True)
    tmp = f"{out_path}.tmp.{os.getpid()}"
    with open(tmp, "w") as f:
        json.dump(ip_map, f, indent=2, sort_keys=True)
        f.write("\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, out_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())