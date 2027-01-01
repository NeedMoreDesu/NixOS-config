# boxxo: /data WebDAV — file-manager UI (listing polish, folder sizes, rich view)

**Status:** in progress — 2026-12-31 (track 1 + rich/grid view landed; UI-polish
round underway; final landing pending)

> Transient work state. When the design lands, fold the durable behaviour into
> `docs/boxxo/storage.md` (the "Web interface" section) and delete this file.
> Decision log and slices live here only until then.

## Background

`/data` is served over WebDAV by wsgidav 4.4.1 with the `TailscaleIdentity`
gate as the security boundary (see `docs/boxxo/storage.md`). The `Listing`
middleware (landed) renders a near-zero-JS, permission-filtered HTML listing —
dark by default, `30 Dec 2026 16:57` dates, a `?hidden=1` toggle, and a filtered
PROPFIND so Dolphin matches the browser. Owner's verdict on the minimal listing:
**"Clean. Works great."**

What the minimal listing deliberately does *not* do: upload, file operations
(copy/move/rename/delete), file-type icons, folder sizes, grid view. This plan
adds those in two tracks — polish the zero-JS listing where possible, then a
separate richer JS view for the genuinely interactive parts.

The insight that shapes everything: **the server side is already done.** WebDAV
natively supports every mutation the UI needs, and the gate already
permission-checks and audits all of them (read
`hosts/boxxo/files/wsgidav/tailscale_identity.py`):

- `PUT` → upload/overwrite; permission-checked; audited `PUT-START`/`PUT-END`.
- `DELETE` → delete; permission-checked; audited.
- `MOVE`/`COPY` → rename/move/copy; the gate checks the *destination* is
  writable (`_destination_segments`); audited `MOVE src -> dest -> status`.
- `MKCOL` → mkdir; permission-checked; audited.

So upload and file operations are **purely client-side work** — the 403 boundary
and the audit log automatically cover any new UI, with zero changes to the gate
or the audit code.

## Problem

Give the browser view upload, file operations, and richer browsing (type icons,
folder sizes, grid view) while:

- not weakening the security model (the gate stays the boundary),
- not JS-bloating the minimal listing (track 1 stays zero-JS),
- not leaking existence, version, or auth information.

And decide what *not* to build — search, inline preview — so the
effort goes where it pays.

## Evidence / what is verified (wsgidav 4.4.1; gate + listing source read; live tests)

- **Every mutation verb is gated + audited** (read `tailscale_identity.py`):
  `PUT-START`/`PUT-END`, the `MOVE`/`COPY` destination check, `DELETE`/`MKCOL`
  via the catch-all branch. No gate change is needed for upload/editing.
- **`Overwrite: T/F` is native** (`request_server.py:879-880`): invalid header →
  400; existing destination with `Overwrite: F` → 412. Gives the UI a safe
  conflict story for PUT/MOVE/COPY.
- **`get_content_type()` returns a real MIME** (`fs_dav_provider.py:56` →
  `util.guess_mime_type`), and `{DAV:}getcontenttype` is requestable in PROPFIND
  — usable for type-specific icons.
- **No native zip/archive support anywhere in wsgidav** — folder-as-zip download
  would need custom streaming code (per-file local headers + central directory);
  Python's `zipfile` needs seek, so a streaming writer would be required.
- **`.folder_metadata` access is rule-driven, not dot-driven** (live test): a
  dot-dir *under a rule* (`mika/.folder_metadata/`) → 200/207 (owner can read,
  hidden from listings); a path with *no rule* (central
  `/data/.folder_metadata/`) → **403 whether it exists or not** (the gate denies
  on the rule before touching the filesystem → no existence oracle).
- The listing already has generic `ICON_DIR`/`ICON_FILE`/`ICON_UP` inline SVGs;
  dirs render `–` for size, files render `human_size(stat)`. Precomputed folder
  sizes slot straight into the `–`.

## Chosen design

Two tracks. Track 1 polishes the existing minimal listing (zero/near-zero JS);
track 2 is a separate richer view over the same WebDAV.

### Track 1 — minimal-listing polish (zero JS)

