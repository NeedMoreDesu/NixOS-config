# boxxo — WebDAV web interface (modern, permission-aware listing)

**Status:** in progress — 2026-12-30

> Transient work state. When the design lands, fold the durable behaviour into
> `docs/boxxo/storage.md` (the "How it's shared" / web-interface sections) and
> delete this file. Decision log and slices live here only until then.

## Background

`/data` is served over WebDAV by wsgidav 4.4.1 with the `TailscaleIdentity`
gate as the security boundary (see `docs/boxxo/storage.md`, plan
`boxxo-tailscale-identity-file-access.md`, now retired). Browsing
`http://boxxo…:8080/data/` in a browser (or Dolphin's web view) falls through
to wsgidav's built-in `WsgiDavDirBrowser`, which renders a bare HTML table.

It works, but it is 2009-vintage and leaks information. Verified against the
pinned nixpkgs `81aaf405385a4a2b475fa9983647adf5e057f87b` (wsgidav **4.4.1**,
source read at `/tmp/wsgidav-src/wsgidav-4.4.1`):

- `dir_browser/htdocs/template.html` has **no `<meta viewport>`** and a fixed
  four-column table → unusable on a phone (small text, no reflow when zoomed).
- `wsgidav/default_conf.py:109-110` — `response_trailer: True` and
  `show_user: True` are **on by default**. So every page footer prints
  `WsgiDAV/4.4.1 - <GMT time>` (the exact server version — an attacker's
  reconnaissance gift) and an `Authenticated user: "mika", realm: "None",
  access: read-write.` line. `template.html` also emits
  `<meta name="generator" content="WsgiDAV/{{ version }}">` and puts
  `WsgiDAV` in `<title>`.
  - **"realm"** is an `HTTPAuthenticator` concept (a named Basic/Digest auth
    domain for a subpath — `http_authenticator.py:35`). We deliberately run no
    `HTTPAuthenticator` (the gate *is* the authenticator), so
    `wsgidav.auth.realm` is never set and the field is always the string
    `"None"` — pure noise.
  - **"access: read-write"** is the *provider-level* `readonly` flag
    (`_dir_browser.py:181`: `environ["wsgidav.provider"].is_readonly()`), not
    the per-folder right the gate computed — so a guest is also told
    "read-write". Actively misleading.
- `util.py:808` `byte_number_string` is called by `_dir_browser.py` **without**
  `partition=True`, so it never emits a K/M/G suffix — sizes render as raw
  `2,097,152 Bytes`.
- `util.py:321` `get_rfc1123_time` is hardcoded `usegmt=True` → every timestamp
  is GMT, confusing for a human browser.
- The listing is **not filtered**: a guest browsing `/data/` sees `mika/` and
  `goneweird/` even though entering them 403s ("option A: the 403 is the
  boundary"). That leaks the *existence* of other users' folders and is
  user-hostile.
- There is a `Type` column that says nothing a colour + trailing `/` wouldn't.

## Problem

Give the browser view a modern, mobile-friendly, dark-by-default look **without**
weakening the security model, **without** a JS-heavy stack in core utils, and
**without** leaking server version or misleading auth text. While there, stop
showing folders the viewer cannot enter.

## Survey of existing tools (why we build, not adopt)

Checked the awesome-selfhosted list + each candidate's own docs (fetched, not
recalled). The deciding constraint: **identity comes from the client's source
IP** (the gate maps `REMOTE_ADDR` → tailnet `UserID` → login → folder rights,
live from `tailscale status --json`).

| Candidate | Verdict |
| --- | --- |
| **dufs** (Rust, WebDAV+UI) | ❌ auth is `user:pass@/dir` Basic/Digest — no source-IP identity |
| **Filestash** (UI *proxy*) | ❌ a proxy masks the client IP → gate sees Filestash's address → everyone becomes a guest. Breaks identity. AGPL + Docker |
| **copyparty** (single-file Python) | ⚠️ closest: `--ipu=<CIDR>=<user>` autologin-by-IP exists, but it is a *static* startup map that never consults `tailscale status`; would need a sidecar re-rendering CIDR flags on every tailnet change, replaces our tested stack, and flattens IP→UserID→LoginName into IP→account |
| **SeaweedFS / Nextcloud / ownCloud** | ❌ own storage model + DB, heavy overkill |
| **webdc / filebox** (JS clients) | ⚠️ direct-connect (identity survives) but JS-heavy SPAs, mostly unmaintained |

**Conclusion:** no package preserves the identity gate. Every proxy hides the
client IP; every full server brings its own account auth. The surgical path is
to keep wsgidav + the gate and replace only the *rendering*. (Per the user:
existing tools are useful as **UI inspiration**, not as replacements.)

## Chosen design

Replace `wsgidav.dir_browser.WsgiDavDirBrowser` in `middleware_stack` with a
small **`listing`** middleware (sibling module, ships in the same `mwDir`),
placed in dir_browser's exact position. Execution order is unchanged
(`wsgidav_app.py:232-297`: first-in-list is outermost), so the gate still runs
*before* the listing — the listing can reuse the gate's resolved identity.

1. **Single source of truth for access.** Extract the gate's `_resolve` body
   into a module-level `resolve_permission(world_writable, folders, segments)`
   in `tailscale_identity.py`; the gate's method delegates to it (behaviour
   identical, re-run the unit suite to prove it). The listing imports the same
   function — the listing can never disagree with the 403 boundary.
