# boxxo: the `/data` SSD

boxxo's second disk — a **Kingston SNV3S4000G** NVMe (nominally 4 TB, 3.6 TiB
usable) — is mounted at `/data` as a plain, unencrypted ext4 data drive. It's
bulk storage; nothing bootable lives on it. The whole disk is a single ext4
filesystem: one GPT partition filling the drive, no boot bits, no reschedules —
the simplest "linux-style" data-drive layout.

The drive root is **`boxxo:users 0755`** — boxxo owns it, so boxxo (and the
WebDAV service that runs as boxxo) can create top-level directories without
root. `/data` is shared over **WebDAV**, and who can read or write what is
decided by each client's **Tailscale identity** (see
[How it's shared](#how-its-shared)).

## Layout

| | |
| --- | --- |
| Disk | `/dev/nvme0n1` — KINGSTON SNV3S4000G, 3.6 TiB |
| Partition table | GPT, one `Linux filesystem` entry |
| Partition | `/dev/nvme0n1p1`, filling the disk (from sector 2048) |
| Filesystem | ext4, label `data` |
| UUID | `a5be6724-0e74-47e9-8763-da275ceca582` |
| Mount point | `/data`, options `noatime` |

## Why no encryption

The drive is **not** LUKS-encrypted, deliberately. The key for an encrypted data
drive would have to live on boxxo itself — an always-on, unattended server — so
encryption would add passphrase/file friction and an extra failure mode without
really protecting the data against an attacker who already has the machine. If
the threat model ever changes (e.g. the drive gets removed from the box), re-lay
it out with LUKS and keep the key off-box.

## The mount

From `hosts/boxxo/default.nix`:

```nix
fileSystems."/data" = {
  device = "/dev/disk/by-uuid/a5be6724-0e74-47e9-8763-da275ceca582";
  fsType = "ext4";
  options = [ "noatime" ];
};
```

- Mounted **by UUID**, not `/dev/nvme0n1p1`, so the mount is stable across device
  renaming and controller re-enumeration.
- `noatime` — a data store doesn't need access-time updates; this skips a write
  on every read.
- NixOS writes this into the generated `/etc/fstab`; systemd's fstab-generator
  turns it into `data.mount`, which is pulled in by `local-fs.target`, so the
  drive is up early in boot (before multi-user services). Confirm with
  `systemctl list-dependencies local-fs.target`.

## Ownership: boxxo-owned root, writable subdirectories

`/data` is owned by **`boxxo:users`**, mode `0755`. A oneshot service re-asserts
that on every boot:

```nix
systemd.services.data-ownership = {
  description = "Keep /data owned by boxxo (0755)";
  wantedBy = [ "multi-user.target" ];
  after = [ "local-fs.target" ];
  serviceConfig = {
    Type = "oneshot";
    RemainAfterExit = true;
    ExecStart = pkgs.writeShellScript "data-ownership" ''
      ${pkgs.coreutils}/bin/chown boxxo:users /data
      ${pkgs.coreutils}/bin/chmod 0755 /data
    '';
  };
};
```

- **boxxo owns the root** so top-level directories can be created without root —
  by boxxo over SSH, or by the WebDAV service (which runs as `boxxo:users`).
  The old `root:root` mode only existed to satisfy sshd's `ChrootDirectory` jail
  check; with that jail gone there is nothing left to satisfy.
- **Ordered after `local-fs.target`** so `/data` is already mounted when the
  chown runs. Otherwise it would chown the empty mountpoint directory in the root
  filesystem, which the mount then shadows — a silent no-op. (`data.mount` is
  part of `local-fs.target`, so this ordering is sound.)
- **Non-recursive**: only the mountpoint itself is reset; the service never
  stomps on nested contents.
- Idempotent and re-runs every boot, so it survives the filesystem ever being
  recreated.

`lost+found` stays `root:root 0700` — that's the ext4/fsck convention (fsck runs
as root and uses the directory to stash orphaned inodes after a crash). The
non-recursive chown deliberately leaves it alone; boxxo never needs to write to
it.

## What lives on it

`data-layout` (a oneshot ordered after `local-fs.target` and
`data-ownership.service`) carves `/data` into three directories, all
`boxxo:users`:

| Directory | Mode | Purpose |
| --- | --- | --- |
| `/data/public` | `0775` | the shared WebDAV folder — read-only for guests |
| `/data/public/inbox` | `0755` | the one guest-writable corner (via WebDAV, below) |
| `/data/mika` | `0775` | mika's private area — never shared |