**1a — sort + type-specific icons** (pure `listing.py`):

- *Sort*: clickable column headers emit `?sort=name|size|date&dir=asc|desc`,
  sorted **server-side** (dirs-first preserved). No JS.
- *Type icons*: extend the generic icons to type-specific inline SVGs chosen
  server-side from the extension / `get_content_type()` MIME (image, video,
  audio, archive, code, text, pdf, generic). Zero JS.

**1b — folder sizes via per-folder `.folder_metadata/`**:

- Each folder gets a hidden `.folder_metadata/` holding its size metadata (and,
  later, `thumbs/`). **No root `.folder_metadata`** — the root is folders-only
  (the only file there, `inbox.img`, matches no rule → hidden + 403).
- A reconciler (systemd timer) walks `/data` bottom-up and writes each folder's
  recursive size — the sum of its regular-file bytes plus its child folders'
  already-computed sizes — to `<dir>/.folder_metadata/size.json`. It recomputes
  from the filesystem each run and rewrites only what changed, so it is
  idempotent and any cadence is safe. **No orphan cleanup is needed**: each
  `.folder_metadata/` lives inside the directory it describes, so deleting a
  folder deletes its metadata with it.
- The listing reads each child directory's `.folder_metadata/` **server-side**
  (it runs as `boxxo` and reads the filesystem directly, not over WebDAV) to fill
  the size column. **Pillow lives on the reconciler service, not in wsgidav** —
  the server stays dependency-free.
- Thumbnails (track 2) reuse the same `.folder_metadata/thumbs/` — directly
  linkable because they sit under the folder's own rule.

### Track 2 — the rich file-manager view (separate, opt-in)

A separate view (own route or `?ui=rich`) talking to the same WebDAV, for the
features that genuinely need JS:

- grid view,
- multi-select + bulk operations (delete / move / copy / download),
- drag-and-drop upload with progress,
- image thumbnails (via 1b's `.folder_metadata/thumbs/`, direct `<img>` links),
- delete confirmation dialog ("this can't be undone"),
- view-state persistence (localStorage).

The minimal listing stays the default/baseline; the rich view is opt-in.

### Explicitly out / deferred

- **Search** — dropped. Owner plans *semantic* search as a separate project; a
  throwaway client-side filter would be wasted work.
- **Inline text/PDF preview, image lightbox** — dropped. Link the file; the
  browser's native viewer opens it. (Clicking a file still opens it through
  the browser's viewer; what was added later is grid *thumbnails* — see
  "Thumbnails beyond images" below — a separate thing.)
- **Undo toast** — dropped. Delete gets a confirm dialog and nothing more (an
  undo would show `MOVE` in the audit log where a `DELETE` belongs).
- **Folder-as-zip download** — optional, via streaming zip (no temp file); not
  in phase 1.
- **Client-side filter + number-key navigation** — deferred to track 2,
  desktop-only, optional.

## Open questions (leanings noted — implement the leaning unless vetoed)

1. **Track 2 packaging:** separate route/page vs progressive enhancement of the
   existing listing? *Leaning: separate opt-in view, keeping the minimal listing
   as the clean baseline.*
2. **Reconciler cadence:** systemd timer (every ~15 min) vs a path-unit trigger?
   *Leaning: a plain timer — simpler, predictable, and idempotency makes the
   cadence irrelevant.* **Resolved:** event-driven recalc is the primary path
   (gate hook on mutation + render-time hook on first browse); the timer is only
   a safety net and **stays at 15 min** — no shortening. Owner will verify the
   event-driven recalc in parallel.
3. **Track 2 first slice:** which feature lands first? *Leaning: grid view +
   selection (the visible win), then upload, then thumbnails.*

## Slices

Slice 1 — **1a: sort + type icons** (pure `listing.py`) — **landed as ad0dcd2**:

- [x] Clickable sort headers + server-side sort (dirs-first preserved).
- [x] Type-specific inline-SVG icons chosen server-side.
- [x] Unit-test the sort/icon helpers; e2e via the test server.
- [x] Commit.

Slice 2 — **1b: folder sizes + reconciler** — **landed as d5cb713**:

