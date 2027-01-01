# boxxo: WebDAV listing — SPA navigation (no page loads while browsing)

**Status:** in progress — implemented + locally verified (render harness,
JS syntax, headless-Chromium CDP e2e); pending owner browser check on boxxo.

> Transient work state. When it lands, fold the durable behaviour into
> `docs/boxxo/storage.md` ("Web interface") and delete this file. Builds on
> `plans/boxxo-webdav-file-manager.md` (rich view), whose landing is still
> pending.

## Problem

The owner starts an upload, then browses to another folder — and the upload
dies. Browsing is still a full page load: folder/breadcrumb/sort/view/hidden
links are plain `<a href>`s (and table rows do `window.location = data-href`),
so the document — and with it every in-flight XHR PUT — is torn down. The
transfer notifications make this visceral: the batch you were watching just
vanishes with the page.

In-view *actions* already stop reloading (commit `74587f4`: `refreshListing()`
re-fetches the current URL and swaps `#grid`/`<tbody>` in place, so the tray
survives). What is missing is the same treatment for *navigation*.

## Why this is cheap here (verified against listing.py)

- **The URL is already the complete app state.** Every navigation link —
  `nav()`, `_url_with()`, `_sortbar_link()`, the `<th>` sort headers, the
  view/hidden toggles, breadcrumbs, the up-arrow — carries the full state
  (`path` + `?ui=&sort=&dir=&hidden=`), and `_render_page` renders
  deterministically from it. So the router needs **no client-side state
  model**: `history.pushState` the fetched URL; on `popstate` fetch
  `location.href` and render. Back/forward behave exactly as they did with
  full loads, because every history entry is a URL the server can render.
- **The fetch-and-swap machinery already exists**: `refreshListing()` (from
  `74587f4`) fetches the current URL with `cache:'no-store'`, parses with
  `DOMParser`, swaps entries + footer count, re-wires, and falls back to a
  full reload on failure. The router generalises it: arbitrary URL, more
  regions, pushState.
- **Zero server-side change.** No new endpoints (the plan's standing
  principle): the gate, audit log, `_maybe_refresh_browsed` (fires on any GET,
  `fetch()` included, so SPA browsing still queues metadata reconciles), and
  `_url_with` all work untouched. The change is entirely in the embedded JS
  (+ two `data-once` attributes in the template).
- **The upload fix falls out for free.** XHR PUTs live in the page's JS
  runtime, not in the DOM. Keep the document alive and the batch survives —
  and since the notification stack renders inside `#crumbbar`, progress keeps
  showing *across* folder changes.
- **Modals are full-viewport overlays** (`.modal{position:fixed;inset:0}`),
  so no navigation can start while one is open — a swapped-away modal is
  always a closed one.
- **The download is not a navigation**: the bulk-zip POST response carries
  `Content-Disposition: attachment`, so the browser downloads without
  replacing the document — uploads survive a download today and will too.

## Chosen design

A small History-API router — **`JS_NAV`** — plus three module fixes. No
library (Turbo/htmx would fight the single-self-contained-file style); the
whole thing is ~80 lines of JS in the file's existing hand-rolled idiom.

### The router (`JS_NAV`, marked `data-once`)

- **Click interception**: one delegated `document` click listener (installed
  once). Plain left-clicks (no ctrl/cmd/shift/alt/middle) on same-origin
  `<a href>` links `preventDefault()` and fetch-render; modifier clicks
  (new tab/window), `#`-fragment links, off-origin links, and the download
  form POST stay native. A click on the URL already showing just scrolls to
  top (no duplicate history entry). The listener runs after `JS_LISTING`'s
  container listener and honours `defaultPrevented`, so edit-mode selection
  clicks never navigate.
- **`go(href, push, y)`**: `fetch(href, {cache:'no-store'})` → non-2xx or a
  non-listing body (no `#crumbbar` — e.g. a gate 403 page, which arrives with
  its own status) → `location = href` so the error renders natively; else
  `DOMParser` → render. A sequence counter discards stale responses when the
  user outruns the network (last click wins).
- **Render**: carry the old `#crumbbar` node aside (with its fresh
  `.crumbrow` swapped in — see below), `document.body.innerHTML` ← the
  fetched body, re-insert the carried `#crumbbar` in place of the fresh one,
  copy `body.className` + `data-upload-url`/`data-root-url`,
  set `document.title`, then **re-execute every `<script>` of the fresh body
  except `data-once` ones** (fresh IIFEs re-query the new DOM — see below).
  Push (`pushState({href,y:0})` + scroll top) or restore (`popstate` scroll).
- **History**: `scrollRestoration='manual'`; the initial entry gets a
  `replaceState`; a passive scroll listener keeps `history.state.y` current so
  back/forward restores scroll per entry. `popstate` renders the landed URL
  without pushing.

### What the swap must not touch

