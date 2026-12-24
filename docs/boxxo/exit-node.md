# boxxo: Tailscale exit node egressing via NordVPN

boxxo advertises itself as a [Tailscale](https://tailscale.com) exit node, but
instead of sending tailnet traffic out the home LAN it routes it through a
**NordVPN** (NordLynx/WireGuard) tunnel. The result: a tailnet peer running
`tailscale up --exit-node=boxxo` gets its internet egress from a NordVPN server,
while boxxo itself stays on the physical NIC and exit-node clients cannot see LAN
devices.

Everything here is declarative in `hosts/boxxo/default.nix` (commented in place)
and survives reboots with no manual steps. The only non-reproducible piece is
the NordVPN config file, which lives outside git under `/home/boxxo/secrets/`.

## Why wg-quick + a secret `.conf`, not the NixOS wireguard module

The NixOS `networking.wireguard` module wants the private key in the Nix store
(world-readable) and records the server/endpoint in the git repo. That's the
wrong shape here for two reasons:

- **Privacy.** The NordVPN server/endpoint topology should not be recorded in
  the public repo under the user's identity.
- **Secrets hygiene.** No secrets in git or the Nix store (the repo has no
  agenix/sops).

So the tunnel is driven by **`wg-quick`** against a single config file:

```
/home/boxxo/secrets/nordvpn/nordvpn.conf
```

- `PrivateKey` — **secret** (the only truly secret field).
- `PublicKey`, `Endpoint`, `Address` — not secret, but kept in the same file so
  the whole tunnel is one artifact.
- The file is `chmod 600`, its directories `chmod 700`.

This file is the **single source of truth** for the tunnel: back it up and the
tunnel is reproducible anywhere. A typo in it surfaces at `wg-quick up` time,
not at build time (wg-quick isn't evaluated by Nix) — the trade-off for keeping
it out of git.

## Routing: policy routing, not a default route

The `.conf` sets `Table = 100`. This is **mandatory** and the crux of the design:

- With `Table = 100`, wg-quick installs `default dev nordvpn` into routing table
  **100** only — it never touches the main table and never adds a default route
  or fwmark rules. (Verified against the wg-quick source: the `add_default` path
  is skipped entirely when `Table` is a fixed number.)
- The `wg-quick-nordvpn` service then adds one policy rule:

  ```
  ip rule add priority 100 iif tailscale0 lookup 100
  ```

  The match is on the **incoming interface**, not the source. Exit-node traffic
  arrives on `tailscale0`, so `iif tailscale0` catches exactly the relayed
  traffic and steers it into table 100 → `nordvpn`. Priority 100 sorts before
  the main-table rule (32766).

  > **Why not match on source (`from 100.64.0.0/10`)?** It looks equivalent —
  > exit traffic is sourced from tailnet peers in the CGNAT range — but it is
  > subtly wrong. boxxo's *own* tailnet address is itself inside
  > `100.64.0.0/10`, so a source rule also catches boxxo's **replies** to
  > tailnet peers and shoves them into the tunnel. That breaks any service
  > boxxo serves over Tailscale (the home page): the request arrives fine, but
  > the reply is routed out `nordvpn` instead of back down `tailscale0`, so the
  > client never sees it. `iif` keys on the interface a packet arrived on —
  > which locally generated packets don't have — so boxxo's own traffic is
  > naturally excluded.

Consequences:

- **boxxo's own traffic is untouched.** Locally generated packets carry no
  `iif`, so the rule never matches them. boxxo's LAN traffic sources
  `192.168.0.10` and egresses the physical NIC (`ip route get 1.1.1.1` on boxxo
  shows `dev wlp1s0`); its replies to tailnet peers follow Tailscale's own
  per-peer routes (table 52) back down `tailscale0`.
- **Exit-node clients can't reach the LAN.** A peer targeting e.g.
  `192.168.0.20` arrives on `tailscale0`, is pushed into table 100, which only
  holds `default dev nordvpn`, so the packet goes into the tunnel and is
  dropped — LAN isolation falls out of the routing for free.
- **Fail-closed.** If the tunnel is down, table 100 is empty and policy routing
  would fall back to the main table — but the kill-switch below drops exit
  traffic that would egress the physical NIC, so nothing leaks.

The tunnel is **IPv4-only** (`AllowedIPs = 0.0.0.0/0`, no `::/0`). IPv6 exit
traffic is dropped by the kill-switch rather than leaked via the physical NIC —
privacy-correct, and fine for the intended use (torrenting). Wire IPv6 in only if
a dual-stack Nord config is obtained.

## Firewall: NAT + kill-switch

`networking.firewall.extraCommands` (boxxo runs iptables, not nftables) builds
two dedicated, idempotently-flushed chains. The NixOS iptables firewall never
flushes `FORWARD` or `nat/POSTROUTING`, so jumping straight into them would
accumulate duplicate rules across rebuilds:

- **`nat/nordvpn-nat`** — `MASQUERADE` on `-o nordvpn`, so tunneled traffic takes
  boxxo's NordVPN source address.
- **`filter/nordvpn-fwd`** — `ACCEPT`s for exit traffic plus the **kill-switch**:
  `-i tailscale0 ! -o nordvpn -j DROP`. This drops any packet relayed in via
  `tailscale0` that would leave anywhere but the tunnel. It only matches
  *transit* packets (`FORWARD` chain), so it can't touch boxxo's own LAN access
  or Tailscale control traffic.

Each jump is de-duplicated (delete-then-add), so `POSTROUTING -j nordvpn-nat`
and `FORWARD -j nordvpn-fwd` appear exactly once no matter how many times the
firewall restarts.

## NIC tuning: UDP GRO

A NetworkManager dispatcher script
(`networking.networkmanager.dispatcherScripts`) runs
`ethtool -K <nic> rx-udp-gro-forwarding on rx-gro-list off` on every
interface-up. That silences Tailscale's "UDP GRO forwarding is suboptimally
configured" warning and improves exit-node throughput. Errors are ignored (the
offload features don't exist on every NIC) and it follows the egress NIC if it
changes. `ethtool` is invoked by absolute store path, so it need not be in the
interactive PATH — the *absence* of the Tailscale warning is the proof it
applied.

## Reboot behaviour

Fully automatic; nothing to redo after the one-time setup:

- `wg-quick-nordvpn` (`wantedBy multi-user.target`) re-creates the tunnel and
  re-adds the policy rule.
- The firewall re-applies `nordvpn-nat` / `nordvpn-fwd` (idempotently).
- The GRO dispatcher re-applies the ethtool tuning on interface-up.
- `tailscaled` restores node state from `/var/lib/tailscale/`, **including the
  `--advertise-exit-node` offer**. The NixOS tailscale module does *not* re-run
  `tailscale up` on boot — its autoconnect unit is gated on `authKeyFile`, which
  is unset here (manual auth) — so it can never clobber the manual advertisement.
  Admin-console exit-node approval persists too.
- Boot is **fail-closed**: if tailscaled comes up before the tunnel, exit traffic
  is dropped by the kill-switch instead of leaking via the NIC.

The sole dependency is that `/home/boxxo/secrets/nordvpn/nordvpn.conf` exists.

## One-time setup

1. Place the config file. Download a WireGuard config for the chosen NordVPN
   server (here: Ireland #266 / `ie266.nordvpn.com`) and edit it:
   - keep `Table = 100` (mandatory),
   - drop any `DNS` line (an exit node must not hijack boxxo's DNS),
   - `AllowedIPs = 0.0.0.0/0` only (IPv4),
   - `PersistentKeepalive = 25`.

   As the `boxxo` user:

   ```
   mkdir -p -m 700 ~/secrets/nordvpn
   # …write ~/secrets/nordvpn/nordvpn.conf…
   chmod 600 ~/secrets/nordvpn/nordvpn.conf
   ```
2. Rebuild (`nyx`), then bring the tunnel up:
   `sudo systemctl restart wg-quick-nordvpn`.
3. `sudo tailscale up --advertise-exit-node` (one-time login + advertisement).
4. Approve boxxo as an exit node in the Tailscale admin console.
5. On each client: `tailscale up --exit-node=boxxo`.

## Operations

- **NordVPN rotated the server / the tunnel died:** edit the `.conf` in place
  (keep `Table = 100`), then `sudo systemctl restart wg-quick-nordvpn` — **no
  rebuild needed**. Generate a fresh config for boxxo rather than reusing one
  from another device.
- **Avoid obfuscated servers** — they don't support WireGuard. P2P/torrenting is
  allowed on all standard servers; standard servers have no port forwarding (that
  needs NordVPN's paid "Dedicated Server" add-on), so seeding is weaker.

## Verification

After a rebuild/reboot:

```
sudo wg show                       # nordvpn up, recent handshake
ip rule show                       # 100: from all iif tailscale0 lookup 100
ip route show table 100            # default dev nordvpn scope link
sudo iptables -t nat -S POSTROUTING | grep nordvpn-nat   # exactly one jump
sudo iptables -S FORWARD | grep nordvpn-fwd              # exactly one jump
tailscale status                   # boxxo ... "offers exit node"
```

End-to-end, from a peer using `--exit-node=boxxo`:

```
curl -4 -s ifconfig.me             # NordVPN IP, not the home IP
```

Note: on boxxo itself `curl -s ifconfig.me` returns boxxo's *own* egress (real
ISP address) — that's correct, since only traffic arriving on `tailscale0`
enters the tunnel; boxxo's own packets don't. The real test is from a client.

## Known limitations

- **IPv4-only** (see above).
- **No port forwarding** on standard NordVPN servers → weaker torrent seeding.
- boxxo's egress NIC is **WiFi** (`wlp1s0`); wired Ethernet would be better for a
  headless exit/torrent node.