- [x] Reconciler service (walks `/data` bottom-up, writes each folder's
      recursive size — file bytes + child folders — to
      `.folder_metadata/size.json`; idempotent, no orphan cleanup needed) as a
      oneshot + systemd timer.
- [x] Listing reads `.folder_metadata/` to fill the size column **and** to sort
      by it (sort agrees with the display); graceful `–` fallback when metadata
      is absent.
- [x] Sizes verified against file-bytes sums (`du -sb` counts directory inode
      sizes, so it always differs for folders with subdirectories).
- [x] Commit (code), then docs.

Slice 3+ — **track 2: rich view** (sub-slices per the leaning above):

- [x] Grid view + multi-select + delete behind a confirm dialog + reconciler
      thumbnails — landed as `bab2838`.
- [x] Drag-and-drop upload with a per-file progress tray — landed as `893586d`
      (client-side PUTs the gate already permission-checks and audits; the
      affordance is gated on the same `resolve_permission` as the gate's 403).
- [x] Move / copy of the selection — landed as `3fdee6f` (one WebDAV MOVE/COPY
      per selected item with a typed destination, `Overwrite: F` so a collision
      is reported not clobbered; the affordance is gated on the same
      `resolve_permission` "rw" as upload, matching the gate which requires the
      *source* to be rw even for COPY).
- [x] Bulk-download of the selection — landed as `6b03401`: a hand-rolled
      streaming zip writer (per-file data descriptors so local headers go out
      before CRC/size are known; only the central directory buffered, file data
      deflated and yielded in 64 KiB pieces — **no temp archive**, since `/tmp`
      is a RAM tmpfs and `public/` is 6.9 GiB). The selection rides in the POST
      body (one name per form field), so there is no URL length ceiling; the
      gate classifies the POST as a **read** via `is_read_request` (wired into
      all four READ_VERBS decision points), so a download is never audited and
      needs no write privilege. Every entry is re-checked with
      `resolve_permission` because the zip reads the filesystem directly and
      would otherwise leak gate-403 entries; symlinks (provider doesn't follow
      them) and `.folder_metadata/` are skipped. The button is a read
      affordance, so it renders in **every** folder, not just writable ones.
- [x] Folder-as-zip download (streaming, no temp file) — landed as `6b03401`
      with the same mechanism: an empty selection (nothing ticked) zips the
      whole folder, so this is just the bulk-download's no-selection fallback.
- [x] In-view sort controls — landed as `3092c0d`: the compact name/size/date
      sortbar (extracted into shared `_sortbar_nav`/`_sortbar_link` helpers) now
      also sits in the rich toolbar, keeping `ui=rich` and the sort direction in
      the URL.

Landing:

- [ ] Move durable behaviour into `docs/boxxo/storage.md`; update
      `docs/boxxo_short_summary.md`.
- [ ] Delete this plan; commit.

## Post-slice feedback round — "the UI looks messy" (2026-12-31)

After the rich view landed, the owner reported six UI issues. Items 1–5 are
landed; item 6 turned out not to be a bug.

- [x] **Checkbox hit area too small** — landed as `e3ebd7d`: each card's
      checkbox is wrapped in a `<label class="selhit">`, so the whole padded
      box is the click target rather than just the small input.
- [x] **Selection persisted after an action** — landed as `897f810`: a
      `pageshow` listener clears every `.sel` and re-runs `refresh()`, so a
      back/forward-cache restore never leaves a stale selection behind.
- [x] **No way to create a folder** — landed as `98a5fa1`: a "new folder"
      toolbar button + modal issues an `MKCOL` into the folder being viewed
      (405 → "already exists", 409 → "parent folder does not exist").
- [x] **Move/copy destination was a plaintext path** — landed as `50d77f7`:
      an interactive directory-picker modal browses the share with on-demand
      `PROPFIND Depth: 1` — the same gate-permission-checked request the
      listing itself uses, so there is no new server endpoint — bounded at
      `data-root-url` and skipping dot-entries and files. This **supersedes**
      the typed-destination `Overwrite: F` approach recorded in the move/copy
      slice above.
- [x] **No pre-flight conflict resolution** — the shared transfer tray was
      reworked into one append-only blob (`7b36e79`), then move/copy gained a
      full-depth `PROPFIND` scan before acting. The first resolution dialog
      (`35c76e0`, four per-row buttons) did not match the owner's model and was
      **rebuilt** (`06567fb`, refined in `b51b4a3`): each conflict is one row
      with two editable name fields stacked on separate lines (existing /
      incoming, both pre-filled); editing a field resolves that row, and global
      **New as duplicate** / **Backup existing** buttons fill every row at once
      (`<stem>_copy<ext>` / `<stem>_bkp<ext>`), with an **Undo** button
      resetting every field to the original name. Overwrite and Skip apply to
      untouched rows on a bottom row that gives way to **Proceed** once every
      row is resolved, so nothing reaches the server until each clash is
      decided. A colliding folder is **decomposed into its
      files** (a folder COPY/MOVE cannot merge — `Overwrite: T` would replace
      the destination wholesale); a folder clashing with a *file* gets its own
      structural row; after a decomposed MOVE the emptied source folders are
      deleted best-effort so the result still looks like one atomic move.
- [x] **"Copy/move don't trigger metadata updates"** — **not a bug** (D102):
      verified three independent ways against the running server; the service
      was simply stale. `sudo bash rebuild.sh` ships the event-driven refresh
      hooks.

## Follow-up owner requests (2026-12-31)

Two more polish requests came in right after the six-item round above.

- [x] **Resolve backup suffix `_dup` → `_bkp`** — landed as `3e7ab61`;
      recorded in the conflict-resolution item above.
- [x] **Actions no longer reload the page** — landed as `74587f4`: the owner
      reported that the transfer tray and the "Uploaded N files" / "Moved N
      items" summary vanished the moment an action finished, because the rich
      view called `window.location.reload()`. JS_RICH now exposes a
      `refreshListing()` helper — re-fetch the current URL (`cache: no-store`),
      swap `#grid`'s innerHTML from the response, copy the fresh footer item
      count, re-wire the card checkboxes and re-run `refresh()` — and the
      upload / move / copy / mkdir / delete paths call it instead of reloading,
      falling back to a full reload only if the fetch itself fails. The tray
      lives outside `#grid`, so it survives the swap. `JS_MOVECOPY`'s `sels()`
      re-queries the live DOM so a second action never reads a stale, detached
      selection.

A later round the same day added four more, all in the rich view's
metadata / upload machinery:

- [x] **Metadata refresh when a folder is opened** — landed as `8e1880e`:
      `_maybe_refresh_browsed` no longer returns early when
      `.folder_metadata/` already exists, so every folder open queues a
      targeted refresh — the safety net for the fire-and-forget per-mutation
      triggers, which a burst of writes can leave unreconciled until the
      15-minute timer runs. Dedup and the single worker make repeated opens
      cheap and idempotent.
- [x] **Upload shows the conflict dialog** — landed in two commits: the
      resolve controller was extracted out of `JS_MOVECOPY` into a shared
      `JS_RESOLVE` (`window.resolveDialog`, behaviour-preserving), then
      upload was rewired onto it. Before anything is PUT, one
      `PROPFIND Depth: 1` of the destination turns each existing name into a
      conflict row in the same dialog move/copy uses: backup-existing is a
      server-side `MOVE` of the existing file (`Overwrite: F`) followed by
      the PUT of the incoming bytes; overwrite / skip / rename mirror the
      move/copy semantics. Non-conflicting PUTs now carry `Overwrite: F`, so
      a name created between scan and PUT is reported (412), not clobbered,
      and a failed scan aborts the batch rather than guessing.
- [x] **Post-batch metadata settle** — the final piece of the metadata
      hardening: after a batch upload (or move/copy) succeeds, the in-place
      refresh waits ~1 s instead of 600 ms before re-fetching, giving the
      single metadata worker time to drain the fire-and-forget triggers the
      batch just queued, so the re-render lands with fresh sizes/thumbnails
      instead of placeholders.
- [x] **Folder upload** — done: `webkitdirectory` picks plus
      `webkitGetAsEntry` drops, decomposed into the same per-file PUTs and
      the same conflict dialog. Fresh folder names are `MKCOL`'d; folder-vs-folder
      clashes are compared file-by-file with a full-depth scan; folder-vs-file
      clashes get a structural row (backup by `MOVE`, then `MKCOL`). Dot-files
      inside a dropped folder upload too — unlike move/copy, which skip
      dot-paths, the local folder is fully visible to the browser.

## UI-polish round — unify the views (2026-12-31)

A five-item UI pass the owner specified after the folder-upload slice, worked as
small verified commits, smallest first. The table and grid had drifted into
near-duplicate renderers sharing the same data / permission / sort path; this
round unifies them and renames the view flag `ui=rich` → `ui=grid` (the old name
is kept as a back-compat alias so bookmarked links keep working).

- [x] **Grid card date and size on separate lines** (item 5, landed first as the
      smallest independent change) — `48c125d`: the card's `.cmeta` stacks the
      date and size as two `display:block` lines (`.cdate` / `.csize`) instead of
      a middot-joined line that wrapped raggedly.
- [x] **Unify the two views; rename `ui=rich` → `ui=grid`** (item 1) — `7a4cfd8`:
      the table and grid renderers collapse into one `_render_page(..., view)`
      that branches only on entry markup, and the table view gains full parity
      with the grid — the same toolbar (select-all, selection count, upload,
      upload-folder, new folder, move, copy, delete, download, sort bar, hidden
      toggle, theme toggle) plus a leading checkbox column, so selection and
      every operation work in the table too. The table is the default view;
      `?ui=grid` opts into the grid. `JS_RICH` → `JS_LISTING` and is now
      view-aware (entries found via `[data-name]` inside `#grid` or `<tbody>`);
      whole-row table clicks were handled by `JS_ROW` (later folded into
      `JS_LISTING`, see item 2); move/copy and download select via
      `[data-name]`.
- [x] **Edit mode** (item 2) — `b5b4c0f`: the selection controls (select-all,
      count, move, copy, delete) and the per-entry checkboxes are hidden behind
      an **Edit** button on a second toolbar row (`body:not(.editing)` CSS), so
      the default toolbar is a browse toolbar; in edit mode a click selects
      instead of open (the `..` row stays unselectable), the Edit button glows
      blue while active and flips to "Done", and turning it off clears the
      selection. `JS_ROW` is retired — its per-row handlers were dropped by the
      in-place refresh's innerHTML swap, so row navigation and the rowlink
      cursor moved into `JS_LISTING`'s delegated click listener.
- [x] **Header** (item 3) — `f8150ed`: the view / hidden / theme toggles become
      compact Feather-style icons in a `header-actions` group sitting left of
      "as mika" (view = grid/list icon, hidden = eye/eye-off, theme = sun/moon
      swapped by CSS off `data-theme`, so it is correct before first paint);
      the toolbar's text view link and the footer's hidden/theme links are gone
      (the footer keeps the item count) and JS_TOGGLE no longer rewrites a label.
- [x] **Breadcrumb** (item 4) — `7060a84`: the breadcrumb moves out of the
      header into a **sticky bottom bar** (`position:sticky; bottom:0`, the most
      reachable spot on a phone) with a hide/show chevron at its right end —
      collapsing leaves just the control so the bar can always be reopened
      (JS_CRUMB toggles `.collapsed` and flips the label / `aria-expanded`).
- [x] **Controls to the bottom bar; clean collapse** (follow-up to items 3–4) —
      `a164d19`: the view / hidden / theme toggles and the "as mika" identity
      move out of the (now removed) page header into the sticky bottom bar
      beside the breadcrumb, so everything the thumb reaches sits on one row.
      The hide/show control becomes a sibling of the toggles group, and
      collapsing now clears the whole bar — background, border and contents —
      leaving just that control ringed in a thick accent outline: no empty
      strip is left behind and the way back is never lost.
- [x] **Bottom bar pinned to the viewport** (follow-up to items 3–4 and the
      control move) — `693f696`: the bar switches from `position:sticky` (which
      is in flow, so on a short page it rode up after the footer and at the very
      end perched above the wrap's bottom padding — its position *alternated*
      with the end of the list) to `position:fixed`, anchored to the bottom of
      the viewport so it holds the exact same spot at any scroll position or
      page length. The listing reserves clearance through `.wrap`'s bottom
      padding (`2rem` → `3.5rem`, phone breakpoint likewise), and the bar keeps
      `max-width:60rem; margin:0 auto` so its edges still line up with the
      content column.

## Thumbnails beyond images (2026-12-31)

The grid view shows a thumbnail for every file that has one in
`.folder_metadata/thumbs/`, but the reconciler originally generated those for
images only — videos, PDFs and office documents fell back to their type icon.
The owner asked for previews across "all reasonable formats" (office documents
explicitly included), authorising the new server dependencies.

- [x] **Thumbnail videos, PDFs and office documents** — `706610a`: the
      reconciler now renders a poster frame for videos (ffmpeg, probing the
      duration and seeking to a fifth of the way in for a representative
      frame, falling back to ~1s then the first frame — refined in `fe66165`),
      the first page of PDFs (pdftoppm) and the first page of office documents
      (headless LibreOffice → PDF → pdftoppm), each saved through the same
      atomic, staleness-checked `_write_thumb` path images use. Renderers are
      resolved on PATH once per run and are optional — a missing or failing
      renderer leaves the file on its type icon, so a single bad file never
      fails the reconciler. The tools (ffmpeg, poppler-utils,
      libreoffice-still) ride on
      PATH only inside a `folderMetadataRun` wrapper that both the
      folder-metadata timer and the wsgidav metadata trigger now invoke, so
      they never sit on the wsgidav server's own PATH. The trigger itself is
      unchanged — it already ran `[FOLDER_METADATA_PYTHON,
      FOLDER_METADATA_SCRIPT, …]` as a plain command list, and the wrapper's
      shebang handles the exec.

## Owner feedback round (2026-12-31)

Follow-up feedback on the live listing UI and uploads, worked one item at a time.

- [x] **Parent link is an up-icon only** — `dd7c16e`: the literal ".." text is
      dropped from the parent navigation in both views — the up-arrow icon
      stands on its own, carrying `aria-label="up"` for screen readers because
      the icon itself is `aria-hidden`. The move/copy picker's own ".." row is
      separate navigation and is untouched.
- [x] **Folder-upload crash on Firefox-for-Android — signalled, not fixed** —
      `3a8de62`: owner testing isolated the mobile crash precisely. A single
      large episode uploaded through the plain (`multiple`) file picker streams
      fine on Fennec 162; the same files crash the browser when picked through
      the `webkitdirectory` folder picker, at the first PUT (after the conflict
      dialog, on "overwrite"). Chrome is fine. The app treats both pickers
      identically (`{f: File, rel}` → `putRow` → `xhr.send(file)`); the only
      difference is the `File`'s source, so the crash is in Gecko-for-Android's
      handling of `webkitdirectory` Files under XHR — below anything `listing.py`
      can change. Rather than leave Fennec users to crash and lose their place,
      a warning now sits by the folder-upload button, rendered hidden and
      unhidden by JS only on a Firefox-on-Android user agent (Android + Firefox;
      Chrome-on-Android carries Chrome and not Firefox). It points at the two
      workarounds that work today: Chrome, or picking files individually with
      the plain picker. Honest signalling, not a fix — the root cause is the
      browser; worth a short bug to Mozilla.
- [x] **Toolbar / bottom-bar redesign, and transfer notifications** —
      `0f7048d` (three-row toolbar), `a6199ae` (notification manager),
      `d61b5fe` (tray retirement): the toolbar is now three rows — **sort** and
      the page toggles (view / show-hidden / theme) plus the identity on top;
      the action buttons (download, upload, new folder) and **Edit** in the
      middle; and the selection row (select-all, count, move, copy, delete)
      that appears only in edit mode. The bottom bar gives up its toggles and
      identity and becomes a stack of **transfer notifications** above the path
      and the hide toggle. The floating bottom-right transfer tray is retired
      end to end — markup, CSS and close handler all gone. Each upload/move/copy
      batch produces one notification: while it runs it shows the current file
      and percentage over a thin progress bar; finished, it carries the batch
      summary ("Uploaded 3 files", "0 moved, 1 failed") and becomes closable;
      a cancelled batch reads "cancelled". The batch, conflict-resolution and
      folder/struct upload code paths are unchanged — `JS_UPLOAD`/`JS_MOVECOPY`
      keep their per-file `makeRow`/`sumRow` call sites, and a small shim maps
      them onto `window.Notify` (one notification per batch, final state
      inferred from the summary text and the per-file ok/fail tallies).
- [x] **Hide/close button ~2× bigger, with a tri-state ring** — `94deb65`,
      wired up by `a6199ae`: the bottom bar's hide toggle is about twice the
      size of the other icon buttons (easier to hit on a phone) and carries an
      always-on ring that reflects the transfer state — muted at idle, amber
      (`#d29922`) while a batch runs, red (`#f85149`) if the last batch had
      failures. The ring reads `data-notify` on the bar, which the notification
      manager sets on every state change and clears when idle.
- [x] **Bottom-bar / toolbar polish (owner follow-up)** — `d43916e`: the
      identity and the view/hidden/theme toggles are right-aligned (the
      `.bar-actions` group gets `margin-left:auto`); the notification stack is
      capped at `38vh` and scrolls, so many stacked notices cannot push the
      path off screen; a hairline separator appears above the path row only
      when there are notices to separate it from; and the hide/show toggle's
      status ring is drawn **only while the bar is collapsed** — expanded, the
      notices are right there to read, so the ring would be noise.
- [x] **Collapsed path-bar toggle: back in place, with a chip** — `56f60d7`:
      the collapsed restore button had drifted ~4 px off the spot the expanded
      ">" occupied (a `padding-top/bottom:.25rem` override), and with
      `.iconbtn{background:none}` it read as a bare floating chevron. The
      padding override is deleted so the collapsed bar reuses the expanded
      bar's padding — the glyph lands pixel-identically on the old ">" — and
      the collapsed toggle gets `background:var(--surface)`, a theme-aware
      surface chip. The status ring is kept, now drawn around the chip.
- [x] **Per-file rows + batch counter in transfer notifications** — `703eb24`:
      a large batch used to overwrite its status line file by file, losing the
      history of what had already run and offering no sense of progress. Each
      file/item now gets a row inside the batch's notice — name on the left,
      live status on the right (percentage while transferring, then done /
      failed / skipped) — and a "done/total" counter sits in the header (hidden
      when the total is unknown, gone once the notice settles). Rows live in a
      capped (9 rem), scrolling area that keeps the active row in view. The
      upload and move/copy shims keep their exact `makeRow`/`sumRow` interface,
      so no transfer call-site changed; the batch total is threaded in up front
      (`entries.length` for uploads; jobs + scanned folder-group files for
      move/copy). A folder-struct group's file list is only discovered
      mid-execution, so it counts as one until then — best-effort, cosmetic.

## Testing / procedure

- **1a**: render the listing with each `?sort=`/`?dir=` combo → correct order,
  dirs-first; icons match file types; guest isolation + the 403 boundary
  unchanged; leak scan clean.
- **1b**: reconciler creates `.folder_metadata/`; listing shows folder sizes
  matching `du -s`; deleting a folder removes its metadata (no orphans); wsgidav
  still has no new deps.
- **track 2**: e2e via the test server — PUT (upload), DELETE (with confirm),
  MOVE/COPY (rename/move), MKCOL (mkdir), `Overwrite: F` → 412 conflict; each
  audited. Browser check on desktop + phone.
- After each slice that changes `default.nix`: the user runs `sudo bash
  rebuild.sh` (the assistant never runs `nyx`).

## Rollback

- **1a**: revert `listing.py` — sort params and icons are additive.
- **1b**: disable the reconciler timer; remove `.folder_metadata/` dirs; the
  listing falls back to `–` (graceful when metadata is absent). wsgidav is
  untouched (no deps added), so the server is unaffected.
- **track 2**: remove the view/route; the minimal listing is unaffected.
- Nothing here touches the gate, the audit log, or the filesystem layout.
