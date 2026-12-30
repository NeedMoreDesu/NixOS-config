# boxxo: Tailscale-identity file access (WebDAV), per-user directory visibility

Status: **code complete — all slices landed; folding into `docs/` now**
(decisions locked 2026-12-30; see "Decision log" below). Slice 4 finished the
job: the dedicated `sftp` account and anonymous FTP are torn down (WebDAV is
now the only network file protocol, Q3 resolved, `9b01963`), and an append-only
audit log records every mutation with the client's IP *and* tailnet login
(D9–D11, `02b1a76`). The durable behaviour is being moved into
`docs/boxxo/storage.md`; this file is then deleted. Do not treat it as
documentation.

## Decision log (2026-12-30, user answered Q1–Q6)

- **Q1/Q4 — privileges file:** a **live, user-managed** `/home/boxxo/user_privileges/settings.json`
  on boxxo. **Not** in the flake, **not** git-tracked by nixos_config; the user
  maintains/backups it. Adding a user = editing that file, **no `nyx` rebuild**.
  The flake only provides the service that reads it.
- **Q2 — unknown IP:** falls through to the **public** folder (same as today's
  anonymous FTP). No per-account entry needed for public-only users. (Tailnet
  lock makes the network itself the trust boundary.)
- **Q3 — SFTP/FTP (RESOLVED 2026-12-30):** torn down. The dedicated `sftp`
  account, the sshd `Match User sftp` block and `services.vsftpd` are all gone
  (`9b01963`); WebDAV is the only network file protocol. `boxxo@boxxo` stock
  SFTP (serves boxxo's home) remains. Anonymous-guest behaviour is preserved by
  the gate's `world_writable` + `default_folders` logic.
- **Q5 — undo root:** DONE first (own commit). `/data` is now `boxxo:users 0755`
  (was `root:root 0755`); the `safely_chroot`-dependent SFTP `ChrootDirectory`
  jail is removed (it was security theatre — the `sftp` account shares boxxo's
  key, so a leaked key gets a shell over :22 anyway). SFTP reverts to stock
  (`allowSFTP` default true). The `sftp` account is kept, vestigial.
- **Q6 — URL:** `http://boxxo.minuet-liberty.ts.net:<port>/data/` — serve the
  share under a `/data/` **path**, not the server root (no root index). Port not
  fixed by the user; defaulting to **8080** (nginx already owns :80 for the home
  page). If you want it on :80 behind nginx instead, say so — that reintroduces
  WebDAV-through-reverse-proxy and is a different build.

## Background: where this comes from

The repo just shipped (commit `2245d53`) a single shared jailed `sftp` account
(`ChrootDirectory /data`, `ForceCommand internal-sftp`) plus anonymous FTP for
`/data/public`. That works for **one** trusted identity (you). The next step is
**multi-user**: several people on the tailnet, each seeing only their own
directory (and the shared `public`), with identity coming from Tailscale
instead of a second credential.

Verified on boxxo (`tailscale status --json`, tailscale 1.106.5):

- The tailnet has **two accounts**:
  - `1497534015037268` = `desudesudesu1919@gmail.com` ("Oh hai") — owns `boxxo`
    (`100.119.169.91`) and `nixos` (`100.93.12.85`).
  - `7306837925926263` = `dev.gone.weird@gmail.com` ("dev goneweird") — owns a
    shared device `100.124.239.113` (`ShareeNode: true`).
- Every peer entry carries **`UserID`**, and there is a top-level **`User`** map
  resolving `UserID → {LoginName, DisplayName}`. So the chain
  **`client IP → UserID → LoginName` is fully derivable on-box**, no admin API.
  This is the identity backbone.
- Tailscale IPs are **stable per device** and the mesh is NAT-free, so a file
  server genuinely sees each peer's real `100.x` source address.

Verified against pinned nixpkgs (`81aaf405`, nixos-unstable @ 27.05):

- **`python3Packages.wsgidav` = 4.4.1** exists in nixpkgs. wsgidav is a mature
  WebDAV server (repo `github.com/mar10/wsgidav`).
- **No NixOS module** for wsgidav (`nixos/modules/**/wsgidav.nix` → 404). The
  systemd unit, config, and firewall are hand-rolled.
- wsgidav config is YAML (`sample_wsgidav.yaml`): `middleware_stack`,
  `provider_mapping`, `http_authenticator.trusted_auth_header`, etc.
- **`http_authenticator.py`**: `HTTPAuthenticator` is middleware; with
  `trusted_auth_header` set, a request carrying that header is adopted as the
  authenticated username (`environ["wsgidav.auth.user_name"] = header value`)
  with **no password challenge**. This is the identity injection hook.
- Middleware are pluggable (`middleware_stack` lists classes by import path),
  each `__call__(environ, start_response)` — a custom gate middleware can read
  `environ["REMOTE_ADDR"]` / `PATH_INFO` and 403 before the request reaches the
  filesystem provider.

## Problem / goal

Serve `/data` over **WebDAV** so it opens as a real folder in Dolphin
(`webdav://…`) *and* as a browsable/downloadable page in a browser, where
**access is decided by the client's Tailscale identity**: each user sees only
the directories they're privileged for, read or read/write. Privileges are
curated in one place. No per-user passwords, no SSH keys — the tailnet *is* the
account system.

## Decisions made (with rationale)

- **D1 — Protocol: WebDAV, not plain HTTP.** Plain HTTP is browser-only
  (GET → HTML listing, download-oriented); it does not open as a writable
  Dolphin folder. WebDAV is HTTP + the extra verbs (PROPFIND/PUT/DELETE/MKCOL/
  MOVE), and KIO/Dolphin has a native `webdav://` slave → real filesystem view.
  Same server/URL/port serves both faces: browser gets the HTML/download view,
  Dolphin gets the folder. (Note: Firefox cannot open a `webdav://` scheme and
  dropped `ftp://` in v91 — the browser face is the `http://` GET view, the
  folder face is Dolphin's `webdav://`.)
- **D2 — Identity source: Tailscale peer IP → UserID → LoginName**, derived
  on-box from `tailscale status --json`. No admin API, no OAuth.
- **D3 — Identity/ACL enforcement: a custom wsgidav middleware** (not nginx,
  not per-user servers). One service; wsgidav keeps all WebDAV protocol
  correctness; the middleware is a pure gate (~60 lines, no WebDAV parsing —
  it checks path-prefix + request method only). The alternative (nginx
  generated-config in front of stock wsgidav) was rejected because WebDAV
  through a reverse proxy has a class of subtle bugs (PROPFIND bodies, `Depth`
  headers, 207 responses, large PUT buffering) that keeping everything inside
  wsgidav avoids entirely.
- **D4 — wsgidav binds tailscale0 directly** (firewalled to tailscale0 only),
  no reverse proxy in front. Tailscale is a mesh (no NAT), so cheroot sees the
  real source IP. This also removes any "trusted header spoofing" surface —
  there is no header to spoof; the middleware reads the socket peer address.
- **D5 — Privileges live in a user-managed file** `/home/boxxo/user_privileges/settings.json`
  on boxxo (Q1/Q4). **Not** in the flake. A generator joins it with live
  `tailscale status` and renders a runtime map under `/run` that the middleware
  reads. Editing it needs no rebuild; the user owns backups.
- **D6 — Relationship to the SFTP/FTP:** **additive**, not a replacement (Q3).
  Anonymous FTP for `public` keeps working. The SFTP jail is **gone** (Q5:
  undoing root forced it out); SFTP is stock again. WebDAV is added alongside.
- **D7 — `public/inbox` is a world-writable drop box** (2026-12-30, user
  feedback after the slice-3 live test). `public` stays read-only for
  everyone, but the `inbox` subdir (the 300 GiB loopback mount, already
  `0777` on the filesystem for FTP guests) becomes read-write for *everyone*
  — identified users and unknown devices alike. Implemented as a
  `world_writable` prefix list in the gate config (checked before the
  per-user folders), not per-user `settings.json` entries, so it propagates
  with `nyx` and needs no privileges edit. The gate's path→right lookup is
  now a longest-segment-prefix match, so a nested rule refines its parent.
- **D8 — A user may have several tailnet logins** (2026-12-30). settings.json
  entries accept `"logins": ["a@x", "b@y"]` (a list, or a bare string) in
  addition to `"login": "a@x"`, so a backup login resolves to the same person
  instead of falling through to the guest default. mika's seed lists both
  `desudesudesu1919@gmail.com` and the `NeedMoreDesu@github` backup. Only
  gen_ipmap.py reads these fields; the gate reads `folders` only. Ordering
  matters: rebuild (nyx) before switching the live file to the `logins` form,
  or the old generator (which reads only `login`) briefly drops the user.
- **D9 — the audit log is its own module** (`webdav_audit.py`), separate from
  the security-critical gate: the gate decides *what*/*when* to log (mutations
  and denied writes; a PUT bracketed by start/finish; reads never logged —
  "don't log that the user saw something"), the module owns the on-disk format,
  timestamp and best-effort I/O.
- **D10 — the ip-map records EVERY tailnet peer as `{ip: {user, login}}`**, not
  just the logins present in settings.json, so the audit log can attribute a
  request from an unknown peer that drops a file in the shared inbox and then
  leaves the tailnet (hit-and-run defence). `user` is null for logins with no
  settings.json entry; the gate treats those IPs as guests (Q2). The gate parses
  both this object form and the legacy `{ip: username}` string form, so an old
  map on disk still resolves during the transition.
- **D11 — logging is best-effort and never fatal:** a failed audit write logs a
  warning to journald (`wsgidav.webdav_audit`) and the request proceeds; the
  log dir is seeded boxxo:users at activation and also created lazily as a
  safety net. The finish record is emitted from a wrapper around the response
  iterator (wsgidav's `RequestServer.__call__` is a generator, so
  `start_response` only fires during iteration), and the status for a mutation
  wsgidav rejects itself (a `DAVError`) is recovered from the exception.

## Chosen design

```
                         tailscale0 (WireGuard, NAT-free mesh)
   peer 100.x.y.z  ──────────────►  boxxo:8080  (firewalled to tailscale0 only)
                                          │
                                          ▼
                              ┌───────────────────────┐
                              │  wsgidav (cheroot)     │  serves /data as WebDAV root
                              │  middleware_stack:     │
                              │   Cors                 │
                              │   ErrorPrinter         │
                              │   TailscaleIdentity ◄──┼── NEW: the gate (D3)
                              │   WsgiDavDirBrowser    │
                              │   RequestResolver      │
                              └───────────┬───────────┘
                                          │ reads
                 ┌────────────────────────┼─────────────────────────┐
                 ▼                        ▼                         ▼
        /run/.../ip-map.json     hosts/boxxo/user_privileges.json   /data (root:root 0755)
        IP → username            user → {login, dirs:{name:ro|rw}}  the actual files
        (generated, see below)   (git = source of truth)
                 ▲
                 │ generated by a systemd oneshot/timer from:
        tailscale status --json  (peers: IP→UserID; User: UserID→LoginName)
```

### The gate middleware (`TailscaleIdentity`)

Placed in `middleware_stack` where `HTTPAuthenticator` would go. Per request:

1. `ip = environ["REMOTE_ADDR"]` — the client's Tailscale IP (mesh, no NAT).
2. `username = ip_map[ip]` (from the generated map). Unknown IP → the **default**
   privileges (Q2): `/data/public` read-only — same as today's anonymous FTP.
   No 403 for tailnet members; the tailnet (with tailnet lock) is the trust
   boundary.
3. `path = environ["PATH_INFO"]`, normalized (collapse `//`, reject `..`
   segments — defense in depth; wsgidav's fs provider already confines to the
   root, but the gate must not be the weak link).
4. Resolve the most specific folder rule covering the path (longest
   segment-prefix match — a nested key like `public/inbox` refines `public`).
   A path under a **world-writable** prefix (`world_writable`, default
   `public/inbox`) is read-write for everyone, unknown devices included (D7),
   and wins over folder rights. Otherwise look up the user's folder right:
   - no rule matches → **403** (user has no privilege for that dir).
   - `ro` and method is a write verb (`PUT`, `DELETE`, `MKCOL`, `MOVE`, `COPY`,
     `LOCK`, `UNLOCK`) → **403**.
   - else → allow: set `environ["wsgidav.auth.user_name"] = username` (for
     logging) and `return self.next_app(environ, start_response)`.
   `MOVE`/`COPY` resolve `HTTP_DESTINATION` the same way, so a file can never
   be moved into a dir the user cannot write to.

Read verbs allowed on `ro`: `GET`, `HEAD`, `OPTIONS`, `PROPFIND` (browsing/
reading must work on read-only shares). Write verbs denied.

### Identity map generation

A systemd oneshot (+ a `systemd.timer` every ~5 min, and `ExecStartPre` on the
wsgidav service so it's fresh at boot) runs a small script:

```
tailscale status --json
  → for each peer: TailscaleIPs → UserID ; User map: UserID → LoginName
  → join with user_privileges.json (login → username)
  → emit { "100.93.12.85": "mika", "100.124.239.113": "goneweird", ... }
```

Output to a `/run` path (tmpfs, regenerated) — **not** git, because it's
derived runtime state. The middleware reads it per request (or caches with a
short TTL). Tailscale IPs are stable, so the map rarely changes; the timer is
belt-and-braces for newly-appeared devices.

### Privileges file (user-managed, NOT in the flake) — `/home/boxxo/user_privileges/settings.json`

Keyed by a short username; `login` is the Tailscale join key (the `LoginName`
from `tailscale status --json`'s `User` map). `folders` maps a top-level dir
under `/data` to `ro`/`rw`. Anyone whose IP resolves to no entry here gets the
implicit default (`public` ro) — Q2.

```json
{
  "mika":      { "login": "desudesudesu1919@gmail.com",
                 "folders": { "mika": "rw", "public": "ro" } },
  "goneweird": { "login": "dev.gone.weird@gmail.com",
                 "folders": { "goneweird": "rw", "public": "ro" } }
}
```

The user owns this file (edits + backups). The flake may ship a **seed**
(via an activation script that creates it only if absent) so a fresh boxxo has
a sane starting point, but never overwrites an existing one.

### NixOS wiring (`hosts/boxxo/default.nix`)

- `environment.etc."wsgidav/config.yaml"` (or a store path) — the wsgidav YAML.
- A small Python package (or `pkgs.writeShellScript`/`python` module) providing
  the `TailscaleIdentity` middleware + the map generator, built with
  `python3Packages.buildPythonPackage` or just added to `PYTHONPATH`.
- `systemd.services.wsgidav` — runs `wsgidav` (the packaged console script) with
  the config; `wantedBy multi-user.target`; hardening (`ProtectSystem=strict`,
  `ReadOnlyPaths=/`, `ReadWritePaths=/run/...`, `PrivateTmp=yes`).
- `systemd.services.wsgidav-ipmap` (+ `.timer`) — the map generator.
- `networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ <port> ];`
  — WebDAV on tailscale0 only (same posture as FTP: never on the LAN).
- `/data` layout: `data-layout` already creates `public` + `mika`; add
  `goneweird` (and any future per-user dir) owned appropriately, or let the
  first write create it (decide in Q5).

### Client side (per user, manual, documented)

- **Dolphin / KDE**: add a placement → `webdav://boxxo.minuet-liberty.ts.net:<port>/`
  (or `webdav://100.119.169.91:<port>/`). Opens as a folder; the server shows
  only the dirs that user is privileged for.
- **Browser**: `http://boxxo.minuet-liberty.ts.net:<port>/` → HTML listing
  (wsgidav's dir_browser) of what they can read; download works.
- **davfs2 mount** (optional, NFS-like local folder): `mount -t davfs`.

## Files (expected)

- `hosts/boxxo/default.nix` — wsgidav service + config, ip-map generator
  service/timer, firewall, `/data` layout additions.
- `hosts/boxxo/user_privileges.json` — new, git-tracked privileges (source of truth).
- Possibly `hosts/boxxo/files/wsgidav/` (middleware module, generator script,
  config template) if it grows beyond a few lines — keep boxxo self-contained
  per `docs/hosts.md`.
- On landing: update `docs/boxxo/storage.md` (the sharing section), note in
  `docs/hosts.md` boxxo section; update `short_summary.md` docs table.

## Open questions (do NOT implement until answered)

1. **Q1 — Per-user directory layout.** Confirm the shape: `/data/<username>`
   private rw per user + `/data/public` shared ro (with `inbox` rw as today)?
   And does `goneweird` get `/data/goneweird`? Who creates these dirs
   (a root oneshot like `data-layout`, vs. first-write)?
2. **Q2 — Unknown-IP policy.** Hard 403 for any IP not in the map (strictest),
   or a read-only `guest` fallback to `/data/public` for anyone on the tailnet?
3. **Q3 — Fate of SFTP + FTP.** Keep both alongside WebDAV (additive, D6), or
   is WebDAV meant to *replace* the jailed `sftp` account and/or anonymous FTP
   eventually? (Affects whether we tear anything down now.)
4. **Q4 — Privileges location.** Git-tracked `user_privileges.json` rendered to
   `/run` (D5, recommended) — or do you want to hand-edit a live
   `~/user_privileges/settings.json` on boxxo (non-reproducible, needs backup
   like `nordvpn.conf`)?
5. **Q5 — `/data` top-level write policy.** `/data` is `root:root 0755` (the
   SFTP jail). New per-user top-level dirs must be created by a root service
   (or the SFTP jail ownership story changes). Confirm the root-oneshot approach
   and whether `goneweird`'s dir should be `boxxo:users` 0775 (group-writable)
   like `mika`/`public`.
6. **Q6 — Port + hostname.** Pick the port (e.g. 8080) and confirm clients use
   the MagicDNS name `boxxo.minuet-liberty.ts.net` vs. the raw tailscale IP.
7. **Q7 — Per-device "full rw" (RESOLVED 2026-12-30).** User clarified: mika
   (the owner) gets `public: rw` — the owner/admin may write `public` too,
   while everyone else (goneweird, guests) stays `public: ro` + inbox rw.
   Not a per-device override; identity stays per-login. Applied by editing the
   live settings.json (mika folders `{mika: rw, public: rw}`); the seed now
   reflects it. See also D8 (multiple logins per user).

## Implementation checklist (sliced; each slice = its own commit)

Slice 0 — decisions:
- [x] Answer Q1–Q6 (2026-12-30, see Decision log).
- [x] **Undo root** (Q5): `/data` → `boxxo:users 0755`, SFTP jail removed,
      SFTP back to stock. (Committed separately — this is the first slice.)

Slice 1 — identity backbone (no exposure yet, safe):  **DONE in code (aabcd96)**
- [x] Seed the privileges file. NOTE: the original "Add
      `hosts/boxxo/user_privileges.json` (git)" item is **superseded by the
      Q1/Q4 decision** — the file is user-managed and NOT git-tracked. The
      flake ships only a SEED via the `wsgidav-privileges-seed` activation
      script, written only when absent (mika + goneweird), never overwritten.
- [x] Write the ip-map generator (`hosts/boxxo/files/wsgidav/gen_ipmap.py`);
      wire `systemd.services.wsgidav-ipmap` (+ `.timer`, after tailscaled).
      Emits `IP → username` to `/run/wsgidav/ip-map.json` (0644). Logic verified
      against a structural sample of the real topology: boxxo's own + nixos →
      mika, goneweird's device → goneweird, an unlisted peer is dropped (→
      public default), error paths exit clean with no temp-file leftovers.
- [ ] `nyx`; confirm the generated map on boxxo matches the two accounts
      (**user step** — needs the live `tailscale status --json`):
      `cat /run/wsgidav/ip-map.json` and
      `tailscale status --json | jq '.User, (.Peer|to_entries|map({(.value.TailscaleIPs[0]): .value.UserID}))'`.

Slice 2 — wsgidav service (localhost-only first):  **DONE in code (b5de7fd)**
- [x] Package the `TailscaleIdentity` middleware + config template
      (`hosts/boxxo/files/wsgidav/tailscale_identity.py` + `wsgidav.yaml`).
      The module imports nothing from wsgidav; wsgidav resolves the stack entry
      with a plain `importlib` import and the nixpkgs python wrapper only
      *appends* site-packages (never sets PYTHONHOME/PYTHONPATH;
      PYTHONNOUSERSITE only affects the user site), so exporting the module in
      a store dir on `PYTHONPATH` makes it importable. Confirmed against the
      real built binary, not just in theory.
- [x] Add `systemd.services.wsgidav` bound to **127.0.0.1:8080** (not exposed
      yet), gate placed in `middleware_stack` before `RequestResolver`. There
      is **no HTTPAuthenticator** — the gate *is* the authenticator; it sets
      `wsgidav.auth.user_name` on every request (real username, or `""` for an
      unknown device, matching `http_authenticator`'s convention) so the access
      log attributes even denied attempts. `follow_symlinks: false`.
- [ ] `nyx`; `curl -s http://127.0.0.1:8080/data/` from boxxo → serves, and the
      gate 403s an unmapped IP while a mapped one is allowed. **user step**;
      verified locally instead: 21/21 standalone unit cases **plus** end-to-end
      curl against the built wsgidav binary + real config — allow 200/201,
      ro-write / cross-user / traversal 403, root PROPFIND 207 vs MKCOL 403,
      MOVE own→own 201 vs →ro/→other-user 403, no stolen files landed, and the
      access log attributing every request (incl. the 403s) to the user.

Slice 3 — expose on tailscale0 + firewall:
- [x] Bind tailscale0 (or 0.0.0.0 + firewall to tailscale0 only); open the port
      on `tailscale0` in the firewall. **(18886db — took the `0.0.0.0` +
      firewall route, matching how FTP's 21 is exposed: wsgidav binds all
      interfaces and `networking.firewall.interfaces."tailscale0"` opens 8080
      and nothing else. `NoNewPrivileges`+`PrivateTmp` added; `ProtectSystem`
      deferred until after the live test.)**
- [x] From the desktop over tailscale: Dolphin `webdav://…` opens as a folder;
      mika sees `mika`+`public`, not `goneweird`; browser `http://…` shows the
      read-only HTML view. **(Live-tested 2026-12-30: mika's group visible on
      the nixos machine; 403 on the devgoneweird phone.)**
- [x] Verify write enforcement: `ro` dir rejects PUT/DELETE; `rw` dir allows.
      **(e2e: PUT public → 403, PUT mika → 201, PUT inbox → 201; 30/30 unit.)**

Slice 4 — polish + docs:
- [x] Hardening: kept at `NoNewPrivileges` + `PrivateTmp` — hardening must not
      be the thing that breaks the service, and the 403 gate (not the sandbox)
      is the boundary, so `ProtectSystem=strict` is deferred indefinitely.
      Restart-on-change: out of scope (the lazy 2 s TTL re-read covers it).
- [x] Log attribution: append-only audit log (`webdav_audit.py` + gate hooks) —
      every mutation and denied write stamped with the client's IP *and*
      tailnet login, PUT bracketed by start/finish, reads never logged
      (D9–D11, `02b1a76`).
- [ ] Update `docs/boxxo/storage.md` + `docs/hosts.md`; update
      `short_summary.md` docs table. **(next commit)**
- [x] Resolve Q3: dedicated `sftp` account + FTP torn down (`9b01963`);
      WebDAV is the only network file protocol.
- [ ] Delete this plan; commit. **(with the docs commit)**

## Testing / procedure

- `tailscale status --json | jq` → confirm IP→UserID→LoginName for both accounts.
- Generator output: `cat /run/.../ip-map.json` → `{"100.93.12.85":"mika", ...}`.
- `systemctl status wsgidav wsgidav-ipmap` → active.
- From desktop (over tailscale):
  - `webdav://boxxo.minuet-liberty.ts.net:<port>/` in Dolphin → folder; only
    privileged dirs visible; drag-drop upload into an `rw` dir works; `ro` dir
    rejects writes.
  - `http://…:<port>/` in Firefox → HTML listing of readable dirs; download works.
- Negative tests: a device **not** in the map gets 403; a mapped user hitting
  another user's dir gets 403; `..` traversal is confined.
- Reboot boxxo → map regenerates, wsgidav comes up, access still correct.

## Rollback

- Disable `services.wsgidav` + the ip-map timer; remove the firewall port. No
  persistent state beyond the generated `/run` map (tmpfs, gone on reboot) and
  `user_privileges.json` (git — revert the commit). `/data` contents untouched.
- Nothing here touches the SFTP jail, FTP, or the desktop host (until/unless
  Q3 chooses teardown).