**`#crumbbar`** — it holds `#notiflist` (live notification DOM) and the
collapse state, and `JS_NOTIFY` (marked `data-once`, never re-executed) keeps
its element refs and `window.Notify` API against the preserved nodes. The
carried bar is the *old* one — old crumbs included — so before re-insertion
its `.crumbrow` is replaced with the fresh body's `.crumbrow`: notifications
and collapse state survive, the path row is fresh. `JS_CRUMB`'s re-execution
binds the fresh toggle and syncs it to the preserved bar's `.collapsed`.

Everything else is fresh by design: entries, toolbars (sortbar active state,
toggle hrefs/icons, writability-dependent upload affordances), dropzone path
label, mkdir hint, body attrs/class, footer count, title. `data-theme` lives
on `<html>` and survives untouched; `JS_THEME` (head) needs no re-run.

### Module fixes (each required by re-execution)

1. **`JS_LISTING`** — re-executes cleanly (fresh refs, `wireItems()`, new
   container listener). Three changes: table row-click navigation goes
   through `window.__navGo` (fallback `window.location`); the Escape keydown
   and `pageshow` listeners become **install-once + dynamically resolved**
   (`getElementById` at event time, selection refresh via a fresh
   `window.__selRefresh` hook) so they neither accumulate per navigation nor
   go stale; `refreshListing()` itself is unchanged (in-place update for a
   batch finishing — URL unchanged — and post-batch code resolves
   `window.refreshListing` at call time, so an old-execution chain refreshes
   the *new* view correctly).
2. **`JS_UPLOAD`** — the window-level drag listeners become install-once with
   the dropzone resolved dynamically, and `handleEntries` **re-reads
   `data-upload-url` at batch start** (the drag listeners outlive their
   execution; without the refresh a drop after navigating would PUT into the
   *old* folder). Per-execution batch state (`batchHandle`, `uploading`, …)
   is consistent because the install-once listeners belong to whichever
   execution installed them, and a read-only folder's module exits before
   installing — navigating *into* a writable folder installs there.
3. **`JS_CRUMB`** — syncs the fresh toggle's label/aria state to the
   preserved bar's `.collapsed` on init (extracted `apply(c)` helper), so a
   collapsed bar stays collapsed across navigation instead of resetting.
4. **`JS_MOVECOPY` / `JS_MKDIR`** — Escape handlers become install-once +
   dynamic, same pattern as `JS_LISTING` (their `base`/`rootUrl`/button refs
   are re-read by re-execution; in-flight chains carry captured closures and
   resolve `window.refreshListing`/`window.Notify` at call time, so a batch
   that spans a navigation completes into the new view).

`JS_NOTIFY`, `JS_RESOLVE`, `JS_DOWNLOAD`, `JS_TOGGLE`, `JS_TIME`, `JS_THEME`
need no changes: Notify is `data-once` with preserved nodes; Resolve,
Download (form action read at click time), Toggle, Time and Listing all
re-execute cleanly.

### Explicitly out

- **Persisting the collapse state / scroll across a real reload** — matches
  today's full-load behaviour; not worth it.
- **A JSON API mode** — would duplicate the gate-filtered rendering logic
  client-side; DOMParser over the already-filtered server HTML is the
  established precedent (`refreshListing`).
- **Intercepting the download form or picker PROPFINDs** — they are not
  document navigations.

## Slices

- [x] Plan written; design grounded in a full read of every `JS_*` module.
- [x] `JS_NAV` router + `data-once` on `JS_NOTIFY`/`JS_NAV` script tags.
- [x] `JS_LISTING`: `__navGo` row navigation; guarded+dynamic Escape/
      pageshow; `window.__selRefresh` hook.
- [x] `JS_UPLOAD`: install-once drag listeners with dynamic dropzone;
      `handleEntries` re-reads the upload base per batch.
- [x] `JS_CRUMB`: collapse-state sync via `apply(c)`.
- [x] `JS_MOVECOPY` / `JS_MKDIR`: guarded+dynamic Escape handlers.
- [x] Local verification (below).
- [ ] Owner browser check on boxxo (`sudo bash rebuild.sh`), desktop +
      Fennec: browse during an upload (the whole point), back/forward,
      modifier-click new tab, read-only folder (no affordances), grid+table.
- [ ] Fold durable behaviour into `docs/boxxo/storage.md`; delete this plan.

## Verification performed

- **Render harness** (stub provider + `Listing` called directly, no wsgidav
  needed): pages render for guest/owner identities, table+grid, with/without
  `hidden`; the new `data-once` attributes and `JS_NAV` script are present;
  read-only folders carry no upload markup.
- **`node --check`** on every emitted JS block.
- **Headless-Chromium CDP e2e** against a stub server over a temp tree:
  folder click swaps content with the URL changing via pushState and the
  document *not* reloading (marker set via `addScriptToEvaluateOnNewDocument`
  survives); back/forward render the right folder+URL with scroll restored;
  ctrl+click keeps native behaviour (marker resets); a PUT spanning a
  navigation completes and its notification survives into the next folder;
  a non-200 target falls back to a full navigation.

## Rollback

Revert `listing.py`: the router is additive (one new JS block, two template
attributes, four small module edits). Without it every link is a plain full
page load again — exactly today's behaviour. No server, gate, audit or
filesystem change to unwind.