The **modes are a backstop, not the boundary.** Who may read or write which
folder is decided by the wsgidav identity gate (below), not by these modes; the
group bits only let members of group `users` list/traverse the directories over
local/SSH access.

`/data/public/inbox` is the guest drop box: a plain `boxxo:users` directory,
guest-writable **through WebDAV only** — the gate's `world_writable` rule makes
`public/inbox` read-write for every tailnet peer, overriding `public: ro` (see
[Access control](#access-control--the-identity-gate)). Files dropped here land
owned by `boxxo` (the WebDAV service runs as boxxo); attribution is by the
audit log, not by Unix ownership. Locally, only boxxo writes (0755).

It used to be **capped at 300 GiB** by a sparse ext4 loopback image
(`/data/inbox.img`, mounted here by a `data-inbox` oneshot). The cap was
removed 2027-01-01: it read as a 300 GiB reservation and was not wanted — and
the image was sparse anyway, so it only ever held what the inbox actually
used. Without the cap the inbox shares `/data`'s free space with everything
else on the drive — a full inbox would fill the disk.

## How it's shared

**WebDAV only.** `/data` is served by
[WsgiDAV](https://github.com/mar10/wsgidav) on port **8080**, opened on the
**`tailscale0` interface only** — never on the physical NIC — so the Tailscale
ACL is the network gate and the share never touches the LAN. Tailscale is a
WireGuard mesh with no NAT, so the server sees each peer's real `100.x` source
address, which is how identity is derived.

The dedicated `sftp` account and anonymous FTP that used to expose `/data` are
**gone** (removed 2026-12-30; WebDAV is the only network file protocol now).
`boxxo@boxxo`'s stock SFTP remains, but it serves boxxo's *home directory*, not
`/data`. `/data` is reached over WebDAV, or locally / over SSH as boxxo.

### Identity — the tailnet is the account system

There are **no per-user passwords or SSH keys** for the share. A client's
identity is its Tailscale address, derived entirely on-box:

1. `tailscale status --json` maps each peer's IP → `UserID`, and a top-level
   `User` map resolves `UserID → LoginName`. So `client IP → UserID → login` is
   fully derivable, with no admin API.
2. A root oneshot (`wsgidav-ipmap`, plus a 5-minute timer) joins that with the
   privileges file and renders `/run/wsgidav/ip-map.json`:
   `{ "<tailscale-ip>": { "user": <name|null>, "login": <login|null> } }`.
   **Every** tailnet peer is in the map, not just configured users, so even an
   unknown device's login is recorded.
3. The gate resolves each request's `REMOTE_ADDR` against that map.

Tailscale IPs are stable per device, so the map rarely changes; the timer is
belt-and-braces for newly-appeared devices. Editing a user's folder rights in
the privileges file takes effect within ~2 s (the gate re-reads lazily); a
*login* change needs the map regenerated (`sudo systemctl restart
wsgidav-ipmap`).

### Access control — the identity gate

A custom WsgiDAV middleware (`TailscaleIdentity`) sits in the middleware stack
where an `HTTPAuthenticator` would go — there is deliberately none; the gate *is*
the authenticator. Per request it:

- resolves the source IP to a username; an unknown IP gets the **default**
  rights — `public`, read-only — the same as the old anonymous FTP. There is no
  hard 403 for tailnet members; the tailnet (with tailnet lock) is the trust
  boundary.
- matches the request path against the user's folder rights by **longest
  segment-prefix match**, so a nested rule like `public/inbox` refines its
  read-only parent `public`.
- **403s** any write the user has no right to. Read verbs (`GET`, `HEAD`,
  `OPTIONS`, `PROPFIND`) always pass on a read-only share; `MOVE`/`COPY` also
  check the `Destination`, so a file can't be moved into a directory the user
  can't write to. Path traversal (`..`) is rejected as defense in depth.

The 403 **is** the security boundary. Listings are filtered to match
it — both the browser page and the `PROPFIND` responses WebDAV clients
(Dolphin) receive — so an entry the gate would 403 is not shown at all, and its
existence isn't leaked either (see [Web interface](#web-interface)). A path under a
**world-writable** prefix (`public/inbox`) is read-write for *everyone*,
identified users and unknown devices alike, overriding folder rights.

### Privileges — a user-managed file

Who can read/write which top-level folder lives in
`/home/boxxo/user_privileges/settings.json` **on boxxo** — deliberately *not* in
the flake and *not* git-tracked. The user edits it (and backs it up) to add
people or flip read/write, with **no `nyx` rebuild**. The flake ships only a
**seed**, written when the file is absent and never overwritten, so a fresh
boxxo starts sane.

```json
{
  "mika":      { "logins": ["desudesudesu1919@gmail.com", "NeedMoreDesu@github"],
                 "folders": { "mika": "rw", "public": "rw" } },
  "goneweird": { "login": "dev.gone.weird@gmail.com",
                 "folders": { "goneweird": "rw", "public": "ro" } }
}
```

Keys are short usernames; `login`/`logins` are the Tailscale join keys (a user
may have several, e.g. a backup login); `folders` maps a top-level directory
under `/data` to `ro`/`rw`. mika is the owner and may write `public` too;
everyone else gets `public: ro` plus the inbox. To add a person: add an entry
here and create their `/data/<name>` directory (or let the first write create
it). No rebuild.

### Audit log

Every **mutation** — and every **denied write** — is appended to
`/home/boxxo/logs/webdav/webdav.log`, one line per event, stamped with the
client's **IP and tailnet login** so a peer that later leaves the tailnet is
still attributable. Paths are relative to the share root (the `/data` mount
prefix goes into the WSGI `SCRIPT_NAME`):

```
2026-12-30 16:01:47 user=mika login=desudesudesu1919@gmail.com ip=100.93.12.85 PUT-END /mika/notes.txt 15 bytes 0.3s -> 201 Created
2026-12-30 16:02:07 user=goneweird login=dev.gone.weird@gmail.com ip=100.124.239.113 PUT-DENIED /public/x.txt -> 403 (/public is read-only)
```

A `PUT` is bracketed by `PUT-START` (bytes expected) and `PUT-END` (bytes,
elapsed, final status), so a large upload carries two distinct timestamps.
**Reads are never logged** — "don't log that the user saw something." Logging is
best-effort: a failed write warns to journald (`wsgidav.webdav_audit`) and the
request proceeds. The log directory is seeded `boxxo:users` at activation (and
created lazily as a safety net).

### Web interface

Browsing `http://boxxo…:8080/data/` renders a small, self-contained HTML
listing produced by a custom `listing` middleware (`listing.py`) that
**replaces WsgiDAV's built-in `dir_browser`** in the stack (same slot, right
after the gate). The stock dir_browser is 2009-vintage — no mobile viewport, a
fixed table, raw-byte sizes, hardcoded GMT timestamps, and a footer that leaked
the exact server version plus a misleading `Authenticated user … realm …
access` line — so the rendering was replaced while the (tested) gate and
protocol were kept.

- **Permission-aware.** Every entry goes through the *same* `resolve_permission`
  the gate uses for its 403, against the identity the gate stashed for the
  request. The listing therefore only shows folders you can actually enter and
  never leaks that a denied one exists: `goneweird/` is invisible to everyone
  but goneweird, and `lost+found` is invisible to all. The same
  filter is applied to `PROPFIND` responses, so WebDAV clients such as Dolphin
  get the same filtered set. The 403
  remains the boundary — this only stops *showing* what would be refused.
- **Dark by default** with a light toggle remembered in `localStorage` (dark is
  the default regardless of OS, not `prefers-color-scheme`).
- **Mobile-friendly**: a real viewport and a reflowing layout; on narrow
  screens the size/date columns collapse into a muted metadata line under each
  name — the date always, plus the size for files and reconciled directories —
  so the info stays reachable without a toggle.
- **Readable metadata**: sizes as KiB/MiB/GiB; dates as `30 Dec 2026 16:57`
  (`<time datetime>` upgraded to the *viewer's* locale and timezone by a few
  lines of progressive-enhancement JS, with a server-rendered fallback that
  works without JS). Directories show their **precomputed recursive size**
  (below), falling back to `–` only until the reconciler first reaches them, and
  a size sort orders them by that same number. They still sort first, are
  colour-highlighted and carry a trailing `/` — the old `Type` column is gone. An
  up-arrow link and a clickable breadcrumb give context — the path row sits
  along the bottom of a **bar pinned to the viewport**, with the **transfer
  notifications** (and, while Edit is on, the selection controls) stacked above
  it (the most reachable spot on a phone; it holds the same spot at the bottom
  of the screen at any scroll position or page length). Its hide/show
  control — about twice the size of the other icon buttons — collapses the whole
  bar out of the way; the control keeps its place (the same spot the ">"
  occupied) and is drawn as a small surface chip, so it never reads as a bare
  floating glyph. Only while collapsed does it carry a ring, seated flush
  against the chip rather than floating clear of it, tracking the transfer
  state — muted at idle, amber while a batch runs, red if the last batch had
  failures; expanded, the notices are right there to read, so no ring.
  The view / hidden / theme toggles and the identity sit in the toolbar
  above the listing instead — and the whole entry row is a click target (not
  just the name).
- **Sortable columns**: the Name / Size / Modified headers are links that sort
  server-side (`?sort=name|size|date&dir=asc|desc`); directories keep sorting
  first in either direction, and the sort survives the `?hidden=1` toggle. Zero
  JS.
- **Type icons**: a small inline SVG per entry, picked server-side from the file
  extension (folder, image, video, audio, archive, code, text, …).
- **Folder sizes are precomputed, not walked per view.** A `folder-metadata`
  reconciler writes each directory's recursive size — the sum of its
  regular-file bytes plus its child folders' already-computed sizes — and a
  thumbnail for every image, video, PDF and office document it finds, to
  `<dir>/.folder_metadata/` (`size.json` and `thumbs/`). The listing reads
  those straight off disk: it runs as the server user, not over WebDAV, so the
  `.folder_metadata` 403 that other viewers hit never applies here. The reconciler is idempotent (an
  unchanged size is not rewritten), writes nothing at the share root (it stays
  folders-only), and needs no orphan cleanup for sizes because each
  `.folder_metadata/` lives *inside* the directory it describes — delete the
  directory and its metadata goes with it (thumbnails of deleted files are
  pruned on the next pass).
- **Metadata updates are event-driven; the timer is only a safety net.** Two
  server-side triggers feed a deduped in-process queue that a single worker
  drains by running the reconciler in a targeted `--refresh <folder>` mode:
  recompute that folder and walk *up* its ancestors, but never re-walk sibling
  subtrees and never write the share root. The first trigger fires in the
  permission gate after a successful `PUT`/`DELETE`/`MKCOL`/`MOVE`/`COPY`,
  queueing the folder whose size or thumbnails the mutation could have changed
  (the containing folder for file ops, the created folder for `MKCOL`, both
  sides for `MOVE`/`COPY`). The second fires when a folder is *browsed* and its
  `.folder_metadata/` is absent — a folder created moments ago, say — so the
  current page still shows its `–`/type-icon placeholders but the next view is
  complete. Both are fire-and-forget: they add no latency to a WebDAV response
  or a page render, and there is no client-side polling. The 15-min
  `folder-metadata` timer remains as a full-walk backstop that repairs anything
  the event path missed and populates the whole share on first boot.
- **Quiet by default**: dot-files are hidden, revealed by the eye icon in the
  toolbar (a `?hidden=1` link, server-rendered, zero JS); entries you have no
  right to stay hidden even then.
- A subtle **identity chip** (`as mika` / `as guest`) replaces the old
  "Authenticated user …" sentence. It rides in the toolbar's top row beside the
  three page toggles as compact icons — **view** (grid/list), **show/hide
  hidden** (eye) and **theme** (sun/moon) — and the sort control, so the
  page-level controls sit on one row above the listing.
- **No version, realm, generator or trailer** in the page, and the `Server`
  response header reads `boxxo` instead of `WsgiDAV/4.4.1 Cheroot/… Python/…`.

The page is rendered in Python with its CSS and a handful of tiny JS snippets
**inlined** — no template engine, no separate asset server, one response per
page. That keeps it near-zero-JS (house preference) and appropriate for a
tailnet-only tool with a handful of users.

**Two views, one toolbar.** The listing is a **table** by default; the view
toggle (a toolbar icon) — or `?ui=grid`, the old `?ui=rich` still accepted —
switches it to a **card grid**. Both views render the same permission-filtered
entries and share the same toolbar and operations; the view only changes how an
entry is drawn (a table row with a type icon and size/date columns, or a card
with a thumbnail). Everything below is progressive enhancement: with JS off —
or in a read-only folder — entries are still plain links, so either view stays
browsable. The toolbar is split into two rows: a top row (sort, and the view /
hidden / theme toggles with the identity) and an action row (download, upload,
new folder) and **Edit**. The selection controls are deliberately *not* in the
toolbar: they ride in the pinned bottom bar — above the path row, below the
transfer notices — so they stay one tap away at any scroll position; on a very
narrow phone the edit row wraps (the count drops to its own line) and the
reserved clearance below the list grows to match, so the last entry stays
visible. They hold
nothing until you press **Edit**, which reveals the per-entry checkboxes and a
bottom-bar row of select-all, the selection count, the **rename** / move /
delete / copy buttons and a blue **×** that leaves edit mode, and glows blue
while active; a **long-press** on an entry — a finger hold on a touch screen,
a mouse hold on a desktop — does the same as Edit and leaves that entry
selected; the click that follows on release is swallowed, so a hold never
opens the entry. The download and × controls on that row are drawn as
squares — every button shares one fixed height, so the glyph buttons stay
square and the row uniform instead of stretching with its tallest member.
In edit mode a click selects an entry instead of opening it; turning Edit off
(or the ×) clears the selection, and a selection action drops out of edit mode
only once its whole batch has succeeded — a cancelled or partly-failed batch
keeps it on so the rest can be corrected and retried. The operations below all
act on that selection:

- **Delete and new folder.** Delete sits behind a confirm dialog (WebDAV has no
  undo, so a deleted item is gone for real). **New folder** asks for a name in
  a modal and issues an `MKCOL` into the folder being viewed; a name that is
  already taken is reported as such, and so is a missing parent.
- **Bulk rename.** With one or more items selected, **Rename** opens a dialog
  listing every selection as an editable old-name → new-name row, above four
  control rows: a **prefix** and a **suffix** field that stamp onto every row
  (a suffix lands before the file extension, so `note.txt` + `-x` becomes
  `note-x.txt`; folders and extension-less names just append it), a
  **replace** pair (a *from* and a *to* substring) that rewrites each row's
  name in place, and an **undo** that steps the last change back — every
  stamping undoable. Nothing is sent until **Proceed**: every row whose name
  actually changed is renamed with a WebDAV `MOVE` within the same folder
  (`Overwrite: F`, so an existing target is reported — "N of M could not be
  renamed (a name may already exist)" — instead of clobbered), and the dialog
  stays open on any failure so the names can be fixed and retried. Like
  move/copy it rides the same permission-checked, audited `MOVE`.
- **Move and copy: a destination picker plus pre-flight conflict
  resolution.** Move and copy first ask where, through an **interactive
  directory picker** — a modal that browses the share with on-demand
  `PROPFIND Depth: 1`, the same gate-permission-checked request the listing
  itself uses, so there is no new server-side surface and nothing outside your
  rights is ever listed. Once a destination is chosen nothing is sent blind:
  a **full-depth scan** (`PROPFIND Depth: infinity`) of the destination — and,
  for each selected folder, of both sides — compares source against target, and
  if anything collides a **resolve-conflicts** dialog opens listing every clash
  as one row with two editable name fields stacked on separate lines — the
  *existing* name and the *incoming* name, both pre-filled with the colliding
  name. Editing either field is that row's resolution (a row counts as resolved
  once its two fields differ), and **New as duplicate** / **Backup existing**
  are global buttons that fill every row at once — the incoming becomes a
  deterministic `<stem>_copy<ext>`, or the existing a `<stem>_bkp<ext>`.
  **Overwrite** and **Skip** apply only to rows you have not touched and sit on
  the bottom row, which gives way to **Proceed** the moment every row is
  resolved; **Undo** resets every field back to the original name. Nothing
  reaches the server until you have decided each clash.
  This matters because a folder `COPY`/`MOVE` cannot *merge* — `Overwrite: T`
  would replace the destination folder wholesale — so a colliding folder is
  **decomposed into its files** and each resolved individually; after a
  decomposed MOVE the source folders it emptied are removed best-effort
  (deepest first), so the result still looks like one atomic move. Otherwise
  each item is one ordinary `MOVE`/`COPY` chained sequentially, with progress
  reported in the bottom-bar transfer notifications. All of these are gated on
  the same `resolve_permission` "rw" check as upload, so the UI never offers an
  operation the gate would 403, and the gate permission-checks and audits each
  request exactly as for any other WebDAV client.
- **Drag-and-drop upload with bottom-bar transfer notifications.** Each file is
  a plain WebDAV `PUT` to the folder being viewed, so the 403 boundary and the
  audit log cover it with no new server-side surface. Before anything is sent,
  one `PROPFIND Depth: 1` of the destination turns every existing name into a
  conflict row in the same **resolve-conflicts** dialog move and copy use —
  backup-existing moves the existing file aside (`MOVE`, `Overwrite: F`) and
  then PUTs the incoming bytes, while overwrite / skip / rename mirror the
  move/copy semantics. Non-conflicting PUTs carry `Overwrite: F`, so a name
  created between the scan and the PUT is reported (412) rather than
  clobbered, and a failed scan aborts the batch instead of guessing. The
  affordance is rendered only in a folder that resolves read-write, so it
  never appears where a `PUT` would be refused. Folder drops and the
  *upload folder* button decompose the tree client-side into the same
  per-file PUTs: a fresh folder name is `MKCOL`'d first, a folder colliding
  with an existing one is compared file-by-file with a full-depth scan, and
  a folder colliding with a file gets a structural row (backup by `MOVE`,
  then `MKCOL`). Dot-files inside a dropped folder are uploaded too — unlike
  move/copy, which skip dot-paths, the local folder is fully visible to the
  browser, so nothing is silently dropped. One browser caveat: Firefox for
  Android crashes when it streams a `webkitdirectory`-picked file over XHR,
  even though a single large file via the plain picker — and Chrome with the
  folder — both work, so a warning, shown only to a Firefox-on-Android user
  agent, points at Chrome or the plain picker instead of letting the tab die.
- **Download — a folder button and a selection icon.** The toolbar's
  **download folder** button always zips the whole folder and deliberately
  ignores the selection, so browsing or selecting never changes what it
  downloads. A download icon on the pinned edit row (right of copy, left of
  the ×) downloads just the selection, and is disabled while the selection is
  empty. A single selected *file* is the exception and is streamed on its own
  rather than zipped, labelled `Content-Disposition: attachment` (with an
  RFC 5987 `filename*` for non-ASCII names) so the browser **saves** it instead
  of opening it — a `download` attribute is ignored cross-origin and a synthetic
  click carries no user activation, so the attachment header is the only
  authoritative save signal. Both entry points POST to the `?download=1`
  path — the folder button sends an empty body — and the server picks
  plain-file or ZIP. A selection's URL carries one extra query the server
  ignores (it reads the body): `&item=<name>` for a single file, `&sel=1`
  for a bundle — only a URL uniquifier, because Firefox for Android tracks
  downloads per URL and would otherwise conflate a selection with the folder
  ZIP and re-prompt "download <name> again?". wsgidav has no
  archive support, and the
  service's `/tmp` is a RAM-backed tmpfs, so a temp archive would buffer the
  whole selection in
  memory (`public/` alone is 6.9 GiB); the ZIP is instead assembled **on the
  fly in the response stream** — a hand-rolled streaming writer that holds only
  the central directory in memory and deflates file data in 64 KiB pieces. The
  selection rides in the **POST body** (one name per field) rather than the
  URL, so there is no length ceiling. A ZIP reads the filesystem directly and
  would bypass the gate, so every entry is re-checked with `resolve_permission`
  before being added: a guest's download contains only `public/`, never anyone
  else's folder. Symlinks are skipped (the provider doesn't follow them) and
  `.folder_metadata/` is never included. Because a download only *reads*, the
  gate classifies the `POST` as a read through a predicate the listing shares:
  it needs no write privilege and is **never audited**, so — unlike the write
  operations above — the download button appears in **every** folder.
- **Thumbnails** in the grid view — for images, videos, PDFs and office
  documents — from the reconciler's `thumbs/`; the table view uses type icons.
  Images are thumbnailed directly by Pillow; videos get a poster frame
  sampled a fifth of the way in (ffmpeg), PDFs their first page (pdftoppm)
  and office documents a LibreOffice-rendered first page. Each renderer is
  optional: a file whose renderer is missing, or that fails to render, falls
  back to its type icon exactly as an unthumbnailed image does. Both views
  sort through the same server-side, URL-driven control: a **sort bar** (name
  / size / date) in the toolbar, plus the table's clickable column headers on
  wide screens.
- **Notifications.** Every upload, move or copy batch produces one
  notification stacked in the bottom bar above the path. While it runs, each
  file (or item) in the batch gets its own row — the name on the left, its live
  status on the right: a percentage while it transfers, then done, failed (with
  the reason) or skipped once it settles — so already-processed files stay
  visible instead of being overwritten. A counter in the header counts the batch
  off ("2/24"); it is hidden when the total is unknown and disappears once the
  notice finishes. The rows live in a capped, scrolling area, so a long batch
  cannot swallow the bar. When the batch finishes the notice carries the summary
  — "Uploaded 3 files", "0 moved, 1 failed" — and becomes closable with its ×
  button; a cancelled batch reads "cancelled". Delete, mkdir and rename report
  here as well, each as a single notice: a delete or rename batch collapses to
  "Deleted 3 items" or "2 of 5 could not be renamed", and a failed folder
  creation says why ("a folder with that name already exists"). The dialog
  closes once the action settles, so the result is always on screen. This stack
  is the single home for action status — the old top-bar status text, the
  in-dialog rename status line and the floating bottom-right tray are all gone.
- **In-place refresh after an action.** An upload, move, copy, delete or new
  folder no longer reloads the whole page. The view re-fetches its own URL and
  replaces the listing in place, so the transfer notifications — and the
  "Uploaded N files" / "Moved N items" summary they just produced — stay on
  screen instead of being wiped the instant the action finishes. After a batch
  upload or move/copy succeeds the re-fetch waits a second first: the per-item
  metadata triggers are fire-and-forget, so the settle lets the single
  background worker drain the queue the batch just filled, and the re-render
  lands with fresh sizes and thumbnails instead of placeholders (the re-fetch
  itself re-queues as a safety net).
- **Browsing never reloads the page.** Folder links, the up arrow, the
  breadcrumb, the sort headers, the view/hidden/theme toggles and the entry
  rows all navigate through a small hand-rolled history-API router: it fetches
  the new listing — the same permission-filtered HTML a full load would render
  — swaps it into the page and moves the address bar with `pushState`. Back and
  forward work as expected (each entry's scroll position is restored),
  ctrl/cmd/middle-click still opens a new tab, and a non-200 response (the
  gate's 403, say) falls back to a real page load so the boundary renders
  natively. The reason it exists: **browsing during an upload no longer kills
  it.** An in-flight `PUT` lives in the page's JS runtime, not the DOM, so
  swapping the listing leaves the batch — and its bottom-bar notifications —
  running. The router, the notification stack and the crumb bar's collapse state
  survive the swap; the rest of the page's scripts re-run against the fresh DOM.
  None of it is server-side: the gate, the audit log and the metadata triggers
  are untouched and no new endpoint is added.

Browsing, the `?hidden=1` toggle and the current sort are all carried in the
URL, so any view is linkable and refresh-stable.

### Clients

- **Dolphin / KDE**: add a placement →
  `webdav://boxxo.minuet-liberty.ts.net:8080/data/` (fallback
  `webdav://100.119.169.91:8080/data/`). Opens as a real folder; you see only
  the directories you're privileged for, and drag-drop upload works in `rw`
  directories. (The WebDAV KIO slave removes files in place, so no `.Trash-*`
  directory is ever involved — the problem the old sshfs mounts had.)
- **Browser**: `http://boxxo.minuet-liberty.ts.net:8080/data/` → a
  permission-aware HTML listing of what you can read (see
  [Web interface](#web-interface)); download works. Firefox cannot open a
  `webdav://` scheme, so the browser face is the `http://` view.
- **davfs2** (optional, NFS-like local folder): `mount -t davfs`.

## Verification

```sh
findmnt /data                          # /dev/nvme0n1p1 on /data, ext4, rw,noatime
ls -ld /data                           # drwxr-xr-x boxxo users ...
ls -ld /data/public /data/mika         # drwxrwxr-x boxxo users ...
systemctl status data-ownership data-layout wsgidav wsgidav-ipmap  # all active
cat /run/wsgidav/ip-map.json           # { "<ip>": { "user": ..., "login": ... }, ... }
cat /data/mika/.folder_metadata/size.json  # precomputed folder size (after the first reconciler run)
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/data/public/  # 200 (guest)
tail -n5 /home/boxxo/logs/webdav/webdav.log                             # audit trail
```

If `/data` is ever not boxxo-owned (e.g. the filesystem was recreated and the
service hasn't run yet), `sudo systemctl start data-ownership` re-asserts
ownership without a reboot. The `sftp@boxxo` account no longer exists — use
`boxxo@boxxo` (stock SFTP, serves boxxo's home) or WebDAV.