2. **Identity hand-off.** The gate already computes `username`/`login`/`who`/
   `folders` per request; it stashes them in `environ["tailscale.identity"]`
   (one additive line). The listing reads it — no duplicated cache, no
   duplicated ip→user→folders logic. If absent (misordered stack — shouldn't
   happen, the gate always runs first) the listing falls back to the guest view
   (public only) rather than leaking; the 403 boundary is unaffected either way.
3. **Permission-aware listing.** For each child, `resolve_permission` decides
   readable/not; unreadable children (other users' dirs, `lost+found`,
   `inbox.img`) are dropped from the HTML. The **403 stays the boundary** —
   this only stops *showing* what would be refused (and quietly stops leaking
   that those folders exist). Refines "option A": listings are now filtered,
   enforcement is unchanged.
4. **Self-contained page.** The middleware renders HTML in Python with the
   CSS + a few lines of JS **inlined** (no asset routing, no extra provider, no
   favicon request — an inline data-URI icon). One small response per page;
   appropriate for a tailnet-only tool with a handful of users. No template
   engine, no new dependency.
5. **The page itself:**
   - `<meta viewport>`, responsive layout, system font stack, comfortable
     mobile type — fixes the "awful on mobiles" complaint at the root.
   - **Dark by default**, light via a toggle (CSS custom properties +
     `localStorage`; ~10 lines JS). `prefers-color-scheme` is *not* used as the
     default because the user wants dark regardless of OS.
   - Sizes human-readable (KiB/MiB/GiB, base-1024); directories show `–`.
   - Dates as `<time datetime="…Z">` with a server-rendered fallback, upgraded
     to the **viewer's** locale by ~8 lines of progressive-enhancement JS
     (works without JS, localises with it).
   - Directories first (alpha), colour-highlighted + trailing `/` + icon; the
     `Type` column is gone.
   - Breadcrumb of clickable path segments + a `..` parent link.
   - A subtle identity chip (`as mika` / `guest`) — replaces the old
     "Authenticated user … realm … access" sentence with something honest and
     small. (Easy to remove if unwanted.)
   - **No** version, **no** realm, **no** generator meta, **no** trailer.
   - Hidden (dot) entries hidden by default, revealed by a `?hidden=1` link
     (server-rendered toggle, zero JS); root-only/never-permitted entries stay
     hidden regardless.

## Open questions

- ~~Viewer-local vs server-local time~~ → **decided:** progressive-enhancement
  `<time>` (server fallback, viewer-local with JS). Best of both, ~8 lines.
- Identity chip kept or dropped? → **assumed kept** (subtle); one-line removal
  if the user prefers none.
- Side-experiment (JS-heavy modern UI, separate endpoint, side-by-side) is
  **deferred** until this lands, per the user.

## Slices

- [x] **1 — gate refactor (foundation, no behaviour change).** Extract
      `resolve_permission`; stash `environ["tailscale.identity"]`. Re-run the
      30-case unit suite + e2e: identical results. Commit, then tick.
- [x] **2 — `listing.py` + wiring.** New middleware (inline HTML/CSS/JS),
      add to `mwDir`, swap `middleware_stack` in `wsgidav.yaml`. E2E against
      the real wsgidav binary: guest sees only `public`; mika sees `mika` +
      `public`; `lost+found`/`inbox.img`/dotfiles hidden; `?hidden=1` reveals
      dotfiles; sizes/date/dirs render correctly; no version/realm strings in
      the HTML. Commit, then tick.
- [ ] **3 — verify + docs.** Live checks on boxxo; update
      `docs/boxxo/storage.md` (web-interface section); fold this plan in and
      delete it. Commit, then tick.
- [ ] **4 — side-experiment (deferred, post-feedback).** Separate endpoint
      (`/ui/` or similar) serving a JS-heavy desktop+mobile UI that talks the
      same WebDAV, for side-by-side comparison. Scoped after user review.

## Testing

- Unit: `/tmp/gate-test/test_gate.py` (30 access-control + legacy-map + 9
  audit) must stay green after slice 1 — the refactor is behaviour-preserving.
- New unit: `resolve_permission` parity (gate method vs extracted function) and
  the listing's child-filter logic (guest/mika/goneweird/anonymous fixtures).
- E2E: `/tmp/gate-e2e/` harness (real wsgidav binary, `sanity.yaml`); curl the
  listing as each fixture IP, assert present/absent rows, `?hidden=1`, and that
  the HTML contains no `WsgiDAV/`, no `realm`, no `generator`.
- Manual (user): phone + desktop, dark/light, Dolphin web view.

## Rollback

Pure additive + one stack swap. To revert: put
`wsgidav.dir_browser.WsgiDavDirBrowser` back in `middleware_stack`, drop
`listing.py` from `mwDir`, `git revert` the slices. The gate refactor is
behaviour-preserving and can stay even if the listing is rolled back.