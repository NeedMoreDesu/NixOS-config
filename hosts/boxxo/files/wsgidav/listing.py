"""Listing — the read-only web interface for the boxxo ``/data`` share.

This middleware replaces ``wsgidav.dir_browser.WsgiDavDirBrowser`` in the
``middleware_stack`` (same position: after the ``TailscaleIdentity`` gate,
before ``RequestResolver``). It renders a directory listing as a small,
self-contained HTML page — the CSS and a couple of lines of JavaScript are
inlined, so there is no asset routing, no template engine and no extra
dependency (one small response per page; appropriate for a tailnet-only tool).

Why not keep the stock dir_browser (verified against wsgidav 4.4.1):

- its template has no ``<meta viewport>`` and a fixed table → unusable on a
  phone;
- ``response_trailer`` / ``show_user`` default to true, so every page footer
  leaks the exact server version (``WsgiDAV/4.4.1``) and prints a misleading
  ``Authenticated user … realm: "None" … access: read-write`` line (the realm
  is an HTTPAuthenticator concept we deliberately do not use; the "access"
  flag is the *provider* readonly flag, not the per-folder right);
- sizes render as raw ``2,097,152 Bytes`` and dates are hardcoded GMT;
- the listing is unfiltered, so a guest sees folders (``mika/``,
  ``goneweird/``) that would 403 — leaking that they exist.

What this page does differently:

- **Permission-aware.** Each child is run through ``resolve_permission`` — the
  *same* function the gate uses for its 403 decision — so the listing can
  never show a folder the gate would refuse, and never leaks that it exists.
  The 403 remains the security boundary; this only stops *showing* what would
  be denied. Root-only entries (``lost+found``) are not in anyone's folder
  rules, so they are hidden for everyone. The same filter is applied to
  ``PROPFIND`` responses -- how WebDAV clients such as Dolphin
  enumerate a share -- so a mounted view never shows entries the HTML view
  hides either.
- **Identity hand-off.** The gate stashes the resolved identity in
  ``environ["tailscale.identity"]``; this middleware reads it (no duplicated
  cache or ip→user→folders logic). If it is ever missing the page falls back
  to the guest view (public only) rather than leaking.
- **Modern, minimal, mobile-friendly.** viewport meta + responsive layout,
  dark by default with a light toggle, human-readable sizes (KiB/MiB),
  directories colour-highlighted with a trailing ``/`` (no Type column),
  clickable breadcrumb, whole-row click targets, dates as ``30 Dec 2026 16:57``
  (``<time datetime>`` upgraded to the viewer's locale/timezone by a few lines
  of progressive-enhancement JS; on phones the date moves under the name), and
  hidden (dot) entries behind a ``?hidden=1`` toggle, click-to-sort columns
  and per-file-type icons (all server-rendered, zero JS). No version, realm
  or generator string is emitted anywhere.
- **Client-side navigation.** Browsing is a History-API SPA: folder,
  breadcrumb, sort, view and hidden links fetch the target URL and swap the
  body in place, pushing the URL onto the history stack, so back/forward work
  exactly as they did with full page loads — and an upload in flight survives
  browsing, because the document (and its XHRs) is never torn down. The live
  transfer stack (``#crumbbar``) is carried across the swap; without JS every
  entry remains a plain link and full page loads still work.

The module imports nothing from wsgidav (only the stdlib and the sibling
``resolve_permission``), so it can be unit-tested standalone; WsgiDAV only
needs the class to be importable and honour the
``(wsgidav_app, next_app, config)`` / ``(environ, start_response)`` contract.
"""

import json
import logging
import os
import struct
import xml.etree.ElementTree as ET
import zlib
from datetime import datetime, timezone
from html import escape
from urllib.parse import quote, parse_qs, unquote, urlencode

import metadata_trigger  # beside this file; deduped queue + worker for --refresh
from tailscale_identity import resolve_permission, is_download_request

logger = logging.getLogger("wsgidav.listing")

# wsgidav serialises PROPFIND multistatus with the "D" prefix bound to the DAV
# namespace; register it so a re-serialised (filtered) body keeps that prefix.
ET.register_namespace("D", "DAV:")
_DAV_RESPONSE = "{DAV:}response"
_DAV_HREF = "{DAV:}href"
_DAV_MULTISTATUS = "{DAV:}multistatus"

# Mirrors tailscale_identity.DEFAULT_WORLD_WRITABLE; the listing only needs it
# to hand resolve_permission the same inputs the gate uses.
DEFAULT_WORLD_WRITABLE = ("public/inbox",)
# Folders used when the gate's identity hand-off is missing (defensive): the
# guest view, so a misconfiguration degrades to "public only", never a leak.
GUEST_FOLDERS = {"public": "ro"}

# Feather-style inline icons (stroke = currentColor, so they pick up the link
# colour). Kept tiny and dependency-free.
ICON_DIR = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><path d="M3 7a2 2 0 0 1 2-2h4l2 2h8'
    'a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/></svg>'
)
ICON_FILE = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><path d="M14 3H7a2 2 0 0 0-2 2v14'
    'a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z"/><path d="M14 3v5h5"/></svg>'
)
ICON_UP = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><path d="M12 19V5"/>'
    '<path d="M5 12l7-7 7 7"/></svg>'
)
# The edit-row download control: the same Feather-style download glyph (tray +
# down-arrow) as the rest of the family; stroke = currentColor.
ICON_DOWNLOAD = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><path d="M21 15v4a2 2 0 0 1-2 '
    '2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/>'
    '<line x1="12" y1="15" x2="12" y2="3"/></svg>'
)

# UI chrome icons for the header toggles (view / hidden / theme). Same Feather
# style as the file icons so they read as one family; stroke = currentColor so
# they pick up the button colour and brighten on hover.
ICON_GRID = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><rect x="3" y="3" width="7" '
    'height="7"/><rect x="14" y="3" width="7" height="7"/><rect x="14" y="14" '
    'width="7" height="7"/><rect x="3" y="14" width="7" height="7"/></svg>'
)
ICON_LIST = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><line x1="8" y1="6" x2="21" '
    'y2="6"/><line x1="8" y1="12" x2="21" y2="12"/><line x1="8" y1="18" '
    'x2="21" y2="18"/><line x1="3" y1="6" x2="3.01" y2="6"/>'
    '<line x1="3" y1="12" x2="3.01" y2="12"/><line x1="3" y1="18" '
    'x2="3.01" y2="18"/></svg>'
)
ICON_EYE = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><path d="M1 12s4-8 11-8 11 8 11 '
    '8-4 8-11 8-11-8-11-8z"/><circle cx="12" cy="12" r="3"/></svg>'
)
ICON_EYE_OFF = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><path d="M17.94 17.94A10.07 '
    '10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94M9.9 4.24A9.12 '
    '9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19m-6.72-1.07a3 3 0 1 '
    '1-4.24-4.24"/><line x1="1" y1="1" x2="23" y2="23"/></svg>'
)
# The theme toggle carries both icons; CSS shows the one matching the current
# theme (see the #theme-toggle rules in the stylesheet), so no JS is needed to
# swap it and it is correct before first paint.
ICON_SUN = (
    '<svg class="ic ic-sun" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="5"/>'
    '<line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/>'
    '<line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" '
    'x2="19.78" y2="19.78"/><line x1="1" y1="12" x2="3" y2="12"/>'
    '<line x1="21" y1="12" x2="23" y2="12"/><line x1="4.22" y1="19.78" '
    'x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/></svg>'
)
ICON_MOON = (
    '<svg class="ic ic-moon" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><path d="M21 12.79A9 9 0 1 1 '
    '11.21 3 7 7 0 0 0 21 12.79z"/></svg>'
)

# The path bar's hide/show control: a right chevron while the bar is open and
# a left chevron once it is collapsed. The CSS swaps between the pair off
# .crumbbar's .collapsed state, the same way the theme toggle swaps sun/moon.
ICON_CHEVRON_RIGHT = (
    '<svg class="ic ic-open" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><polyline points="9 6 15 12 9 18"/></svg>'
)
ICON_CHEVRON_LEFT = (
    '<svg class="ic ic-closed" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><polyline points="15 6 9 12 15 18"/></svg>'
)

# File-type icons, chosen server-side from the filename extension (a MIME
# lookup would need the provider's environ and a type table; the extension is
# right here and dependency-free). Anything unrecognised falls back to the
# generic file icon above.
ICON_IMAGE = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><rect x="3" y="3" width="18" '
    'height="18" rx="2" ry="2"/><circle cx="8.5" cy="8.5" r="1.5"/>'
    '<path d="M21 15l-5-5L5 21"/></svg>'
)
ICON_VIDEO = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><path d="M23 7l-7 5 7 5V7z"/>'
    '<rect x="1" y="5" width="15" height="14" rx="2" ry="2"/></svg>'
)
ICON_AUDIO = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><path d="M9 18V5l12-2v13"/>'
    '<circle cx="6" cy="18" r="3"/><circle cx="18" cy="16" r="3"/></svg>'
)
ICON_ARCHIVE = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><polyline points="21 8 21 21 3 '
    '21 3 8"/><rect x="1" y="3" width="22" height="5"/>'
    '<line x1="10" y1="12" x2="14" y2="12"/></svg>'
)
ICON_CODE = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><polyline points="16 18 22 12 '
    '16 6"/><polyline points="8 6 2 12 8 18"/></svg>'
)
ICON_TEXT = (
    '<svg class="ic" viewBox="0 0 24 24" width="1em" height="1em" fill="none" '
    'stroke="currentColor" stroke-width="2" stroke-linecap="round" '
    'stroke-linejoin="round" aria-hidden="true"><path d="M14 2H6a2 2 0 0 0-2 2v16'
    'a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><polyline points="14 2 14 8 20 8"/>'
    '<line x1="16" y1="13" x2="8" y2="13"/>'
    '<line x1="16" y1="17" x2="8" y2="17"/></svg>'
)

# extension -> icon category; the category then picks the SVG above.
ICON_BY_EXT = {
    # images
    "jpg": "image", "jpeg": "image", "png": "image", "gif": "image",
    "webp": "image", "svg": "image", "bmp": "image", "ico": "image",
    "avif": "image", "tiff": "image", "tif": "image",
    # video
    "mp4": "video", "mkv": "video", "webm": "video", "mov": "video",
    "avi": "video", "m4v": "video", "wmv": "video", "flv": "video",
    # audio
    "mp3": "audio", "flac": "audio", "wav": "audio", "ogg": "audio",
    "m4a": "audio", "aac": "audio", "opus": "audio", "wma": "audio",
    # archives
    "zip": "archive", "tar": "archive", "gz": "archive", "bz2": "archive",
    "xz": "archive", "7z": "archive", "rar": "archive", "tgz": "archive",
    # code
    "py": "code", "js": "code", "ts": "code", "nix": "code", "sh": "code",
    "c": "code", "cpp": "code", "h": "code", "rs": "code", "go": "code",
    "rb": "code", "java": "code", "html": "code", "css": "code",
    "json": "code", "yaml": "code", "yml": "code", "toml": "code",
    # text / documents (pdf and office docs render with the document icon)
    "txt": "text", "md": "text", "log": "text", "csv": "text",
    "pdf": "text", "doc": "text", "docx": "text", "odt": "text",
}
_TYPE_ICONS = {
    "image": ICON_IMAGE,
    "video": ICON_VIDEO,
    "audio": ICON_AUDIO,
    "archive": ICON_ARCHIVE,
    "code": ICON_CODE,
    "text": ICON_TEXT,
}


def _ext_of(name):
    """Lowercase filename extension without the dot, or ``\"\"`` when absent.

    A leading dot (``.bashrc``) is a hidden file, not an extension, and a
    trailing dot (``file.``) is not an extension either; both give ``\"\"``.
    """
    dot = name.rfind(".")
    if dot <= 0 or dot == len(name) - 1:
        return ""
    return name[dot + 1:].lower()


def _icon_for(name):
    """Inline-SVG icon for a file, by extension; the generic file icon if unknown."""
    return _TYPE_ICONS.get(ICON_BY_EXT.get(_ext_of(name), ""), ICON_FILE)

# Inline favicon (a folder), so the page needs no extra request and 404s nothing.
FAVICON = (
    "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'%3E"
    "%3Cpath fill='%2358a6ff' d='M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 "
    "1-2 2H5a2 2 0 0 1-2-2z'/%3E%3C/svg%3E"
)

CSS = """
:root{
  --bg:#0d1117; --surface:#161b22; --fg:#e6edf3; --muted:#7d8590;
  --border:#30363d; --hover:#161b22; --accent:#58a6ff; --dir:#79c0ff;
  --selbg:rgba(56,139,253,.15);
}
[data-theme="light"]{
  --bg:#ffffff; --surface:#f6f8fa; --fg:#1f2328; --muted:#59636e;
  --border:#d1d9e0; --hover:#f6f8fa; --accent:#0969da; --dir:#0550ae;
  --selbg:rgba(9,105,218,.1);
}
*{box-sizing:border-box}
html{-webkit-text-size-adjust:100%}
body{
  margin:0; background:var(--bg); color:var(--fg);
  font:15px/1.55 system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif;
}
/* Top breathing room on desktop; the phone media query below resets it to 0
   because there the toolbar reads as the page edge. */
.wrap{max-width:60rem; margin:0 auto; padding:.75rem 1rem 4rem}
.crumbs{font-size:1rem; word-break:break-word}
.crumbs a{color:var(--accent); text-decoration:none}
.crumbs a:hover{text-decoration:underline}
.crumbs .sep{color:var(--muted); margin:0 .4rem}
.crumbs .cur{color:var(--fg); font-weight:600}
/* The path bar pinned to the bottom of the viewport — the most reachable spot
   on a phone. It stacks transfer notifications above the breadcrumb and the
   bar's own hide/show control at the far right. Collapsing clears the whole
   bar — background, border and contents — leaving just that control, whose
   ring doubles as the notification status light. Fixed rather than sticky so
   it holds the exact same spot at the bottom of the screen at any scroll
   position or page length; the listing reserves clearance for it through
   .wrap's bottom padding. Centred on the same 60rem column as the content so
   the bar's edges line up with the list's. */
.crumbbar{position:fixed; bottom:0; left:0; right:0; z-index:10; display:flex;
  flex-direction:column; gap:.4rem; max-width:60rem; margin:0 auto;
  background:var(--bg); border-top:1px solid var(--border); padding:.5rem 1rem}
/* The stack is capped so a long run of batches cannot swallow the screen;
   past the cap it scrolls, and start() keeps the newest notice in view. */
.notiflist{display:flex; flex-direction:column; gap:.3rem; max-height:38vh;
  overflow-y:auto}
.notiflist:empty{display:none}
/* A hairline under the stacked notices — but only when there are notices;
   :empty hides the list and this rule alike. It sits on the list itself so it
   survives the edit row being spliced in between the notices and the path
   row. */
.notiflist:not(:empty){border-bottom:1px solid var(--border);
  padding-bottom:.4rem}
.crumbrow{display:flex; align-items:center; gap:.5rem}
.crumbbar .crumbs{flex:1; min-width:0}
.bar-actions{display:flex; align-items:center; gap:.35rem; margin-left:auto}
.crumbbar #crumb-toggle{margin-left:auto; font-size:2em}
/* Collapsed: the bar steps aside — no strip, no border — and only the
   restore control remains. It keeps the expanded bar's padding so the
   button sits in exactly the same spot it occupied as ">", and gets a
   surface chip of its own so it never reads as a bare floating glyph.
   It also doubles as the notification status light: a grey ring while
   idle, amber while a transfer is live, red once something has failed. The
   manager sets data-notify on the bar to drive the ring colour. Expanded,
   the toggle carries no ring — the notices are right there to read. */
.crumbbar.collapsed{background:transparent; border-top-color:transparent}
.crumbbar.collapsed .crumbs{display:none}
.crumbbar.collapsed #crumb-toggle{background:var(--surface);
  outline:2px solid var(--muted); outline-offset:0}
.crumbbar.collapsed[data-notify="live"] #crumb-toggle{outline-color:#d29922}
.crumbbar.collapsed[data-notify="error"] #crumb-toggle{outline-color:#f85149}
#crumb-toggle .ic{display:none}
.crumbbar:not(.collapsed) #crumb-toggle .ic-open{display:block}
.crumbbar.collapsed #crumb-toggle .ic-closed{display:block}
.crumbbar.collapsed .notiflist{display:none}
/* Collapsed means minimal: the edit row steps aside with the rest of the
   bar's contents (it returns when the bar is expanded again). */
.crumbbar.collapsed .toolbar-edit{display:none}
/* One compact notice per transfer, stacked above the path. The message line
   carries the status — the current file and its percentage while running, the
   result once finished — and the thin bar below tracks the current file's
   upload. A notice is only closable after it has finished. */
.notif{display:flex; flex-direction:column; gap:.25rem;
  background:var(--surface); border:1px solid var(--border);
  border-radius:.4rem; padding:.35rem .55rem}
.notiftop{display:flex; align-items:center; gap:.5rem}
.notifmsg{flex:1; min-width:0; font-size:.8rem; color:var(--fg);
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis}
.notif.ok .notifmsg{color:#3fb950}
.notif.bad .notifmsg{color:#f85149}
.notifclose{flex-shrink:0; font:inherit; line-height:1; cursor:pointer;
  border:none; background:none; color:var(--muted); font-size:1.05rem;
  padding:0 .15rem}
.notifclose:hover{color:var(--fg)}
.notifbar{height:.25rem; border-radius:.15rem; background:var(--border);
  overflow:hidden}
.notifbarfill{height:100%; width:0; background:var(--accent);
  transition:width .15s}
.notif.ok .notifbar,.notif.bad .notifbar,.notif.done .notifbar{display:none}
/* Batch counter in the header ("2/24"); hidden once the notice finishes —
   the summary line then says it better. */
.notifcount{flex-shrink:0; font-size:.75rem; color:var(--muted);
  font-variant-numeric:tabular-nums}
.notif.ok .notifcount,.notif.bad .notifcount,.notif.done .notifcount{display:none}
/* Per-file rows. Capped so a long batch cannot swallow the bar; the active
   row is scrolled into view as it progresses. position:relative anchors the
   offsetTop maths in showRow(). */
.notifrows{display:flex; flex-direction:column; gap:.1rem; position:relative;
  max-height:9rem; overflow-y:auto}
.nrow{display:flex; align-items:center; gap:.5rem; font-size:.75rem;
  color:var(--muted)}
.nrowname{flex:1; min-width:0; overflow:hidden; text-overflow:ellipsis;
  white-space:nowrap}
.nrowstatus{flex-shrink:0; font-variant-numeric:tabular-nums}
.nrow.run .nrowstatus{color:var(--accent)}
.nrow.ok .nrowstatus{color:#3fb950}
.nrow.bad .nrowstatus{color:#f85149}
.who{color:var(--muted); font-size:.85rem; white-space:nowrap}
.who b{color:var(--fg); font-weight:600}
.iconbtn{display:inline-flex; align-items:center; justify-content:center;
  color:var(--muted); background:none; border:none; cursor:pointer;
  padding:.3rem; border-radius:6px}
.iconbtn:hover{color:var(--accent)}
.iconbtn .ic{opacity:1}
/* The theme toggle shows the mode it will switch *to*: the sun while dark
   (click for light), the moon while light. Pure CSS keyed off the same
   data-theme the theme script sets, so it is correct before first paint. */
#theme-toggle .ic{display:none}
[data-theme="dark"] #theme-toggle .ic-sun{display:block}
[data-theme="light"] #theme-toggle .ic-moon{display:block}
/* table-layout:fixed so the column split is the same in every browser:
   the name column absorbs the leftover width, size/date keep a content-sized
   column. Auto layout hands the slack out differently per engine (Chromium
   spreads it over all columns, some engines give it all to the first), which
   made the desktop table look differently wrong depending on the browser. */
table{width:100%; table-layout:fixed; border-collapse:collapse; margin-top:.25rem}
th{
  text-align:left; color:var(--muted); font-weight:600; font-size:.72rem;
  text-transform:uppercase; letter-spacing:.05em; padding:.6rem .75rem;
  border-bottom:1px solid var(--border);
}
/* Sort headers are links, but must read as part of the header, not as a
   default-blue hyperlink: inherit the muted header colour, accent on hover. */
th a{color:inherit; text-decoration:none}
th a:hover{color:var(--accent)}
/* Mobile-only sort bar (styled in the media query below): hidden on desktop,
   where the sortable <th> headers already provide this. */
.sortbar{display:none}
td{padding:.25rem .75rem; border-bottom:1px solid var(--border); vertical-align:middle}
tbody tr:hover td{background:var(--hover)}
tbody tr.selected td{background:var(--selbg)}
tbody tr.rowlink{cursor:pointer}
/* Leading selection column: hugs its checkbox so it costs no horizontal space.
   Hidden on phones together with nothing else — selection must stay reachable
   there, so only the size/date columns drop out (see the media query). */
th.selcell,td.selcell{width:2rem; padding-right:0}
.selcell .sel{cursor:pointer; accent-color:var(--accent); width:1.05rem;
  height:1.05rem; vertical-align:middle; margin:0}
td.size,th.size{text-align:right; white-space:nowrap; color:var(--muted);
  font-variant-numeric:tabular-nums; width:5.5rem}
td.date,th.date{text-align:right; white-space:nowrap; color:var(--muted);
  width:8rem}
td.name{word-break:break-word}
.meta{display:none}
/* List-view row: a 40x40 preview pinned to the left of the name — the real
   image thumbnail when the reconciler has written one
   (.folder_metadata/thumbs/), otherwise the type icon — with the date · size
   line stacked beside it. The name link is a flex row, so on phones — where
   .meta becomes visible and the text runs to two lines — the preview centres
   against the whole two-line block and reads as sitting to the left of both
   lines. */
.ticon{flex:0 0 auto; display:inline-flex; align-items:center;
  justify-content:center}
.ticon .ic{width:2.5rem; height:2.5rem}
.ticon .timg{width:2.5rem; height:2.5rem; object-fit:cover;
  border-radius:.25rem}
.ttext{display:flex; flex-direction:column; min-width:0}
a.file,a.dir{text-decoration:none; display:flex; align-items:center; gap:.6rem}
/* Block-level, not inline-flex: as an inline box the 40px icon sits on the
   text baseline and the line's descender space lands only *below* it, making
   the gap under the arrow ~1.5-2x the gap above. As a block the td's padding
   is the only space, symmetric top and bottom. */
a.up{text-decoration:none; display:flex; align-items:center; gap:.45rem}
a.file{color:var(--fg)}
a.file:hover{color:var(--accent); text-decoration:underline}
a.dir{color:var(--dir); font-weight:600}
a.dir:hover{text-decoration:underline}
a.up{color:var(--muted)}
a.up:hover{color:var(--accent)}
.ic{flex:0 0 auto; opacity:.9}
td.empty{color:var(--muted); font-style:italic; text-align:center; padding:1.5rem}
footer{
  margin-top:1rem; padding-top:.75rem; border-top:1px solid var(--border);
  color:var(--muted); font-size:.85rem; display:flex; gap:1.25rem; flex-wrap:wrap;
  align-items:center;
}
footer a,footer button{
  color:var(--accent); text-decoration:none; background:none; border:none;
  font:inherit; cursor:pointer; padding:0;
}
footer a:hover,footer button:hover{text-decoration:underline}
footer .count{margin-right:auto}
@media (max-width:40rem){
  body{font-size:16px}
  .wrap{padding:0 .5rem 4rem}
  .crumbbar{padding-left:.5rem; padding-right:.5rem}
  /* Size/Modified don't fit on a phone, so their metadata moves into each
     row's .meta line. The whole <thead> goes with them — its sort links would
     be stranded — and .sortbar below becomes the only sort control. */
  thead{display:none}
  td.size,td.date{display:none}
  /* With the thead hidden, the table's top margin lands between the toolbar's
     border-bottom and the up-arrow row instead of above a header — leaving the
     gap above the arrow ~1.4x the gap below it. Zero it so the row's own
     padding is what centres the glyph between the two dividers. */
  table{margin-top:0}
  .meta{display:block;color:var(--muted);font-size:.8rem;margin-top:.2rem;
    font-variant-numeric:tabular-nums}
  td,th{padding:.25rem .5rem}
  .sortbar{display:flex; flex-wrap:wrap; align-items:center; gap:.3rem .9rem;
    padding:.65rem 0; border-bottom:1px solid var(--border);
    color:var(--muted); font-size:.8rem}
  .sortbar .lbl{text-transform:uppercase; letter-spacing:.05em}
  .sortbar a{color:var(--muted); text-decoration:none; white-space:nowrap}
  .sortbar a:hover{color:var(--accent)}
  .sortbar a.active{color:var(--fg); font-weight:600}
}
"""

# Grid view (?ui=grid): a grid of cards instead of a table. Appended after the
# base CSS, so it reuses the same custom properties; only the presentation
# differs — the data, permission filtering and sorting are identical. Most of
# this block is shared chrome (toolbar, modals, dropzone) that both views
# emit; the card/grid rules only apply where those elements exist.
GRID_CSS = """
.grid{display:grid; grid-template-columns:repeat(auto-fill,minmax(9.5rem,1fr));
  gap:.75rem; padding:.9rem 0}
.card{position:relative; border:1px solid var(--border); border-radius:.5rem;
  background:var(--surface); overflow:hidden;
  transition:border-color .12s, box-shadow .12s}
.card:hover{border-color:var(--accent)}
.card.selected{border-color:var(--accent); box-shadow:0 0 0 1px var(--accent)}
.card.up{background:transparent; border-style:dashed}
.cardlink{display:flex; flex-direction:column; color:inherit;
  text-decoration:none; padding:.8rem .8rem .9rem}
.thumb{display:flex; align-items:center; justify-content:center; height:6rem;
  margin-bottom:.55rem; color:var(--muted)}
.thumb .ic{width:2.6rem; height:2.6rem}
.thumb .timg{max-width:100%; max-height:6rem; object-fit:contain;
  border-radius:.25rem}
.cname{font-weight:600; word-break:break-word; line-height:1.3}
.card.dir .cname{color:var(--dir)}
.cmeta{color:var(--muted); font-size:.75rem; margin-top:.3rem;
  font-variant-numeric:tabular-nums}
.cmeta .cdate,.cmeta .csize{display:block}
.selhit{position:absolute; top:0; left:0; z-index:2; width:2.5rem;
  height:2.5rem; cursor:pointer}
.card .sel{position:absolute; top:.5rem; left:.5rem;
  width:1.05rem; height:1.05rem; cursor:pointer; accent-color:var(--accent)}
/* Entries behave like app tiles: a long press selects them (edit mode)
   instead of raising the browser's text-selection handles or link callout. */
.card,tbody tr[data-href]{-webkit-touch-callout:none;-webkit-user-select:none;
  user-select:none}
.toolbar{display:flex; align-items:center; gap:.75rem; flex-wrap:wrap;
  padding:.65rem 0; border-bottom:1px solid var(--border); font-size:.85rem}
.toolbar .spacer{margin-left:auto}
.toolbar label{display:flex; align-items:center; gap:.4rem; cursor:pointer;
  color:var(--muted)}
.selcount{color:var(--muted)}
/* Edit row: the select-all box and the running count sit at the left; the
   action buttons are pushed to the right as one group. */
#selall{width:1.05rem; height:1.05rem; cursor:pointer; flex:none;
  accent-color:var(--accent)}
.editbtns{display:flex; gap:.5rem; margin-left:auto}
/* Every control in the pinned edit row shares one explicit height so the row
   stays uniform and the two glyph buttons (download, ×) can be exact squares.
   Driving the row from a fixed height — not each button's own content — also
   stops the × button's larger 1rem glyph from dictating a taller row: on a
   phone its old padded height once stretched every neighbour to match. */
.crumbbar .toolbar-edit .editbtns button{height:2.05rem;
  display:inline-flex; align-items:center; justify-content:center}
/* The exit control at the rightmost of the edit row: a blue × that leaves
   edit mode (clearing the selection) without scrolling back up to Edit. The ID
   selector outranks the shared .toolbar button rule, so the accent border/text
   win; hover fills it. Its width equals the shared row height, so the button
   is a true square, with the × centred by the inline-flex box. */
#btn-exit-edit{font:inherit; cursor:pointer; border:1px solid var(--accent);
  border-radius:.375rem; background:var(--bg); color:var(--accent);
  padding:0; font-size:1rem; font-weight:700; width:2.05rem;
  display:inline-flex; align-items:center; justify-content:center}
#btn-exit-edit:hover{background:var(--accent); color:var(--bg)}
/* The edit-row download control: a square bordered button like its × neighbour
   (the ID selector outranks .toolbar button:not(.iconbtn)), holding just the
   download glyph centred in the square — its width equals the shared row
   height. refresh() keeps it disabled until something is selected, matching
   rename/move/delete/copy. */
#btn-dl-sel{padding:0; width:2.05rem; display:inline-flex; align-items:center;
  justify-content:center; line-height:1}
/* The pinned edit row carries six controls (rename/move/delete/copy, download and the
   × exit) beside the select-all box and the running count. On a phone they
   stay on one line only with tightened padding and gaps; otherwise .editbtns
   wraps to a second line, the bar grows taller than the clearance reserved for
   it, and the last rows hide behind it. The button/gap selectors carry enough
   specificity to outrank the base .toolbar rules regardless of source order.
   The glyph buttons need no padding tweak: their shared fixed height and width
   already pin them to a square at every viewport. */
@media (max-width:40rem){
  .crumbbar .toolbar-edit{gap:.4rem}
  .crumbbar .toolbar-edit .editbtns{gap:.4rem}
  .crumbbar .toolbar-edit .editbtns button{padding:.3rem .5rem}
}
.toolbar button:not(.iconbtn),.modalbtns button{font:inherit; cursor:pointer;
  border:1px solid var(--border); border-radius:.375rem; background:var(--bg);
  color:var(--fg); padding:.3rem .8rem}
.toolbar button:not(.iconbtn):hover,.modalbtns button:hover{
  border-color:var(--accent)}
.toolbar button:disabled{opacity:.45; cursor:default}
.toolbar button:disabled:hover{border-color:var(--border)}
button.danger{color:#f85149}
.toolbar button.danger:hover,.modalbtns button.danger:hover{border-color:#f85149}
/* The sort bar is the shared sort control, pinned into the toolbar and shown
   in every view — table included. Scoping under .toolbar lifts the base
   .sortbar display:none. The table's <th> links remain as a second,
   per-column affordance. */
.toolbar .sortbar{display:flex; flex-wrap:wrap; align-items:center;
  gap:.3rem .9rem}
.toolbar .sortbar .lbl{text-transform:uppercase; letter-spacing:.05em;
  color:var(--muted)}
.toolbar .sortbar a{color:var(--muted); text-decoration:none;
  white-space:nowrap}
.toolbar .sortbar a:hover{color:var(--accent)}
.toolbar .sortbar a.active{color:var(--fg); font-weight:600}
/* Two stacked toolbar rows: sort + view/theme toggles + identity, then the
   action buttons + Edit. The edit actions (select-all, count, rename, move,
   delete, copy) are not here — they ride in the pinned #crumbbar (styled
   under .crumbbar .toolbar-edit) so they stay reachable while the listing is
   scrolled. The edit row and the per-entry checkboxes stay hidden until Edit
   is on, so the default view is a browse toolbar; the Edit button glows while
   edit mode is active. */
.toolbar-top{border-bottom:none}
body:not(.editing) .toolbar-edit{display:none}
/* The edit row lives in the fixed bottom bar, above the path row and below
   the transfer notices: pinned, so the selection actions are one tap away at
   any scroll position. Compact padding to suit the bar; the .toolbar border
   below it separates it from the path row. */
.crumbbar .toolbar-edit{padding:.4rem 0}
/* Editing makes the bar taller (edit row + path row); reserve the extra
   clearance so the last entries are not hidden behind it. Measured: with the
   six controls the edit row keeps its buttons on one line down to ~384px, so
   the bar is ~111px and 8rem leaves a cushion. Narrower, the select-all box
   and count drop to a line of their own and the bar grows to ~141px, so
   reserve 10rem there to keep the last rows clear. */
body.editing .wrap{padding-bottom:8rem}
@media (max-width:24rem){
  body.editing .wrap{padding-bottom:10rem}
}
body:not(.editing) .selcell,
body:not(.editing) .selhit{display:none}
#btn-edit.active{border-color:var(--accent); color:var(--accent);
  box-shadow:0 0 9px -1px var(--accent)}
.empty{grid-column:1/-1; padding:2.5rem 1rem; text-align:center;
  color:var(--muted); font-style:italic}
.modal{position:fixed; inset:0; background:rgba(0,0,0,.55); z-index:20;
  display:flex; align-items:center; justify-content:center; padding:1rem}
.modal[hidden]{display:none}
.modalbox{background:var(--bg); border:1px solid var(--border);
  border-radius:.5rem; padding:1.25rem 1.25rem 1rem; max-width:24rem; width:100%}
.modalbox p{margin:.25rem 0}
.modalbox .warn{color:#f85149; font-size:.85rem}
.modalbtns{display:flex; justify-content:flex-end; gap:.5rem; margin-top:1.1rem}
.modalbox .hint{color:var(--muted); font-size:.85rem}
.modalbox code{background:var(--surface); border:1px solid var(--border);
  border-radius:.25rem; padding:0 .3rem; font-size:.85em}
.modalbox input[type="text"]{font:inherit; width:100%; box-sizing:border-box;
  margin:.3rem 0; padding:.4rem .6rem; border:1px solid var(--border);
  border-radius:.375rem; background:var(--bg); color:var(--fg)}
.modalbox input[type="text"]:focus{outline:none; border-color:var(--accent)}
.pickerpath{font-size:.85rem; color:var(--muted); word-break:break-all;
  margin:.4rem 0 .3rem; padding:.35rem .55rem; background:var(--surface);
  border:1px solid var(--border); border-radius:.375rem}
.pickerlist{max-height:13rem; overflow-y:auto; margin:.3rem 0;
  border:1px solid var(--border); border-radius:.375rem}
.pickerrow{display:block; width:100%; text-align:left; font:inherit;
  padding:.4rem .6rem; border:0; border-bottom:1px solid var(--border);
  background:var(--bg); color:var(--fg); cursor:pointer}
.pickerrow:last-child{border-bottom:0}
.pickerrow:hover{background:var(--surface); color:var(--accent)}
.pickerrow.up{color:var(--muted); font-style:italic}
.pickerempty{padding:.5rem .6rem; color:var(--muted); font-style:italic;
  font-size:.85rem}
.resolvelist{max-height:16rem; overflow-y:auto; margin:.4rem 0;
  border:1px solid var(--border); border-radius:.375rem}
.resolvebulk{display:flex; gap:.5rem; flex-wrap:wrap; margin:.5rem 0}
.resolvebulk button{font:inherit; font-size:.85rem; cursor:pointer;
  border:1px solid var(--border); border-radius:.375rem; background:var(--bg);
  color:var(--fg); padding:.3rem .8rem}
.resolvebulk button:hover{border-color:var(--accent)}
.resolverow{display:flex; flex-direction:column; align-items:stretch;
  gap:.45rem; padding:.5rem .6rem; border-bottom:1px solid var(--border)}
.resolverow:last-child{border-bottom:0}
.resolverow.resolved{background:var(--surface)}
.resolvefield-group{display:flex; align-items:center; gap:.5rem}
.resolvelabel{font-size:.72rem; text-transform:uppercase; letter-spacing:.04em;
  color:var(--muted); min-width:4.5rem; flex:none}
.modalbox input.resolvefield{flex:1; min-width:0; width:auto; margin:0;
  font:inherit; font-size:.85rem; padding:.3rem .5rem;
  border:1px solid var(--border); border-radius:.375rem; background:var(--bg);
  color:var(--fg)}
.modalbox input.resolvefield:focus{outline:none; border-color:var(--accent)}
/* Bulk-rename dialog: stacked affix/replace controls over a scrollable list
   of old-name -> new-name rows. Nothing is applied until Proceed. */
.renameaffix{display:flex; flex-direction:column; gap:.5rem; margin:.5rem 0}
.renameaffixrow{display:flex; gap:.5rem; align-items:center}
.renameaffix input[type="text"]{flex:1; min-width:4rem; width:auto; margin:0}
.renameaffix button{font:inherit; font-size:.85rem; cursor:pointer;
  border:1px solid var(--border); border-radius:.375rem; background:var(--bg);
  color:var(--fg); padding:.3rem .8rem; white-space:nowrap}
.renameaffix button:hover{border-color:var(--accent)}
.renamelist{max-height:16rem; overflow-y:auto; margin:.4rem 0;
  border:1px solid var(--border); border-radius:.375rem}
.renamerow{display:flex; align-items:center; gap:.5rem;
  padding:.4rem .6rem; border-bottom:1px solid var(--border)}
.renamerow:last-child{border-bottom:0}
.renameold{flex:0 1 auto; max-width:45%; color:var(--muted); font-size:.85rem;
  overflow:hidden; text-overflow:ellipsis; white-space:nowrap}
.renamearrow{flex:none; color:var(--muted)}
.modalbox input.renamenew{flex:1; min-width:0; width:auto; margin:0}
.dropzone{position:fixed; inset:0; z-index:30; background:rgba(0,0,0,.45);
  display:flex; align-items:center; justify-content:center; pointer-events:none}
.dropzone[hidden]{display:none}
.dropbox{background:var(--bg); border:2px dashed var(--accent);
  border-radius:.6rem; padding:1.5rem 2rem; text-align:center; line-height:1.6}
.dropbox b{color:var(--accent); word-break:break-all}
"""

# Theme: apply the saved choice before first paint (no flash), then the toggle
# button persists it. Dark is the default. ~10 lines, no dependencies.
JS_THEME = """
(function(){try{var t=localStorage.getItem('theme');
if(t)document.documentElement.dataset.theme=t;}catch(e){}})();
"""

JS_TOGGLE = """
(function(){var b=document.getElementById('theme-toggle');if(!b)return;
b.addEventListener('click',function(){var r=document.documentElement;
var n=r.dataset.theme==='dark'?'light':'dark';r.dataset.theme=n;
try{localStorage.setItem('theme',n);}catch(e){}});})();
"""

# The path bar's hide/show control: collapse the breadcrumb (leaving the
# control itself so the bar can be reopened) and flip the label to match.
JS_CRUMB = """
(function(){var bar=document.getElementById('crumbbar');
var b=document.getElementById('crumb-toggle');if(!bar||!b)return;
// The bar — and its collapsed state — survives SPA navigations while the
// toggle is re-rendered, so sync the fresh button to the current state.
function apply(c){
b.setAttribute('aria-expanded',c?'false':'true');
var l=c?'show path bar':'hide path bar';
b.title=l;b.setAttribute('aria-label',l);}
apply(bar.classList.contains('collapsed'));
b.addEventListener('click',function(){
apply(bar.classList.toggle('collapsed'));});})();
"""

# Progressive enhancement: upgrade every server-rendered timestamp to the
# viewer's own locale / timezone. Without JS the server-local fallback stays.
JS_TIME = """
(function(){var l=document.querySelectorAll('time[datetime]');
for(var i=0;i<l.length;i++){try{
var d=new Date(l[i].getAttribute('datetime'));
var f=new Intl.DateTimeFormat(undefined,{day:'numeric',month:'short',
year:'numeric',hour:'2-digit',minute:'2-digit',hour12:false});
var g={};f.formatToParts(d).forEach(function(p){g[p.type]=p.value;});
l[i].textContent=g.day+' '+g.month+' '+g.year+' '+g.hour+':'+g.minute;
}catch(e){}}})();
"""

# Listing interactivity, shared by the table and grid views: multi-select over
# the server-rendered entries, delete behind a confirm dialog, the edit-mode
# toggle, and (table) whole-row click targets. The entries and their data-href
# URLs are already in the HTML; this only tracks selection and issues WebDAV
# DELETEs — the gate permission-checks and audits each one, exactly as a manual
# client would. It finds the entries by [data-name] inside whichever listing
# container this view renders (#grid for the grid, <tbody> for the table), so
# the same code drives both. Entry clicks go through one delegated listener on
# the container, so they survive the in-place refresh swapping the container's
# contents. Without JS the page is still a browsable listing (the entries are
# links); only selection/acting/edit-mode is lost.
JS_LISTING = """
(function(){
var isGrid=!!document.getElementById('grid');
var listing=isGrid?document.getElementById('grid'):document.querySelector('tbody');
if(!listing)return;
var items=[];
var selall=document.getElementById('selall');
var count=document.getElementById('selcount');
var delbtn=document.getElementById('btn-delete');
var movebtn=document.getElementById('btn-move');
var copybtn=document.getElementById('btn-copy');
var renamebtn=document.getElementById('btn-rename');
var dlselbtn=document.getElementById('btn-dl-sel');
var modal=document.getElementById('modal-delete');
var deltitle=document.getElementById('del-title');
var delok=document.getElementById('del-ok');
var delcancel=document.getElementById('del-cancel');
var editbtn=document.getElementById('btn-edit');
function sels(){return items.filter(function(c){return c.querySelector('.sel').checked;});}
function refresh(){
  var n=sels().length;
  items.forEach(function(c){c.classList.toggle('selected',c.querySelector('.sel').checked);});
  count.textContent=n?String(n):'';
  delbtn.disabled=!n;
  if(renamebtn)renamebtn.disabled=!n;
  if(movebtn)movebtn.disabled=!n;
  if(copybtn)copybtn.disabled=!n;
  if(dlselbtn)dlselbtn.disabled=!n;
  var all=items.length>0&&n===items.length;
  selall.checked=all;selall.indeterminate=n>0&&!all;
}
function wireItems(){
  items=[].slice.call(listing.querySelectorAll('[data-name]'));
  items.forEach(function(c){c.querySelector('.sel').addEventListener('change',refresh);});
  if(!isGrid){var rs=listing.querySelectorAll('tr[data-href]');
    for(var i=0;i<rs.length;i++)rs[i].classList.add('rowlink');}
}
function refreshListing(){
  fetch(window.location.href,{cache:'no-store'}).then(function(r){return r.text();}).then(function(html){
    var doc=new DOMParser().parseFromString(html,'text/html');
    var nl=isGrid?doc.getElementById('grid'):doc.querySelector('tbody');
    if(nl)listing.innerHTML=nl.innerHTML;
    var nc=doc.querySelector('footer .count');
    var cc=document.querySelector('footer .count');
    if(nc&&cc)cc.textContent=nc.textContent;
    wireItems();
    refresh();
  },function(){window.location.reload();});
}
window.refreshListing=refreshListing;
wireItems();
selall.addEventListener('change',function(){
  items.forEach(function(c){c.querySelector('.sel').checked=selall.checked;});
  refresh();});
// One delegated click listener on the listing container: it survives the
// in-place refresh (which swaps the container's contents, dropping per-entry
// handlers) and drives both views. In edit mode a click selects instead of
// opening; browsing the grid opens through the card links, while browsing the
// table opens the whole row (clicks on its links act natively).
listing.addEventListener('click',function(ev){
  if(lpFired){lpFired=false;ev.preventDefault();ev.stopPropagation();return;}
  // ^ swallow the click that follows a fired hold: the entry is a link (the
  //   card link / the row's name link), so without preventDefault +
  //   stopPropagation the browser -- or the SPA router's document-level click
  //   handler -- would open the very entry the hold just selected.
  if(ev.target.closest('input'))return; // the checkbox toggles itself
  var editing=document.body.classList.contains('editing');
  if(isGrid){
    if(!editing)return; // browsing: the card link navigates natively
    var card=ev.target.closest('[data-name]');
    if(!card||!listing.contains(card))return;
    ev.preventDefault();
    var ccb=card.querySelector('.sel');
    if(ccb){ccb.checked=!ccb.checked;
      ccb.dispatchEvent(new Event('change',{bubbles:true}));}
    return;
  }
  var row=ev.target.closest('tr[data-href]');
  if(!row||!listing.contains(row))return;
  if(editing){
    if(!row.hasAttribute('data-name'))return; // the ".." row is not selectable
    ev.preventDefault();
    var rcb=row.querySelector('.sel');
    if(rcb){rcb.checked=!rcb.checked;
      rcb.dispatchEvent(new Event('change',{bubbles:true}));}
    return;
  }
  if(ev.target.closest('a,button,label,.selcell'))return;
  ev.preventDefault();
  if(window.__navGo)window.__navGo(row.getAttribute('data-href'));
  else window.location=row.getAttribute('data-href');
});
// Edit mode: reveal the selection controls (CSS keys off body.editing) and let
// a click pick entries rather than open them. Toggling off clears the
// selection so a stale count never lingers.
function setEditing(on){
  document.body.classList.toggle('editing',on);
  if(editbtn){
    editbtn.classList.toggle('active',on);
    editbtn.setAttribute('aria-pressed',on?'true':'false');
    editbtn.textContent=on?'Done':'Edit';
  }
  if(!on){
    items.forEach(function(c){var cb=c.querySelector('.sel');
      if(cb)cb.checked=false;});
    selall.checked=false;
    refresh();
  }
}
// Exposed so the rename / move / copy modules can leave edit mode once a
// batch has fully succeeded; a cancel or a partial failure keeps it on.
window.__setEditing=setEditing;
if(editbtn)editbtn.addEventListener('click',function(){
  setEditing(!document.body.classList.contains('editing'));
});
// The × at the rightmost of the pinned edit row is the explicit way out of
// edit mode (setEditing(false) also clears the selection) -- no need to scroll
// back up to the Edit button.
var exitEditBtn=document.getElementById('btn-exit-edit');
if(exitEditBtn)exitEditBtn.addEventListener('click',function(){
  setEditing(false);
});
// Long press (touch): holding an entry for ~half a second enters edit mode
// and selects it -- the quick way to start selecting on a phone, where there
// is no hover and Edit is another tap away. The hold swallows the click that
// follows it (so it neither navigates nor toggles the selection back off) and
// suppresses the context menu a touch hold would raise -- a desktop
// right-click keeps its menu (see lpTouch below). The text-selection half of
// this is the user-select CSS on the entries.
var lpTimer=null,lpFired=false,lpTouch=false;
function lpClear(){if(lpTimer){clearTimeout(lpTimer);lpTimer=null;}}
listing.addEventListener('touchstart',function(ev){
  lpTouch=true;lpFired=false; // a new touch always starts clean
  if(ev.touches.length!==1){lpClear();return;}
  var t=ev.target;
  if(!t.closest||t.closest('input,button')){lpClear();return;}
  var card=t.closest('[data-name]');
  if(!card||!listing.contains(card)){lpClear();return;}
  lpTimer=setTimeout(function(){
    lpTimer=null;lpFired=true;
    if(!document.body.classList.contains('editing'))setEditing(true);
    var cb=card.querySelector('.sel');
    if(cb&&!cb.checked){cb.checked=true;
      cb.dispatchEvent(new Event('change',{bubbles:true}));}
  },500);
},{passive:true});
listing.addEventListener('touchmove',function(){lpClear();},{passive:true});
listing.addEventListener('touchend',function(ev){
  if(lpFired)ev.preventDefault(); // suppress the click a fired hold raises
  lpClear();
},{passive:false});
listing.addEventListener('touchcancel',lpClear,{passive:true});
// Long press (mouse): the desktop equivalent of the touch hold above -- press
// and hold an entry for ~half a second to enter edit mode and select it, so
// selection doesn't require reaching for the Edit button first. Only the left
// button starts a hold; a drag of more than a few pixels cancels it and a quick
// press-release is just a click (the mouseup clears the pending timer). The
// fired hold sets lpFired so the click that follows is swallowed by the
// delegated click listener. A mouse press also means the next contextmenu is a
// desktop right-click, which keeps the browser's menu (lpTouch stays false).
var lpMouseTimer=null,lpMouseX=0,lpMouseY=0,lpHold=false;
function lpMouseClear(){if(lpMouseTimer){clearTimeout(lpMouseTimer);lpMouseTimer=null;}lpHold=false;}
listing.addEventListener('mousedown',function(ev){
  lpTouch=false;
  if(ev.button!==0){lpMouseClear();return;}
  var t=ev.target;
  if(!t.closest||t.closest('input,button')){lpMouseClear();return;}
  var card=t.closest('[data-name]');
  if(!card||!listing.contains(card)){lpMouseClear();return;}
  lpHold=true;lpFired=false;lpMouseX=ev.clientX;lpMouseY=ev.clientY;
  lpMouseTimer=setTimeout(function(){
    lpMouseTimer=null;
    if(!lpHold)return;
    lpFired=true;lpHold=false;
    if(!document.body.classList.contains('editing'))setEditing(true);
    var cb=card.querySelector('.sel');
    if(cb&&!cb.checked){cb.checked=true;
      cb.dispatchEvent(new Event('change',{bubbles:true}));}
  },500);
});
// A drag away from the press point cancels a hold that hasn't fired yet; the
// mouseup clears any pending timer so a quick click stays a click.
listing.addEventListener('mousemove',function(ev){
  if(!lpHold)return;
  if(Math.abs(ev.clientX-lpMouseX)>10||Math.abs(ev.clientY-lpMouseY)>10)
    lpMouseClear();
},{passive:true});
listing.addEventListener('mouseup',lpMouseClear,{passive:true});
listing.addEventListener('contextmenu',function(ev){
  if(lpTouch&&ev.target.closest&&ev.target.closest('[data-name]'))
    ev.preventDefault();
});
delbtn.addEventListener('click',function(){
  var n=sels().length;if(!n)return;
  deltitle.textContent='Delete '+n+' item'+(n===1?'':'s')+'?';
  // Reset any state left by a previous run (the delete/disable happens in the
  // ok handler below) so the buttons are always live when the dialog opens.
  delok.disabled=false;delcancel.disabled=false;
  modal.hidden=false;delok.focus();});
function closeModal(){modal.hidden=true;}
delcancel.addEventListener('click',closeModal);
modal.addEventListener('click',function(e){if(e.target===modal)closeModal();});
// Escape and the bfcache cleanup are installed once for the whole SPA
// lifetime (the document is never reloaded now, so a re-run per navigation
// would only accumulate listeners) and resolve their elements live, so they
// keep working after a navigation swaps the DOM.
if(!window.__escDel){window.__escDel=1;
document.addEventListener('keydown',function(e){
  if(e.key!=='Escape')return;
  var m=document.getElementById('modal-delete');
  if(m&&!m.hidden)m.hidden=true;});}
delok.addEventListener('click',function(){
  var targets=sels().map(function(c){return c.getAttribute('data-href').split('?')[0];});
  delok.disabled=true;delcancel.disabled=true;
  var note=window.Notify.start('Deleting\u2026');
  Promise.all(targets.map(function(u){
    return fetch(u,{method:'DELETE'}).then(function(r){return r.ok;},
      function(){return false;});
  })).then(function(res){
    var ok=res.filter(Boolean).length,fail=res.length-ok;
    if(fail){note.fail(fail+' of '+res.length+' could not be deleted');
      delok.disabled=false;delcancel.disabled=false;
      refreshListing();closeModal();return;}
    note.succeed('Deleted '+ok+' item'+(ok===1?'':'s'));
    setEditing(false); // the batch fully succeeded — leave edit mode
    refreshListing();
    closeModal(); // the deletes are done — close the confirm dialog
  });});
refresh();
window.__selRefresh=refresh;
// Browsers restore checkbox state on reload/back-navigate; the selection must
// not survive an action, so force it empty whenever the page is shown. One
// listener for the SPA's lifetime, resolving the entries and the latest
// refresh hook live (the page is never reloaded; only the DOM is swapped).
if(!window.__psSel){window.__psSel=1;
window.addEventListener('pageshow',function(){
  var ls=document.getElementById('grid');
  var box=ls||document.querySelector('tbody');
  if(!box)return;
  [].slice.call(box.querySelectorAll('.sel')).forEach(function(c){
    c.checked=false;});
  if(window.__selRefresh)window.__selRefresh();
});}
})();
"""


# Rich-view conflict-resolution dialog, shared by move/copy and upload: one
# row per clash with two editable name fields stacked on separate lines
# (existing / incoming, both pre-filled with the colliding name); editing a
# field resolves that row. Global "New as duplicate" / "Backup existing"
# buttons fill every row at once (<stem>_copy<ext> / <stem>_bkp<ext>), and
# "Undo" resets every field to the original name. The bottom row is Overwrite
# / Skip / Cancel while any row is unresolved and gives way to Proceed once
# every row is resolved, so nothing reaches the server until each clash is
# decided.
#
# The dialog knows nothing about what executes the plan: the caller passes
# {onApply, onClose} to open() and reads the resolved names back off the
# conflict objects afterwards (cf.row.existing.value / cf.row.incoming.value)
# — the modal stays in the DOM (hidden), so the rows survive close. Conflict
# objects come from makeConflict(); a kind of 'folderstruct' marks a folder
# clashing with a file (the executor decomposes or renames accordingly).
# Emitted before the scripts that use it, and only on read-write folders
# (the modal markup is likewise only rendered there).
JS_RESOLVE = """
(function(){
var rmodal=document.getElementById('modal-resolve');
if(!rmodal)return;
var rtitle=document.getElementById('resolve-title');
var rlist=document.getElementById('resolve-list');
var rovw=document.getElementById('resolve-overwrite');
var rskip=document.getElementById('resolve-skip');
var rproceed=document.getElementById('resolve-proceed');
var rcancel=document.getElementById('resolve-cancel');
var rdup=document.getElementById('resolve-dup');
var rbackup=document.getElementById('resolve-backup');
var rundo=document.getElementById('resolve-undo');
var pending=null;
function suggestNames(name){
  var dot=name.lastIndexOf('.');
  var stem=dot>0?name.slice(0,dot):name;
  var ext=dot>0?name.slice(dot):'';
  return{dup:stem+'_copy'+ext,backup:stem+'_bkp'+ext};
}
function makeConflict(kind,dest,name,existingIsDir){
  var s=suggestNames(name);
  return{kind:kind,dest:dest,name:name,existingIsDir:existingIsDir,
    dupname:s.dup,backupname:s.backup,row:null};
}
function buildResolveRow(cf){
  var el=document.createElement('div');el.className='resolverow';
  var eg=document.createElement('label');eg.className='resolvefield-group';
  var el1=document.createElement('span');el1.className='resolvelabel';
  el1.textContent='existing';
  var einp=document.createElement('input');einp.type='text';
  einp.className='resolvefield';einp.value=cf.name;
  einp.setAttribute('aria-label','name for the existing '+cf.name);
  eg.appendChild(el1);eg.appendChild(einp);
  var ig=document.createElement('label');ig.className='resolvefield-group';
  var il1=document.createElement('span');il1.className='resolvelabel';
  il1.textContent='incoming';
  var iinp=document.createElement('input');iinp.type='text';
  iinp.className='resolvefield';iinp.value=cf.name;
  iinp.setAttribute('aria-label','name for the incoming '+cf.name);
  ig.appendChild(il1);ig.appendChild(iinp);
  el.appendChild(eg);el.appendChild(ig);
  einp.addEventListener('input',refreshResolveButtons);
  iinp.addEventListener('input',refreshResolveButtons);
  return{el:el,existing:einp,incoming:iinp};
}
function isRowResolved(cf){
  var a=cf.row.existing.value.trim(),b=cf.row.incoming.value.trim();
  return a!==''&&a!==b;
}
function refreshResolveButtons(){
  if(!pending)return;
  var all=pending.conflicts.length>0;
  pending.conflicts.forEach(function(cf){
    var done=isRowResolved(cf);
    cf.row.el.className=done?'resolverow resolved':'resolverow';
    if(!done)all=false;
  });
  rovw.hidden=all;rskip.hidden=all;rproceed.hidden=!all;
}
function applyBulk(action){
  if(!pending)return;
  var p=pending;pending=null;
  rmodal.hidden=true;
  if(p.onApply)p.onApply(action);
}
function close(){rmodal.hidden=true;pending=null;}
function cancel(){
  var p=pending;pending=null;
  rmodal.hidden=true;
  if(p&&p.onClose)p.onClose();
}
rcancel.addEventListener('click',cancel);
rmodal.addEventListener('click',function(e){if(e.target===rmodal)cancel();});
rdup.addEventListener('click',function(){
  if(!pending)return;
  pending.conflicts.forEach(function(cf){
    cf.row.existing.value=cf.name;cf.row.incoming.value=cf.dupname;
  });
  refreshResolveButtons();
});
rbackup.addEventListener('click',function(){
  if(!pending)return;
  pending.conflicts.forEach(function(cf){
    cf.row.existing.value=cf.backupname;cf.row.incoming.value=cf.name;
  });
  refreshResolveButtons();
});
rundo.addEventListener('click',function(){
  if(!pending)return;
  pending.conflicts.forEach(function(cf){
    cf.row.existing.value=cf.name;cf.row.incoming.value=cf.name;
  });
  refreshResolveButtons();
});
rovw.addEventListener('click',function(){applyBulk('overwrite');});
rskip.addEventListener('click',function(){applyBulk('skip');});
rproceed.addEventListener('click',function(){applyBulk(null);});
function open(conflicts,opts){
  opts=opts||{};
  pending={conflicts:conflicts,onApply:opts.onApply,onClose:opts.onClose};
  rtitle.textContent='Resolve '+conflicts.length+' conflict'
    +(conflicts.length===1?'':'s');
  rlist.textContent='';
  conflicts.forEach(function(cf){cf.row=buildResolveRow(cf);rlist.appendChild(cf.row.el);});
  refreshResolveButtons();
  rmodal.hidden=false;
}
window.resolveDialog={open:open,close:close,makeConflict:makeConflict};
})();
"""


# Transfer notifications: one notice per action/batch, stacked in the bottom
# bar above the path. While a batch runs every file (or item) gets its own row
# in the notice — live percentage while it transfers, then done / failed /
# skipped once it settles — so already-processed files stay visible instead of
# being overwritten, and the header counts the batch off ("2/24"). The hide/
# show toggle's ring doubles as the status light (grey idle, amber while
# anything is live, red on error), driven by the data-notify attribute this
# manager sets on the bar. A notice is closable only once it has finished.
JS_NOTIFY = """
(function(){
var listEl=document.getElementById('notiflist');
var barEl=document.getElementById('crumbbar');
var items=[];
function refresh(){
  if(!barEl)return;
  var live=0,err=0,i;
  for(i=0;i<items.length;i++){
    if(items[i].state==='run')live++;
    else if(items[i].state==='err')err++;
  }
  if(live)barEl.setAttribute('data-notify','live');
  else if(err)barEl.setAttribute('data-notify','error');
  else barEl.removeAttribute('data-notify');
}
// Keep the row being worked on inside the (capped) row area's viewport.
// r is the row's div itself, so its geometry is read directly off it.
function showRow(rows,r){
  if(!rows||!rows.clientHeight||!r)return;
  var top=r.offsetTop,bot=top+r.offsetHeight;
  var viewTop=rows.scrollTop,viewBot=viewTop+rows.clientHeight;
  if(top<viewTop)rows.scrollTop=top;
  else if(bot>viewBot)rows.scrollTop=bot-rows.clientHeight;
}
function start(title,total){
  if(!listEl)return{fill:null,msg:null,succeed:function(){},fail:function(){},
    cancel:function(){},dismiss:function(){},
    row:function(){return{status:function(){},ok:function(){},
      bad:function(){},skip:function(){}};}};
  total=total||0;
  var el=document.createElement('div');el.className='notif';
  var top=document.createElement('div');top.className='notiftop';
  var msg=document.createElement('span');msg.className='notifmsg';
  msg.textContent=title;msg.title=title;
  var count=document.createElement('span');count.className='notifcount';
  count.hidden=true;
  var x=document.createElement('button');x.className='notifclose';
  x.type='button';x.setAttribute('aria-label','dismiss');
  x.innerHTML='&times;';x.hidden=true;
  top.appendChild(msg);top.appendChild(count);top.appendChild(x);
  var rows=document.createElement('div');rows.className='notifrows';
  var bar=document.createElement('div');bar.className='notifbar';
  var fill=document.createElement('div');fill.className='notifbarfill';
  bar.appendChild(fill);
  el.appendChild(top);el.appendChild(rows);el.appendChild(bar);
  listEl.appendChild(el);
  listEl.scrollTop=listEl.scrollHeight;
  var it={el:el,state:'run',rows:rows,count:count,total:total,done:0};
  items.push(it);
  if(total>0){count.textContent='0/'+total;count.hidden=false;}
  refresh();
  function set(text){msg.textContent=text;msg.title=text;}
  function bump(){
    it.done++;
    if(it.total>0)it.count.textContent=it.done+'/'+it.total;
  }
  // One row per file/item. status() shows live progress; ok/bad/skip mark a
  // terminal state (coloured, counted against the total) exactly once.
  function row(name){
    var r=document.createElement('div');r.className='nrow';
    var nm=document.createElement('span');nm.className='nrowname';
    nm.textContent=name;nm.title=name;
    var st=document.createElement('span');st.className='nrowstatus';
    r.appendChild(nm);r.appendChild(st);
    rows.appendChild(r);
    var active=true;
    function settle(cls){
      if(!active)return;
      active=false;r.className='nrow '+cls;bump();
    }
    return{
      el:r,
      status:function(text){
        st.textContent=text;
        if(active)r.className='nrow run';
        showRow(rows,r);
      },
      ok:function(){settle('ok');},
      bad:function(){settle('bad');},
      skip:function(){st.textContent='skipped';settle('done');}
    };
  }
  function finish(text,state){
    if(it.state!=='run')return;
    it.state=state;
    set(text);
    el.className='notif '+(state==='ok'?'ok':(state==='err'?'bad':'done'));
    fill.style.width='100%';
    x.hidden=false;
    refresh();
  }
  var h={
    fill:fill,
    msg:msg,
    row:row,
    succeed:function(text){finish(text,'ok');},
    fail:function(text){finish(text,'err');},
    cancel:function(text){finish(text,'done');},
    dismiss:function(){
      if(it.state==='run')return;
      var i=items.indexOf(it);
      if(i>=0)items.splice(i,1);
      if(el.parentNode)el.parentNode.removeChild(el);
      refresh();
    }
  };
  x.addEventListener('click',function(){h.dismiss();});
  return h;
}
window.Notify={start:start};
})();
"""


# The SPA router: browsing never loads a page. Every listing URL already
# carries its full state (path + ?ui/sort/dir/hidden), so the history stack
# *is* the state: a click fetches the target URL, the response body replaces
# the current one, and the URL is pushed — back/forward behave exactly as
# they did with full page loads. The one thing the swap must not destroy is
# the live transfer stack (#crumbbar / #notiflist): in-flight uploads are
# XHRs owned by the page's JavaScript, so keeping the document alive is
# precisely what lets a batch survive browsing. The fresh body's scripts are
# re-executed over the new DOM (they are IIFEs that re-query everything),
# except the data-once ones: this router and the notification manager, which
# hold live state across the swap. Without JS every entry remains a plain
# link and full page loads still work.
JS_NAV = """
(function(){
if(window.__nav)return;window.__nav=1;
var seq=0;
// Scroll positions per URL. history.state is a copy on every read, so it
// cannot carry the position; this map (inside the data-once router, which
// lives as long as the document) can. The leaving position is captured at
// click time, before the DOM swap can clamp the scroll.
var scrollMap={};
history.scrollRestoration='manual';
history.replaceState({href:location.href},'',location.href);
function go(href,push){
  var my=++seq;
  var fromHref=location.href,fromY=scrollY;
  fetch(href,{cache:'no-store'}).then(function(r){
    if(!r.ok){location=href;return null;}
    return r.text();
  }).then(function(html){
    if(my!==seq)return; // a newer navigation won the race
    if(html===null||html===undefined)return; // the error path navigated
    var doc=new DOMParser().parseFromString(html,'text/html');
    if(!doc.getElementById('crumbbar')){location=href;return;}
    var nb=doc.body;
    // Carry the live transfer stack across the swap: the old #crumbbar
    // (notifications, collapse state) goes in, with the fresh body's
    // .crumbrow and .toolbar-edit spliced into it.
    var oldBar=document.getElementById('crumbbar');
    document.body.innerHTML=nb.innerHTML;
    if(oldBar){
      var newBar=document.getElementById('crumbbar');
      var freshRow=nb.querySelector('.crumbrow');
      var oldRow=oldBar.querySelector('.crumbrow');
      if(freshRow&&oldRow)oldBar.replaceChild(freshRow,oldRow);
      // The edit row rides inside the bar now. Splice in the fresh copy so
      // the scripts re-run below bind it exactly once -- the preserved one
      // still carries its listeners from before the swap.
      var freshEdit=nb.querySelector('.toolbar-edit');
      var oldEdit=oldBar.querySelector('.toolbar-edit');
      if(freshEdit&&oldEdit)oldBar.replaceChild(freshEdit,oldEdit);
      if(newBar&&newBar.parentNode)newBar.parentNode.replaceChild(oldBar,newBar);
    }
    document.body.className=nb.className;
    ['data-upload-url','data-root-url'].forEach(function(k){
      if(nb.hasAttribute(k))document.body.setAttribute(k,nb.getAttribute(k));
      else document.body.removeAttribute(k);
    });
    document.title=doc.title;
    // Re-execute the page scripts over the fresh DOM, skipping the stateful
    // data-once ones (this router, the notification manager).
    var ss=nb.getElementsByTagName('script');
    for(var i=0;i<ss.length;i++){
      if(ss[i].hasAttribute('data-once'))continue;
      var s=document.createElement('script');
      s.textContent=ss[i].textContent;
      document.body.appendChild(s);
    }
    if(push){
      scrollMap[fromHref]=fromY;
      history.pushState({href:href},'',href);
      scrollTo(0,0);
    }else{
      scrollTo(0,scrollMap[href]||0);
    }
  },function(){location=href;});
}
window.__navGo=function(href){go(href,true);};
// Plain left clicks on same-origin links navigate in place; modifier clicks
// (new tab/window), fragments, targeted links and off-origin links stay
// native.
document.addEventListener('click',function(ev){
  if(ev.defaultPrevented)return;
  if(ev.button!==0||ev.ctrlKey||ev.metaKey||ev.shiftKey||ev.altKey)return;
  var t=ev.target;
  if(!t||!t.closest)return;
  var a=t.closest('a[href]');
  if(!a)return;
  if(a.target&&a.target!=='_self')return;
  var href=a.getAttribute('href');
  if(!href||href.charAt(0)==='#')return;
  var u;
  try{u=new URL(a.href,location.href);}catch(e){return;}
  if(u.origin!==location.origin)return;
  ev.preventDefault();
  if(u.href===location.href){scrollTo(0,0);return;}
  go(u.href,true,0);
});
// Back/forward: render the URL the stack landed on, without pushing. The
// browser has already moved location to the landed entry when popstate
// fires, so location.href *is* the landed URL.
window.addEventListener('popstate',function(){
  go(location.href,false);
});
// Record the current entry's scroll position so back/forward can restore it.
window.addEventListener('scroll',function(){
  scrollMap[location.href]=scrollY;
},{passive:true});
})();
"""


# Rich-view upload: drag-and-drop files (or use the upload button) onto the
# folder being viewed, with per-file progress. Pure client-side — each file is
# a plain WebDAV PUT to the current folder, so the gate permission-checks and
# audits it exactly like any other WebDAV client would. The affordance is only
# rendered when the current folder is read-write, and directory drops are
# skipped (there is no folder upload). Without JS none of this is reachable.
JS_UPLOAD = """
(function(){
var base=document.body.getAttribute('data-upload-url');
var dropzone=document.getElementById('dropzone');
var btn=document.getElementById('btn-upload');
var picker=document.getElementById('file-input');
var dbtn=document.getElementById('btn-uploaddir');
var dinput=document.getElementById('dir-input');
if(!base||!dropzone||!btn||!picker||!dbtn||!dinput)return;
if(base.charAt(base.length-1)!=='/')base+='/';
var uploading=false;
var PROPFIND_BODY='<?xml version="1.0" encoding="utf-8"?>'
  +'<D:propfind xmlns:D="DAV:"><D:prop>'
  +'<D:resourcetype/><D:displayname/></D:prop></D:propfind>';
function isFileDrag(e){
  return e.dataTransfer&&Array.prototype.indexOf.call(e.dataTransfer.types||[],'Files')!==-1;
}
function stripSlash(u){
  var s=u;
  while(s.length>1&&s.charAt(s.length-1)==='/')s=s.slice(0,-1);
  return s;
}
function encPath(p){
  return p.split('/').map(function(s){return encodeURIComponent(s);}).join('/');
}
function nameFromRel(rel){var i=rel.lastIndexOf('/');return i>=0?rel.slice(i+1):rel;}
function mkcol(path){
  return fetch(path,{method:'MKCOL'}).then(function(r){return r.ok||r.status===405;},
    function(){return false;});
}
function propfindAll(url){
  return fetch(url,{method:'PROPFIND',headers:{'Depth':'infinity','Content-Type':'application/xml'},body:PROPFIND_BODY})
    .then(function(r){if(!r.ok)throw new Error('HTTP '+r.status);return r.text();})
    .then(function(text){
      var doc=new DOMParser().parseFromString(text,'application/xml');
      var resps=doc.getElementsByTagNameNS('DAV:','response');
      var b=stripSlash(url);
      var map={};
      for(var i=0;i<resps.length;i++){
        var hrefEl=resps[i].getElementsByTagNameNS('DAV:','href')[0];
        if(!hrefEl)continue;
        var href=stripSlash(hrefEl.textContent);
        if(href===b||href.indexOf(b+'/')!==0)continue;
        var rel;
        try{rel=decodeURIComponent(href.slice(b.length+1));}catch(e){continue;}
        var rt=resps[i].getElementsByTagNameNS('DAV:','resourcetype')[0];
        map[rel]=!!(rt&&rt.getElementsByTagNameNS('DAV:','collection').length);
      }
      return map;
    });
}
var batchHandle=null,batchOk=0,batchBad=0,batchTotal=0;
function makeRow(name){
  if(!batchHandle){
    batchHandle=window.Notify.start('Uploading',batchTotal);batchOk=0;batchBad=0;
  }
  var bh=batchHandle;
  var rh=bh.row(name);
  var st={set textContent(v){
    if(v==='skipped')rh.skip();else rh.status(v);}};
  var el={set className(v){
    if(v==='uprow ok'){batchOk++;rh.ok();}
    else if(v==='uprow bad'){batchBad++;rh.bad();}}};
  return{fill:bh.fill,st:st,el:el};
}
function sumRow(text){
  if(!batchHandle)batchHandle=window.Notify.start('Uploading',batchTotal);
  var bh=batchHandle;batchHandle=null;
  var state;
  if(/cancel/i.test(text))state='done';
  else if(/could not/i.test(text))state='err';
  else if(batchBad>0&&batchOk===0)state='err';
  else state='ok';
  if(state==='ok')bh.succeed(text);
  else if(state==='err')bh.fail(text);
  else bh.cancel(text);
  batchOk=0;batchBad=0;batchTotal=0;
}
function failMsg(s){
  if(s===403)return'not allowed';
  if(s===409)return'folder missing';
  if(s===412)return'already exists';
  if(s===507)return'out of space';
  return'HTTP '+s;
}
function putRow(url,file,r,overwrite){
  return new Promise(function(resolve){
    var xhr=new XMLHttpRequest();
    xhr.open('PUT',url,true);
    xhr.setRequestHeader('Overwrite',overwrite?'T':'F');
    xhr.upload.onprogress=function(e){
      if(e.lengthComputable){var p=Math.round(e.loaded/e.total*100);
        r.fill.style.width=p+'%';r.st.textContent=p+'%';}
    };
    xhr.onload=function(){
      if(xhr.status>=200&&xhr.status<300){r.fill.style.width='100%';
        r.st.textContent='done';r.el.className='uprow ok';resolve(true);}
      else{r.st.textContent=failMsg(xhr.status);r.el.className='uprow bad';
        resolve(false);}
    };
    xhr.onerror=function(){r.st.textContent='network error';
      r.el.className='uprow bad';resolve(false);};
    xhr.send(file);
  });
}
function scanBatch(entries){
  return fetch(base,{method:'PROPFIND',headers:{'Depth':'1','Content-Type':'application/xml'},body:PROPFIND_BODY})
    .then(function(r){if(!r.ok)throw new Error('HTTP '+r.status);return r.text();})
    .then(function(text){
      var doc=new DOMParser().parseFromString(text,'application/xml');
      var resps=doc.getElementsByTagNameNS('DAV:','response');
      var destMap={};
      var b=stripSlash(base);
      for(var i=0;i<resps.length;i++){
        var hrefEl=resps[i].getElementsByTagNameNS('DAV:','href')[0];
        if(!hrefEl)continue;
        var s=stripSlash(hrefEl.textContent);
        if(s===b||s.indexOf(b+'/')!==0)continue;
        var rel=s.slice(b.length+1);
        if(rel.indexOf('/')>=0)continue;
        var nm;
        try{nm=decodeURIComponent(rel);}catch(e){continue;}
        var rt=resps[i].getElementsByTagNameNS('DAV:','resourcetype')[0];
        destMap[nm]=!!(rt&&rt.getElementsByTagNameNS('DAV:','collection').length);
      }
      // Classify every incoming file by its top-level name: a fresh name is
      // conflict-free, a name that is an existing folder is compared
      // file-by-file against a full-depth scan (the move/copy decomposition),
      // and a name that is an existing file gets a structural row.
      var plan={entries:[],groups:[],conflicts:[]};
      var roots={};
      entries.forEach(function(e){
        var i=e.rel.indexOf('/');
        if(i<0){
          var it={f:e.f,r:makeRow(e.rel),url:base+encodeURIComponent(e.rel)};
          var ex=destMap[e.rel];
          if(ex!==undefined){
            it.cf=window.resolveDialog.makeConflict('file',it.url,e.rel,!!ex);
            plan.conflicts.push(it.cf);
          }
          plan.entries.push(it);
          return;
        }
        var root=e.rel.slice(0,i);
        var top=destMap[root];
        if(top===undefined){
          if(!roots[root])roots[root]={kind:'new',dest:base+encodeURIComponent(root),files:[]};
          roots[root].files.push({file:e.f,rel:e.rel.slice(root.length+1),
            dest:base+encPath(e.rel),cf:null});
          return;
        }
        if(top===false){
          if(!roots[root]){
            var cf=window.resolveDialog.makeConflict('folderstruct',
              base+encodeURIComponent(root),root,false);
            roots[root]={kind:'struct',cf:cf,root:root,files:[]};
            plan.conflicts.push(cf);
          }
          roots[root].files.push(e);
          return;
        }
        if(!roots[root])roots[root]={kind:'dir',root:root,files:[]};
        roots[root].files.push(e);
      });
      var chain=Promise.resolve();
      Object.keys(roots).forEach(function(root){
        var g=roots[root];
        if(g.kind!=='dir')return;
        chain=chain.then(function(){
          return propfindAll(base+encodeURIComponent(root)+'/').then(function(destSMap){
            var group={kind:'folder',dest:base+encodeURIComponent(root),files:[]};
            g.files.forEach(function(e){
              var inner=e.rel.slice(root.length+1);
              var f={file:e.f,rel:inner,dest:base+encPath(e.rel),cf:null};
              if(destSMap[inner]!==undefined){
                f.cf=window.resolveDialog.makeConflict('file',f.dest,
                  nameFromRel(e.rel),!!destSMap[inner]);
                plan.conflicts.push(f.cf);
              }
              group.files.push(f);
            });
            plan.groups.push(group);
          });
        });
      });
      Object.keys(roots).forEach(function(root){
        var g=roots[root];
        if(g.kind==='new')plan.groups.push({kind:'folder',dest:g.dest,files:g.files});
        else if(g.kind==='struct')plan.groups.push({kind:'folderstruct',cf:g.cf,files:g.files});
      });
      return chain.then(function(){return plan;});
    });
}
function resolveRow(cf,it,ex,inc){
  var parent=it.url.slice(0,it.url.lastIndexOf('/')+1);
  var ok=0,fail=0;
  var chain=Promise.resolve();
  if(ex!==cf.name){
    chain=chain.then(function(){
      var rb=makeRow(ex);
      return fetch(cf.dest,{method:'MOVE',headers:{'Destination':parent+encodeURIComponent(ex),'Overwrite':'F','Depth':'infinity'}})
        .then(function(resp){
          if(resp.ok){rb.st.textContent='backed up';rb.el.className='uprow ok';return true;}
          rb.st.textContent=failMsg(resp.status);rb.el.className='uprow bad';return false;
        },function(){rb.st.textContent='network error';rb.el.className='uprow bad';return false;});
    }).then(function(renamed){
      if(!renamed){fail++;return;}
      return putRow(parent+encodeURIComponent(inc),it.f,it.r,false)
        .then(function(good){if(good)ok++;else fail++;});
    });
  }else{
    chain=chain.then(function(){
      return putRow(parent+encodeURIComponent(inc),it.f,it.r,false)
        .then(function(good){if(good)ok++;else fail++;});
    });
  }
  return chain.then(function(){return{ok:ok,fail:fail};});
}
function applyEntryConflict(it,bulk){
  var cf=it.cf;
  var ex=cf.row.existing.value.trim(),inc=cf.row.incoming.value.trim();
  if(ex!==''&&ex!==inc)return resolveRow(cf,it,ex,inc);
  if(bulk==='overwrite')
    return putRow(it.url,it.f,it.r,true).then(function(good){
      return{ok:good?1:0,fail:good?0:1};});
  it.r.st.textContent='skipped';
  return Promise.resolve({ok:0,fail:0,skipped:1});
}
function executeGroupUpload(g,bulk){
  if(g.kind==='folderstruct')return executeStructUpload(g,bulk);
  return executeFolderUpload(g,bulk);
}
function executeFolderUpload(g,bulk){
  var ok=0,fail=0,skipped=0;
  var chain=Promise.resolve();
  chain=chain.then(function(){return mkcol(g.dest+'/');});
  var dirs=[];
  g.files.forEach(function(f){
    var parts=f.rel.split('/');
    var acc=g.dest+'/';
    for(var i=0;i<parts.length-1;i++){
      acc+=encodeURIComponent(parts[i])+'/';
      if(dirs.indexOf(acc)<0)dirs.push(acc);
    }
  });
  dirs.forEach(function(d){
    chain=chain.then(function(){return mkcol(d);});
  });
  g.files.forEach(function(f){
    chain=chain.then(function(){
      var it={f:f.file,url:f.dest,r:makeRow(nameFromRel(f.rel)),cf:f.cf};
      if(!f.cf){
        return putRow(f.dest,f.file,it.r,false).then(function(good){
          if(good)ok++;else fail++;});
      }
      return applyEntryConflict(it,bulk).then(function(r){
        ok+=r.ok;fail+=r.fail;if(r.skipped)skipped++;});
    });
  });
  return chain.then(function(){return{ok:ok,fail:fail,skipped:skipped};});
}
function executeStructUpload(g,bulk){
  var cf=g.cf;
  var ex=cf.row.existing.value.trim(),inc=cf.row.incoming.value.trim();
  var parent=cf.dest.slice(0,cf.dest.lastIndexOf('/')+1);
  var resolved=(ex!==''&&ex!==inc);
  var target,chain=Promise.resolve();
  if(!resolved){
    if(bulk!=='overwrite')return Promise.resolve({ok:0,fail:0});
    target=cf.dest;
    chain=chain.then(function(){
      return fetch(cf.dest,{method:'DELETE'}).then(function(){},function(){});
    });
  }else{
    target=parent+encodeURIComponent(inc);
    if(ex!==cf.name){
      chain=chain.then(function(){
        return fetch(cf.dest,{method:'MOVE',headers:{'Destination':parent+encodeURIComponent(ex),'Overwrite':'F','Depth':'0'}})
          .then(function(r){return r.ok;},function(){return false;});
      });
    }
  }
  return chain.then(function(){return mkcol(target);}).then(function(){
    var ok=0,fail=0;
    var dirs=[];
    g.files.forEach(function(e){
      var rel=e.rel.slice(cf.name.length+1);
      var parts=rel.split('/');
      var acc=target+'/';
      for(var i=0;i<parts.length-1;i++){
        acc+=encodeURIComponent(parts[i])+'/';
        if(dirs.indexOf(acc)<0)dirs.push(acc);
      }
    });
    var chain2=Promise.resolve();
    dirs.forEach(function(d){
      chain2=chain2.then(function(){return mkcol(d);});
    });
    g.files.forEach(function(e){
      var rel=e.rel.slice(cf.name.length+1);
      chain2=chain2.then(function(){
        var r=makeRow(nameFromRel(e.rel));
        return putRow(target+'/'+encPath(rel),e.f,r,false)
          .then(function(good){if(good)ok++;else fail++;});
      });
    });
    return chain2.then(function(){return{ok:ok,fail:fail};});
  },function(){return{ok:0,fail:1};});
}
function executeBatch(plan,bulk){
  var ok=0,fail=0,skipped=0;
  var chain=Promise.resolve();
  plan.entries.forEach(function(it){
    chain=chain.then(function(){
      if(!it.cf){
        return putRow(it.url,it.f,it.r,false).then(function(good){
          if(good)ok++;else fail++;});
      }
      return applyEntryConflict(it,bulk).then(function(r){
        ok+=r.ok;fail+=r.fail;if(r.skipped)skipped++;});
    });
  });
  plan.groups.forEach(function(g){
    chain=chain.then(function(){
      return executeGroupUpload(g,bulk).then(function(r){
        ok+=r.ok;fail+=r.fail;skipped+=(r.skipped||0);});
    });
  });
  chain.then(function(){
    uploading=false;
    if(fail){
      sumRow(ok+' uploaded, '+fail+' failed'+(skipped?', '+skipped+' skipped':''));
    }else{
      sumRow('Uploaded '+ok+' file'+(ok===1?'':'s')
        +(skipped?', '+skipped+' skipped':''));
      // The post-batch settle: the per-PUT metadata triggers are
      // fire-and-forget, so give the single refresh worker a second to drain
      // before the re-fetch (which itself re-queues as a safety net), and the
      // re-render lands with fresh sizes/thumbnails instead of placeholders.
      setTimeout(function(){window.refreshListing();},1000);
    }
  });
}
function handleEntries(entries){
  // Re-read the destination per batch: the drag listeners outlive this
  // execution across SPA navigations, and the folder being viewed may have
  // changed since this execution (or the page) started.
  base=document.body.getAttribute('data-upload-url');
  if(!base)return;
  if(base.charAt(base.length-1)!=='/')base+='/';
  entries=(entries||[]).filter(function(e){return e&&e.f;});
  if(!entries.length||uploading)return;
  uploading=true;
  batchTotal=entries.length;
  scanBatch(entries).then(function(plan){
    if(plan.conflicts.length){
      window.resolveDialog.open(plan.conflicts,{
        onApply:function(bulk){executeBatch(plan,bulk);},
        onClose:function(){uploading=false;sumRow('upload cancelled');}
      });
    }
    else{executeBatch(plan,null);}
  },function(){
    // The scan failed (network or gate): do not guess — a blind PUT would
    // silently clobber, which is exactly what the dialog exists to prevent.
    uploading=false;batchTotal=0;
    sumRow('could not scan the destination — upload not started');
  });
}
function readAll(reader){
  return new Promise(function(resolve){
    reader.readEntries(function(batch){resolve(batch);},function(){resolve([]);});
  });
}
function walkEntry(entry,prefix,out){
  if(entry.isFile){
    return new Promise(function(resolve){
      entry.file(function(f){out.push({f:f,rel:prefix+entry.name});resolve();},
        function(){resolve();});
    });
  }
  if(entry.isDirectory){
    var reader=entry.createReader();
    var all=[];
    var step=function(){
      return readAll(reader).then(function(batch){
        if(!batch.length)return;
        all=all.concat(batch);
        return step();
      });
    };
    return step().then(function(){
      var sub=Promise.resolve();
      all.forEach(function(en){
        sub=sub.then(function(){
          return walkEntry(en,prefix+entry.name+'/',out);
        });
      });
      return sub;
    });
  }
  return Promise.resolve();
}
function handleDrop(dt){
  var out=[];
  var items=(dt&&dt.items)||[];
  var gotEntry=false;
  var chain=Promise.resolve();
  for(var i=0;i<items.length;i++){
    (function(it){
      if(it.kind!=='file')return;
      chain=chain.then(function(){
        var entry=it.webkitGetAsEntry?it.webkitGetAsEntry():null;
        if(entry){
          gotEntry=true;
          if(entry.isDirectory)return walkEntry(entry,'',out);
          return new Promise(function(resolve){
            entry.file(function(f){out.push({f:f,rel:entry.name});resolve();},
              function(){resolve();});
          });
        }
        var f=it.getAsFile?it.getAsFile():null;
        if(f)out.push({f:f,rel:f.name});
      });
    })(items[i]);
  }
  chain.then(function(){
    if(!gotEntry&&dt&&dt.files)
      [].slice.call(dt.files).forEach(function(f){out.push({f:f,rel:f.name});});
    handleEntries(out);
  });
}
var depth=0;
// The drag listeners live on the window and survive SPA navigations (one set
// for the document's lifetime), so they resolve the dropzone live — and
// handleEntries re-reads the upload base per batch — which keeps a drop after
// a folder change landing in the folder being viewed, not the one this
// execution started on.
if(!window.__dropWire){window.__dropWire=1;
window.addEventListener('dragenter',function(e){if(!isFileDrag(e))return;
  e.preventDefault();depth++;var d=document.getElementById('dropzone');
  if(d)d.hidden=false;});
window.addEventListener('dragover',function(e){if(!isFileDrag(e))return;
  e.preventDefault();});
window.addEventListener('dragleave',function(e){if(!isFileDrag(e))return;
  depth--;if(depth<=0){depth=0;var d=document.getElementById('dropzone');
  if(d)d.hidden=true;}});
window.addEventListener('drop',function(e){if(!isFileDrag(e))return;
  e.preventDefault();depth=0;var d=document.getElementById('dropzone');
  if(d)d.hidden=true;
  handleDrop(e.dataTransfer);});}
btn.addEventListener('click',function(){picker.click();});
picker.addEventListener('change',function(){
  if(picker.files&&picker.files.length)
    handleEntries([].slice.call(picker.files).map(function(f){
      return{f:f,rel:f.name};}));
  picker.value='';});
dbtn.addEventListener('click',function(){dinput.click();});
dinput.addEventListener('change',function(){
  if(dinput.files&&dinput.files.length)
    handleEntries([].slice.call(dinput.files).map(function(f){
      return{f:f,rel:f.webkitRelativePath||f.name};}));
  dinput.value='';});
})();
"""


# Rich-view move/copy of the current selection into another folder. The
# destination is picked in an in-modal directory browser: each folder is
# fetched on demand with PROPFIND Depth:1 (permission-filtered and leak-scrubbed
# by the gate, like every other request), dot-entries are skipped, and the
# user navigates into and back out of folders until the move/copy button is
# pressed. Each selected item is then one WebDAV MOVE/COPY to that destination,
# so the gate permission-checks the source and the Destination exactly like any
# other WebDAV client, and audits it. Overwrite is F, so an existing target is
# reported, not clobbered. Rendered only where the folder is read-write (the
# gate requires the source to be rw even for COPY), with per-item progress in
# the same bottom-bar notifications as upload. Without JS this is unreachable.
JS_MOVECOPY = """
(function(){
var base=document.body.getAttribute('data-upload-url');
var rootUrl=document.body.getAttribute('data-root-url')||'/';
var movebtn=document.getElementById('btn-move');
var copybtn=document.getElementById('btn-copy');
var modal=document.getElementById('modal-move');
var motitle=document.getElementById('move-title');
var mok=document.getElementById('move-ok');
var mcancel=document.getElementById('move-cancel');
var pathEl=document.getElementById('picker-path');
var listEl=document.getElementById('picker-list');
if(!base||!movebtn||!copybtn||!modal||!mok||!pathEl||!listEl)return;
if(base.charAt(base.length-1)!=='/')base+='/';
if(rootUrl.charAt(rootUrl.length-1)!=='/')rootUrl+='/';
var busy=false;
var mode='move';
var cur=base;
function sels(){return [].slice.call(document.querySelectorAll('[data-name]')).filter(function(c){return c.querySelector('.sel').checked;});}
var PROPFIND_BODY='<?xml version="1.0" encoding="utf-8"?>'
  +'<D:propfind xmlns:D="DAV:"><D:prop>'
  +'<D:resourcetype/><D:displayname/></D:prop></D:propfind>';
function stripSlash(p){
  while(p.length>1&&p.charAt(p.length-1)==='/')p=p.slice(0,-1);
  return p;
}
function parentPath(p){
  var s=stripSlash(p);
  var i=s.lastIndexOf('/');
  if(i<=0)return rootUrl;
  return s.slice(0,i+1);
}
function nameFromHref(href){
  var s=stripSlash(href);
  var i=s.lastIndexOf('/');
  var last=i>=0?s.slice(i+1):s;
  try{return decodeURIComponent(last);}catch(e){return last;}
}
function note(t){var d=document.createElement('div');d.className='pickerempty';d.textContent=t;return d;}
function mkPickRow(label,isUp,onclick){
  var b=document.createElement('button');
  b.type='button';b.className='pickerrow'+(isUp?' up':'');
  b.textContent=label;b.addEventListener('click',onclick);
  return b;
}
function navTo(h){return function(){cur=h;loadDir();};}
function loadDir(){
  pathEl.textContent=cur;
  listEl.textContent='';
  listEl.appendChild(note('loading...'));
  fetch(cur,{method:'PROPFIND',headers:{'Depth':'1','Content-Type':'application/xml'},body:PROPFIND_BODY})
    .then(function(r){if(!r.ok)throw new Error('HTTP '+r.status);return r.text();})
    .then(function(text){
      var doc=new DOMParser().parseFromString(text,'application/xml');
      var resps=doc.getElementsByTagNameNS('DAV:','response');
      listEl.textContent='';
      if(cur!==rootUrl)listEl.appendChild(mkPickRow('..',true,function(){cur=parentPath(cur);loadDir();}));
      var nf=0;
      for(var i=0;i<resps.length;i++){
        var hrefEl=resps[i].getElementsByTagNameNS('DAV:','href')[0];
        if(!hrefEl)continue;
        var href=hrefEl.textContent;
        if(stripSlash(href)===stripSlash(cur))continue;
        var rt=resps[i].getElementsByTagNameNS('DAV:','resourcetype')[0];
        if(!rt||!rt.getElementsByTagNameNS('DAV:','collection').length)continue;
        var nm=nameFromHref(href);
        if(nm.charAt(0)==='.')continue;
        nf++;
        listEl.appendChild(mkPickRow(nm+'/',false,navTo(href)));
      }
      if(nf===0)listEl.appendChild(note('no subfolders'));
    })
    .catch(function(){
      listEl.textContent='';
      listEl.appendChild(note('could not load folders'));
    });
}
var batchHandle=null,batchOk=0,batchBad=0,batchTotal=0;
function makeRow(name){
  if(!batchHandle){
    batchHandle=window.Notify.start(
      (mode==='move'?'Moving':'Copying'),batchTotal);
    batchOk=0;batchBad=0;
  }
  var bh=batchHandle;
  var rh=bh.row(name);
  var st={set textContent(v){
    if(v==='skipped')rh.skip();else rh.status(v);}};
  var el={set className(v){
    if(v==='uprow ok'){batchOk++;rh.ok();}
    else if(v==='uprow bad'){batchBad++;rh.bad();}}};
  return{st:st,el:el};
}
function sumRow(text){
  if(!batchHandle)batchHandle=window.Notify.start(
    (mode==='move'?'Moving':'Copying'),batchTotal);
  var bh=batchHandle;batchHandle=null;
  var state;
  if(/cancel/i.test(text))state='done';
  else if(/could not/i.test(text))state='err';
  else if(batchBad>0&&batchOk===0)state='err';
  else state='ok';
  if(state==='ok')bh.succeed(text);
  else if(state==='err')bh.fail(text);
  else bh.cancel(text);
  batchOk=0;batchBad=0;batchTotal=0;
}
function failMsg(s){
  if(s===403)return'not allowed';
  if(s===404)return'not found';
  if(s===409)return'folder missing';
  if(s===412)return'already exists';
  return'HTTP '+s;
}
function doOne(src,dest,verb,r){
  return fetch(src,{method:verb,headers:{
    'Destination':dest,'Overwrite':'F','Depth':'infinity'}}
  ).then(function(resp){
    if(resp.ok){r.st.textContent='done';r.el.className='uprow ok';return true;}
    r.st.textContent=failMsg(resp.status);r.el.className='uprow bad';
    return false;
  },function(){
    r.st.textContent='network error';r.el.className='uprow bad';return false;
  });
}
function setBusy(b){busy=b;mok.disabled=b;mcancel.disabled=b;}
function encPath(p){
  return p.split('/').map(function(s){return encodeURIComponent(s);}).join('/');
}
function nameFromRel(rel){var i=rel.lastIndexOf('/');return i>=0?rel.slice(i+1):rel;}
function isDotPath(rel){return rel.charAt(0)==='.'||rel.indexOf('/.')>=0;}
function mkcol(path){
  return fetch(path,{method:'MKCOL'}).then(function(r){return r.ok||r.status===405;},
    function(){return false;});
}
function propfindAll(url){
  return fetch(url,{method:'PROPFIND',headers:{'Depth':'infinity','Content-Type':'application/xml'},body:PROPFIND_BODY})
    .then(function(r){if(!r.ok)throw new Error('HTTP '+r.status);return r.text();})
    .then(function(text){
      var doc=new DOMParser().parseFromString(text,'application/xml');
      var resps=doc.getElementsByTagNameNS('DAV:','response');
      var base=stripSlash(url);
      var map={};
      for(var i=0;i<resps.length;i++){
        var hrefEl=resps[i].getElementsByTagNameNS('DAV:','href')[0];
        if(!hrefEl)continue;
        var href=stripSlash(hrefEl.textContent);
        if(href===base||href.indexOf(base+'/')!==0)continue;
        var rel;
        try{rel=decodeURIComponent(href.slice(base.length+1));}catch(e){continue;}
        var rt=resps[i].getElementsByTagNameNS('DAV:','resourcetype')[0];
        map[rel]=!!(rt&&rt.getElementsByTagNameNS('DAV:','collection').length);
      }
      return map;
    });
}
function openModal(m){
  if(busy)return;
  var n=sels().length;if(!n)return;
  mode=m;
  motitle.textContent=(m==='move'?'Move ':'Copy ')+n+' item'+(n===1?'':'s')+' to:';
  mok.textContent=m+' here';
  cur=base;
  modal.hidden=false;
  loadDir();
}
function closeModal(){modal.hidden=true;}
movebtn.addEventListener('click',function(){openModal('move');});
copybtn.addEventListener('click',function(){openModal('copy');});
mcancel.addEventListener('click',closeModal);
modal.addEventListener('click',function(e){if(e.target===modal)closeModal();});
if(!window.__escMove){window.__escMove=1; // once per SPA lifetime, live-resolved
document.addEventListener('keydown',function(e){
  if(e.key!=='Escape')return;
  var m=document.getElementById('modal-move');
  if(m&&!m.hidden)m.hidden=true;});}
mok.addEventListener('click',beginScan);
function beginScan(){
  if(busy)return;
  var sel=sels();
  if(!sel.length){closeModal();return;}
  setBusy(true);
  scan(sel).then(function(plan){
    closeModal();
    if(plan.conflicts.length){
      window.resolveDialog.open(plan.conflicts,{
        onApply:function(bulk){plan.bulk=bulk;executePlan(plan);},
        onClose:function(){setBusy(false);}
      });
    }
    else{executePlan(plan);}
  },function(){
    setBusy(false);closeModal();sumRow('could not scan the destination');
  });
}
function scan(sel){
  var verb=(mode==='move')?'MOVE':'COPY';
  var dest=cur;
  var items=sel.map(function(c){
    return{src:c.getAttribute('data-href').split('?')[0],
      name:c.getAttribute('data-name'),
      isDir:c.getAttribute('data-isdir')==='1'};
  });
  return propfindAll(dest).then(function(destMap){
    var plan={verb:verb,dest:dest,jobs:[],groups:[],conflicts:[]};
    var chain=Promise.resolve();
    items.forEach(function(it){
      var top=destMap[it.name];
      if(!it.isDir){
        if(top===undefined)plan.jobs.push({src:it.src,name:it.name});
        else addFileGroup(plan,it,dest+encPath(it.name),!!top);
        return;
      }
      if(top===undefined){plan.jobs.push({src:it.src,name:it.name});return;}
      if(top===false){addStructGroup(plan,it,dest+encPath(it.name));return;}
      chain=chain.then(function(){
        var destS=dest+encPath(it.name)+'/';
        return Promise.all([propfindAll(it.src),propfindAll(destS)]).then(function(res){
          var srcMap=res[0],destSMap=res[1];
          var group={kind:'folder',src:it.src,name:it.name,dest:dest+encPath(it.name),files:[]};
          Object.keys(srcMap).forEach(function(rel){
            if(srcMap[rel]!==false||isDotPath(rel))return;
            var f={rel:rel,dest:destS+encPath(rel),conflict:null};
            if(destSMap[rel]!==undefined){
              var cf=window.resolveDialog.makeConflict('file',f.dest,nameFromRel(rel),!!destSMap[rel]);
              f.conflict=cf;plan.conflicts.push(cf);
            }
            group.files.push(f);
          });
          plan.groups.push(group);
        });
      });
    });
    return chain.then(function(){return plan;});
  });
}
function addFileGroup(plan,it,dest,existingIsDir){
  var cf=window.resolveDialog.makeConflict('file',dest,it.name,existingIsDir);
  plan.groups.push({kind:'file',src:it.src,name:it.name,conflict:cf});
  plan.conflicts.push(cf);
}
function addStructGroup(plan,it,dest){
  var cf=window.resolveDialog.makeConflict('folderstruct',dest,it.name,false);
  plan.groups.push({kind:'folderstruct',src:it.src,name:it.name,dest:dest,conflict:cf});
  plan.conflicts.push(cf);
}
function executePlan(plan){
  setBusy(true);
  var ok=0,fail=0;
  // Best-effort batch total: one per top-level job, plus the files inside any
  // folder group already scanned. A folder-struct group's files are only
  // discovered during execution, so it counts as one until then.
  var total=plan.jobs.length;
  plan.groups.forEach(function(g){
    if(g.kind==='folder'&&g.files)total+=g.files.length;else total+=1;
  });
  batchTotal=total;
  var chain=Promise.resolve();
  plan.jobs.forEach(function(j){
    var r=makeRow(j.name);
    chain=chain.then(function(){
      return doOne(j.src,plan.dest+encPath(j.name),plan.verb,r)
        .then(function(good){if(good)ok++;else fail++;});
    });
  });
  plan.groups.forEach(function(g){
    chain=chain.then(function(){
      return executeGroup(g,plan).then(function(res){ok+=res.ok;fail+=res.fail;});
    });
  });
  chain.then(function(){
    setBusy(false);
    if(fail){
      sumRow(ok+' '+(mode==='move'?'moved':'copied')+', '+fail+' failed');
    }else{
      sumRow((mode==='move'?'Moved ':'Copied ')+ok+' item'+(ok===1?'':'s'));
      // The batch fully succeeded — leave edit mode. A failure keeps it on so
      // the selection survives for a retry.
      if(window.__setEditing)window.__setEditing(false);
      // The post-batch settle: the per-op metadata triggers are
      // fire-and-forget, so give the single refresh worker a second to drain
      // before the re-fetch (which itself re-queues as a safety net), and the
      // re-render lands with fresh sizes/thumbnails instead of placeholders.
      setTimeout(function(){window.refreshListing();},1000);
    }
  });
}
function executeGroup(g,plan){
  if(g.kind==='file')return applyConflict(g.conflict,g.src,plan);
  if(g.kind==='folderstruct')return executeStruct(g,plan);
  return executeFolderGroup(g,plan);
}
function applyConflict(cf,src,plan){
  var ex=cf.row.existing.value.trim(),inc=cf.row.incoming.value.trim();
  if(ex!==''&&ex!==inc)return applyFieldResolution(cf,src,ex,inc,plan.verb);
  if(plan.bulk==='overwrite')return applyOverwrite(cf,src,plan.verb);
  return Promise.resolve({ok:0,fail:0});
}
function applyFieldResolution(cf,src,ex,inc,verb){
  var parent=cf.dest.slice(0,cf.dest.lastIndexOf('/')+1);
  var ok=0,fail=0;
  var chain=Promise.resolve();
  if(ex!==cf.name){
    chain=chain.then(function(){
      var rb=makeRow(ex);
      return fetch(cf.dest,{method:'MOVE',headers:{'Destination':parent+encodeURIComponent(ex),'Overwrite':'F','Depth':'infinity'}})
        .then(function(resp){
          if(resp.ok){rb.st.textContent='backed up';rb.el.className='uprow ok';return true;}
          rb.st.textContent=failMsg(resp.status);rb.el.className='uprow bad';return false;
        },function(){rb.st.textContent='network error';rb.el.className='uprow bad';return false;});
    }).then(function(renamed){
      if(!renamed){fail++;return;}
      var r=makeRow(inc);
      return fetch(src,{method:verb,headers:{'Destination':parent+encodeURIComponent(inc),'Overwrite':'F','Depth':'infinity'}})
        .then(function(resp){
          if(resp.ok){r.st.textContent='done';r.el.className='uprow ok';ok++;}
          else{r.st.textContent=failMsg(resp.status);r.el.className='uprow bad';fail++;}
        },function(){r.st.textContent='network error';r.el.className='uprow bad';fail++;});
    });
  }else{
    chain=chain.then(function(){
      var r=makeRow(inc);
      return fetch(src,{method:verb,headers:{'Destination':parent+encodeURIComponent(inc),'Overwrite':'F','Depth':'infinity'}})
        .then(function(resp){
          if(resp.ok){r.st.textContent='done';r.el.className='uprow ok';ok++;}
          else{r.st.textContent=failMsg(resp.status);r.el.className='uprow bad';fail++;}
        },function(){r.st.textContent='network error';r.el.className='uprow bad';fail++;});
    });
  }
  return chain.then(function(){return{ok:ok,fail:fail};});
}
function applyOverwrite(cf,src,verb){
  var r=makeRow(cf.name);
  return fetch(src,{method:verb,headers:{'Destination':cf.dest,'Overwrite':'T','Depth':'infinity'}})
    .then(function(resp){
      if(resp.ok){r.st.textContent='done';r.el.className='uprow ok';return{ok:1,fail:0};}
      r.st.textContent=failMsg(resp.status);r.el.className='uprow bad';return{ok:0,fail:1};
    },function(){r.st.textContent='network error';r.el.className='uprow bad';return{ok:0,fail:1};});
}
function executeFolderGroup(g,plan){
  var verb=plan.verb;
  var srcBase=stripSlash(g.src);
  var ok=0,fail=0;
  var chain=Promise.resolve();
  var dirs=[];
  g.files.forEach(function(f){
    var parts=f.rel.split('/');
    var acc=g.dest+'/';
    for(var i=0;i<parts.length-1;i++){
      acc+=encodeURIComponent(parts[i])+'/';
      if(dirs.indexOf(acc)<0)dirs.push(acc);
    }
  });
  dirs.forEach(function(d){
    chain=chain.then(function(){return mkcol(d);});
  });
  g.files.forEach(function(f){
    chain=chain.then(function(){
      if(f.conflict){
        return applyConflict(f.conflict,srcBase+'/'+encPath(f.rel),plan).then(function(r){ok+=r.ok;fail+=r.fail;});
      }
      var r=makeRow(nameFromRel(f.rel));
      return doOne(srcBase+'/'+encPath(f.rel),f.dest,verb,r)
        .then(function(good){if(good)ok++;else fail++;});
    });
  });
  if(verb==='MOVE')chain=chain.then(function(){return cleanupFolder(g);});
  return chain.then(function(){return{ok:ok,fail:fail};});
}
function executeStruct(g,plan){
  var verb=plan.verb;
  var cf=g.conflict;
  var ex=cf.row.existing.value.trim(),inc=cf.row.incoming.value.trim();
  var parent=cf.dest.slice(0,cf.dest.lastIndexOf('/')+1);
  var resolved=(ex!==''&&ex!==inc);
  var target,chain=Promise.resolve();
  if(!resolved){
    if(plan.bulk!=='overwrite')return Promise.resolve({ok:0,fail:0});
    target=cf.dest;
    chain=chain.then(function(){
      return fetch(cf.dest,{method:'DELETE'}).then(function(){},function(){});
    });
  }else{
    target=parent+encodeURIComponent(inc);
    if(ex!==cf.name){
      chain=chain.then(function(){
        return fetch(cf.dest,{method:'MOVE',headers:{'Destination':parent+encodeURIComponent(ex),'Overwrite':'F','Depth':'0'}})
          .then(function(r){return r.ok;},function(){return false;});
      });
    }
  }
  return chain.then(function(){return mkcol(target);}).then(function(){
    return propfindAll(g.src);
  }).then(function(srcMap){
    var ok=0,fail=0;
    var rels=Object.keys(srcMap).filter(function(rel){
      return srcMap[rel]===false&&!isDotPath(rel);});
    var dirs=[];
    rels.forEach(function(rel){
      var parts=rel.split('/');
      var acc=target+'/';
      for(var i=0;i<parts.length-1;i++){
        acc+=encodeURIComponent(parts[i])+'/';
        if(dirs.indexOf(acc)<0)dirs.push(acc);
      }
    });
    var chain2=Promise.resolve();
    dirs.forEach(function(d){
      chain2=chain2.then(function(){return mkcol(d);});
    });
    rels.forEach(function(rel){
      chain2=chain2.then(function(){
        var r=makeRow(nameFromRel(rel));
        return doOne(stripSlash(g.src)+'/'+encPath(rel),target+'/'+encPath(rel),verb,r)
          .then(function(good){if(good)ok++;else fail++;});
      });
    });
    return chain2.then(function(){
      if(verb==='MOVE')
        return cleanupFolder({src:g.src,files:rels.map(function(rel){return{rel:rel};})});
    }).then(function(){return{ok:ok,fail:fail};});
  },function(){return{ok:0,fail:1};});
}
function cleanupFolder(g){
  var dirs={};
  g.files.forEach(function(f){
    var parts=f.rel.split('/');
    var acc='';
    for(var i=0;i<parts.length-1;i++){
      acc+=parts[i]+'/';
      dirs[acc]=true;
    }
  });
  var list=Object.keys(dirs);
  list.sort(function(a,b){return b.length-a.length;});
  var chain=Promise.resolve();
  var srcBase=stripSlash(g.src);
  list.forEach(function(rel){
    chain=chain.then(function(){
      return fetch(srcBase+'/'+encPath(rel),{method:'DELETE'}).then(function(){},function(){});
    });
  });
  chain=chain.then(function(){
    return fetch(srcBase,{method:'DELETE'}).then(function(){},function(){});
  });
  return chain;
}
})();
"""


# Rich-view folder creation: a "new folder" button opens a small modal and
# issues a single WebDAV MKCOL into the folder being viewed, so the gate
# permission-checks and audits it exactly like any other client. MKCOL onto an
# existing name returns 405, reported as "already exists"; success reloads.
JS_MKDIR = """
(function(){
var base=document.body.getAttribute('data-upload-url');
var btn=document.getElementById('btn-mkdir');
var modal=document.getElementById('modal-mkdir');
var nameEl=document.getElementById('mkdir-name');
var ok=document.getElementById('mkdir-ok');
var cancel=document.getElementById('mkdir-cancel');
if(!base||!btn||!modal||!ok||!cancel||!nameEl)return;
if(base.charAt(base.length-1)!=='/')base+='/';
function open(){nameEl.value='';modal.hidden=false;nameEl.focus();}
function close(){modal.hidden=true;}
btn.addEventListener('click',open);
cancel.addEventListener('click',close);
modal.addEventListener('click',function(e){if(e.target===modal)close();});
if(!window.__escMk){window.__escMk=1; // once per SPA lifetime, live-resolved
document.addEventListener('keydown',function(e){
  if(e.key!=='Escape')return;
  var m=document.getElementById('modal-mkdir');
  if(m&&!m.hidden)m.hidden=true;});}
nameEl.addEventListener('keydown',function(e){
  if(e.key==='Enter'){e.preventDefault();create();}});
ok.addEventListener('click',create);
function create(){
  var v=nameEl.value.trim();
  if(!v){nameEl.focus();return;}
  ok.disabled=true;cancel.disabled=true;
  fetch(base+encodeURIComponent(v),{method:'MKCOL'}).then(function(r){
    ok.disabled=false;cancel.disabled=false;
    if(r.ok){close();window.refreshListing();return;}
    close();
    var m=r.status===405?'a folder with that name already exists':
      (r.status===409?'that parent folder does not exist':'HTTP '+r.status);
    window.Notify.start(m).fail(m);
  },function(){ok.disabled=false;cancel.disabled=false;close();
    window.Notify.start('network error').fail('network error');});
}
})();
"""


# Bulk rename: with one or more items selected, the rename button opens a
# dialog listing every selected entry as an editable old-name -> new-name row.
# A prefix / suffix can be stamped onto all rows at once (each with its own
# text field), and Undo steps those stampings back. Nothing touches the server
# until Proceed: every row whose name actually changed is renamed with a
# WebDAV MOVE to the new name in the same folder (Overwrite:F, so an existing
# target is reported instead of clobbered). On any failure the dialog stays
# open so the names can be corrected and retried.
JS_RENAME = """
(function(){
var btn=document.getElementById('btn-rename');
var modal=document.getElementById('modal-rename');
if(!btn||!modal)return;
var listEl=document.getElementById('rename-list');
var okBtn=document.getElementById('rename-ok');
var cancelBtn=document.getElementById('rename-cancel');
var prefixIn=document.getElementById('rename-prefix');
var suffixIn=document.getElementById('rename-suffix');
var fromIn=document.getElementById('rename-from');
var toIn=document.getElementById('rename-to');
var addPre=document.getElementById('rename-addprefix');
var addSuf=document.getElementById('rename-addsuffix');
var replaceBtn=document.getElementById('rename-replace');
var undoBtn=document.getElementById('rename-undo');
var busy=false;
var undoStack=[];
function sels(){return [].slice.call(document.querySelectorAll('[data-name]'))
  .filter(function(c){return c.querySelector('.sel').checked;});}
function inputs(){return [].slice.call(listEl.querySelectorAll('.renamenew'));}
function open(){
  if(busy)return;
  var picked=sels();
  if(!picked.length)return;
  undoStack=[];
  prefixIn.value='';suffixIn.value='';fromIn.value='';toIn.value='';
  listEl.textContent='';
  picked.forEach(function(c){
    var name=c.getAttribute('data-name');
    var href=(c.getAttribute('data-href')||'').split('?')[0];
    var isdir=c.getAttribute('data-isdir')==='1';
    var row=document.createElement('div');row.className='renamerow';
    var old=document.createElement('span');old.className='renameold';
    old.textContent=name+(isdir?'/':'');old.title=name;
    var arrow=document.createElement('span');arrow.className='renamearrow';
    arrow.textContent='\u2192';
    var inp=document.createElement('input');inp.type='text';
    inp.className='renamenew';inp.value=name;
    inp.setAttribute('data-orig',name);
    inp.setAttribute('data-href',href);
    inp.setAttribute('data-isdir',isdir?'1':'0');
    inp.addEventListener('keydown',function(e){
      if(e.key==='Enter'){e.preventDefault();proceed();}});
    row.appendChild(old);row.appendChild(arrow);row.appendChild(inp);
    listEl.appendChild(row);
  });
  modal.hidden=false;
  var first=listEl.querySelector('.renamenew');if(first)first.focus();
}
function close(){modal.hidden=true;}
function applyAffix(isPrefix){
  var txt=isPrefix?prefixIn.value:suffixIn.value;
  var rows=inputs();
  if(!rows.length)return;
  undoStack.push(rows.map(function(i){return i.value;}));
  rows.forEach(function(i){
    if(isPrefix){i.value=txt+i.value;return;}
    // A suffix lands before the file extension (note.txt -> note-x.txt), not
    // after it. Folders, extension-less names, leading-dot names (.gitignore)
    // and a trailing dot have no extension to split on, so it appends.
    var name=i.value;
    var isdir=i.getAttribute('data-isdir')==='1';
    var dot=name.lastIndexOf('.');
    if(isdir||dot<=0||dot===name.length-1){i.value=name+txt;}
    else{i.value=name.slice(0,dot)+txt+name.slice(dot);}
  });
}
function applyReplace(){
  var from=fromIn.value,to=toIn.value;
  if(!from)return;
  var rows=inputs();
  if(!rows.length)return;
  undoStack.push(rows.map(function(i){return i.value;}));
  rows.forEach(function(i){i.value=i.value.split(from).join(to);});
}
function undo(){
  if(!undoStack.length)return;
  var prev=undoStack.pop();
  inputs().forEach(function(i,idx){if(idx<prev.length)i.value=prev[idx];});
}
function proceed(){
  if(busy)return;
  var jobs=inputs().filter(function(i){
    var v=i.value.trim();
    return v&&v!==i.getAttribute('data-orig');});
  if(!jobs.length){close();return;}
  busy=true;okBtn.disabled=true;cancelBtn.disabled=true;
  var note=window.Notify.start('Renaming\u2026');
  Promise.all(jobs.map(function(i){
    var src=i.getAttribute('data-href');
    var isdir=i.getAttribute('data-isdir')==='1';
    var bare=src.replace(/\\/+$/,'');
    var parent=bare.slice(0,bare.lastIndexOf('/')+1);
    var dest=parent+encodeURIComponent(i.value.trim())+(isdir?'/':'');
    return fetch(src,{method:'MOVE',headers:{'Destination':dest,
      'Overwrite':'F','Depth':'infinity'}})
      .then(function(r){return r.ok;},function(){return false;});
  })).then(function(res){
    busy=false;okBtn.disabled=false;cancelBtn.disabled=false;
    var fail=res.filter(function(x){return !x;}).length;
    if(fail){
      note.fail(fail+' of '+res.length+
        ' could not be renamed (a name may already exist)');
      if(window.refreshListing)window.refreshListing();
      close();
      return;
    }
    note.succeed('Renamed '+jobs.length+' item'+(jobs.length===1?'':'s'));
    close();
    if(window.__setEditing)window.__setEditing(false);
    if(window.refreshListing)window.refreshListing();
  });
}
btn.addEventListener('click',open);
cancelBtn.addEventListener('click',function(){if(!busy)close();});
modal.addEventListener('click',function(e){if(e.target===modal&&!busy)close();});
addPre.addEventListener('click',function(){applyAffix(true);});
addSuf.addEventListener('click',function(){applyAffix(false);});
replaceBtn.addEventListener('click',applyReplace);
undoBtn.addEventListener('click',undo);
okBtn.addEventListener('click',proceed);
if(!window.__escRename){window.__escRename=1;
document.addEventListener('keydown',function(e){
  if(e.key!=='Escape')return;
  var m=document.getElementById('modal-rename');
  if(m&&!m.hidden)m.hidden=true;});}
})();
"""


# Bulk download, two entry points sharing one POST. The top "download folder"
# button always zips the whole folder -- it deliberately ignores the selection,
# so browsing or selecting never changes what it downloads. The edit-row icon
# downloads just the selection: one filename per form field, posted to the
# folder being viewed with a `download` marker. A selection of several entries,
# or of folders, is zipped; a single selected *file* is streamed back plain with
# an attachment disposition -- the response header (not a client-side <a
# download> link) is what makes the browser save it, because the download
# attribute is ignored cross-origin and a synthetic click can lack the user
# activation a download needs. Streaming (no JS buffering) keeps even a
# multi-gigabyte selection from eating memory.
JS_DOWNLOAD = """
(function(){
function post(names){
  var form=document.createElement('form');
  form.method='POST';
  /* A selection downloads from a URL distinct from the bare folder ZIP, so a
     browser that remembers "I already downloaded this URL" -- Firefox for
     Android raises a "download <name> again?" prompt keyed on the URL -- never
     conflates the two. The selection still rides in the POST body (the server
     reads the body, never the query), so the query is only a URL uniquifier:
     the single item's name when there is exactly one (the common case, short
     enough to be safe), a generic marker otherwise. */
  var q='?download=1';
  if(names.length===1)q+='&item='+encodeURIComponent(names[0]);
  else if(names.length>1)q+='&sel=1';
  form.action=window.location.pathname+q;
  names.forEach(function(n){
    var inp=document.createElement('input');
    inp.type='hidden';inp.name='items';inp.value=n;
    form.appendChild(inp);
  });
  document.body.appendChild(form);
  form.submit();
  setTimeout(function(){form.remove();},1000);
}
// Top button: the whole folder, never reacting to the selection.
var btn=document.getElementById('btn-download');
if(btn)btn.addEventListener('click',function(){post([]);});
// Edit-row icon: just the selection (disabled while it is empty, so the
// guard here is belt-and-braces).
var selbtn=document.getElementById('btn-dl-sel');
if(selbtn)selbtn.addEventListener('click',function(){
  var names=[].slice.call(document.querySelectorAll('[data-name]'))
    .filter(function(c){return c.querySelector('.sel').checked;})
    .map(function(c){return c.getAttribute('data-name');});
  if(names.length)post(names);
});
})();
"""


def _abs(environ, rel):
    """Absolute, server-relative URL for a share-relative path (percent-quoted).

    ``SCRIPT_NAME`` holds the mount prefix (``/data``); ``rel`` is the
    share-relative path (``/mika/``). Quoting the whole path keeps ``/``
    separators while escaping spaces / non-ASCII in names.
    """
    return (environ.get("SCRIPT_NAME") or "") + quote(rel, safe="/")


def _query_flag(qs, key):
    """True when ``?key`` is present and not an explicit off value.

    ``?hidden`` (bare) and ``?hidden=1`` are both on; ``?hidden=0`` is off.
    """
    try:
        found = parse_qs(qs or "", keep_blank_values=True)
    except Exception:  # noqa: BLE001 - a malformed query must not 500 the page
        return False
    if key not in found:
        return False
    val = found[key][0].strip().lower()
    if val == "":
        return True
    return val not in ("0", "false", "off", "no")


# Columns the listing can be sorted by (the ``?sort=`` values).
SORT_KEYS = ("name", "size", "date")
# Direction applied when a column is first clicked: alphabetical for names,
# but biggest-first / newest-first for size and modified.
SORT_DEFAULT_DIR = {"name": "asc", "size": "desc", "date": "desc"}


def _sort_params(qs):
    """``(sort_key, desc)`` from the query string, with safe defaults.

    ``?sort=name|size|date`` picks the column (default ``name``); anything
    unrecognised falls back to ``name``. ``?dir=desc`` flips the direction;
    anything else (including a missing ``dir``) is ascending.
    """
    try:
        found = parse_qs(qs or "", keep_blank_values=True)
    except Exception:  # noqa: BLE001 - a malformed query must not 500 the page
        found = {}
    sort = (found.get("sort") or ["name"])[0].strip().lower()
    if sort not in SORT_KEYS:
        sort = "name"
    direction = (found.get("dir") or ["asc"])[0].strip().lower()
    return sort, direction in ("desc", "descending")


def _sort_value(entry, sort_key):
    """The sortable value of an entry for ``sort_key`` (``0``/``\"\"`` if absent).

    A directory's ``size`` is its precomputed recursive size (the caller sets it
    from ``.folder_metadata/``), or ``None`` when the reconciler has not reached
    it yet — treated as ``0`` either way. Directories still lead their own group
    whatever the direction, because the dirs-first pass runs last.
    """
    if sort_key == "size":
        size = entry["size"]
        return size if isinstance(size, (int, float)) else 0
    if sort_key == "date":
        modified = entry["last_modified"]
        return modified if isinstance(modified, (int, float)) else 0
    return entry["name"].lower()


def _sort_entries(entries, sort_key, desc):
    """Sort listing entries in place: directories first, then by ``sort_key``.

    Directories always lead, whatever the direction. Within each group rows
    follow the chosen column in the requested direction, ties broken by name so
    the order is deterministic. Three stable passes give exactly that: name is
    the deterministic base, the chosen value is then applied with the direction
    (equal values keep the name order), and the dirs-first pass runs last so
    each group keeps the value order from the previous pass.
    """
    entries.sort(key=lambda e: e["name"].lower())
    entries.sort(key=lambda e: _sort_value(e, sort_key), reverse=desc)
    entries.sort(key=lambda e: not e["is_dir"])


def _url_with(qs, **updates):
    """The current query string with ``updates`` applied, as ``?a=b&...`` (or ``""``).

    A value of ``None`` drops that key. The sort links and the hidden toggle
    each use it so they preserve one another's state (and any unknown param).
    """
    try:
        found = parse_qs(qs or "", keep_blank_values=True)
    except Exception:  # noqa: BLE001 - a malformed query must not 500 the page
        found = {}
    merged = {key: vals[0] for key, vals in found.items()}
    for key, val in updates.items():
        if val is None:
            merged.pop(key, None)
        else:
            merged[key] = val
    return ("?" + urlencode(merged)) if merged else ""


def _sortbar_link(qs, sort_key, desc, column, label):
    """One link of the compact sort bar (shared by both views).

    The active column shows its direction and flips on a click; an inactive
    column switches to that column's default direction. The rest of the query
    string — notably ``ui=grid`` — rides along via ``_url_with``.
    """
    if sort_key == column:
        href = _url_with(qs, dir="asc" if desc else "desc")
        arrow = " \u2193" if desc else " \u2191"
        cls = ' class="active"'
    else:
        href = _url_with(qs, sort=column, dir=SORT_DEFAULT_DIR[column])
        arrow = ""
        cls = ""
    return f'<a href="{href}"{cls}>{label}{arrow}</a>'


def _sortbar_nav(qs, sort_key, desc):
    """The compact name/size/date sort bar, as a ``<nav>``.

    The grid's only sort control (it has no table headers), so it is always
    shown there. The table view sorts via its ``<th>`` links on wide screens
    (where this bar is hidden) and falls back to it on narrow screens, where
    the ``<thead>`` is hidden.
    """
    return (
        '<nav class="sortbar" aria-label="sort">'
        '<span class="lbl">sort</span>'
        + _sortbar_link(qs, sort_key, desc, "name", "name")
        + _sortbar_link(qs, sort_key, desc, "size", "size")
        + _sortbar_link(qs, sort_key, desc, "date", "date")
        + "</nav>"
    )


def human_size(num):
    """Human-readable byte size, base-1024 (``1.5 MiB``), or ``–`` for None."""
    if num is None:
        return "–"
    try:
        n = float(num)
    except (TypeError, ValueError):
        return "–"
    if n < 1024:
        return f"{int(n)} B"
    for unit in ("KiB", "MiB", "GiB", "TiB", "PiB"):
        n /= 1024.0
        if n < 1024:
            return f"{n:.1f} {unit}"
    return f"{n:.0f} PiB"


def _read_folder_size(fs_root, segments):
    """Precomputed recursive size of a directory, or ``None`` if unavailable.

    Reads ``<dir>/.folder_metadata/size.json`` — written by the folder-metadata
    reconciler — straight off the filesystem: this middleware runs as the server
    user and does not go over WebDAV, so the ``.folder_metadata`` 403 that other
    viewers would hit is irrelevant here. Missing, malformed or unreadable
    metadata yields ``None`` and the row falls back to the ``–`` placeholder, so
    a folder the reconciler has not reached yet degrades gracefully rather than
    showing a wrong number.
    """
    if not fs_root:
        return None
    path = os.path.join(fs_root, *segments, ".folder_metadata", "size.json")
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return None
    size = data.get("size") if isinstance(data, dict) else None
    return size if isinstance(size, (int, float)) else None


def _has_thumb(fs_root, segments, name):
    """True when the reconciler has already written a thumbnail for ``name``.

    The listing never guesses which files *can* be thumbnailed — it only asks
    whether ``.folder_metadata/thumbs/<name>`` exists, so the set of
    thumbnailed formats stays owned by the reconciler alone. A missing thumb
    makes the caller fall back to the file-type icon.
    """
    if not fs_root or not name:
        return False
    path = os.path.join(fs_root, *segments, ".folder_metadata", "thumbs", name)
    return os.path.isfile(path)


def _is_grid(qs):
    """True when ``?ui=grid`` selects the grid view.
    The table listing is the default; anything else (absent, ``table``, a
    typo) renders it. ``?ui=rich`` is still accepted as the old name for the
    grid so bookmarked/shareable links keep working.
    """
    try:
        found = parse_qs(qs or "", keep_blank_values=True)
    except Exception:  # noqa: BLE001 - a malformed query must not 500 the page
        return False
    return (found.get("ui") or [""])[0].strip().lower() in ("grid", "rich")


def _time_attrs(epoch):
    """``(iso_z, fallback_text)`` for a ``<time>`` element from epoch seconds.

    ``iso_z`` is the machine-readable UTC instant the JS localiser consumes;
    ``fallback_text`` is a server-local ``30 Dec 2026 16:57`` rendering shown
    when JS is off.
    """
    try:
        iso = datetime.fromtimestamp(float(epoch), tz=timezone.utc).strftime(
            "%Y-%m-%dT%H:%M:%SZ"
        )
    except (ValueError, OSError, OverflowError, TypeError):
        return "", ""
    try:
        dt = datetime.fromtimestamp(float(epoch))
        fb = f"{dt.day} {dt.strftime('%b')} {dt.year} {dt.strftime('%H:%M')}"
    except (ValueError, OSError, OverflowError, TypeError):
        fb = iso
    return iso, fb


# -- Streaming ZIP download --------------------------------------------------
#
# A bulk download is assembled on the fly and streamed straight to the client:
# no temp file (PrivateTmp makes /tmp a RAM-backed tmpfs, so a temp zip would
# buffer the whole archive in memory) and no RAM ceiling (file data is read and
# deflated in 64 KiB chunks). wsgidav has no archive support, and Python's
# zipfile needs a seekable stream an HTTP response is not, so the archive is
# written by hand: a local header per file, a data descriptor after each file's
# compressed bytes (flag bit 3 lets the header go out before the CRC/size are
# known), and a central directory + end record at the very end. Only the central
# directory (headers, never file data) is held in memory.

_LOCAL_SIG = 0x04034B50
_CD_SIG = 0x02014B50
_EOCD_SIG = 0x06054B50
_DD_SIG = 0x08074B50
_FLAG_DD = 0x0008  # a data descriptor follows each file's compressed data
_FLAG_UTF8 = 0x0800  # filenames are UTF-8
_ZIP_CHUNK = 65536
_ZIP_LEVEL = 6
# Directories that hold derived data, never user files: never zipped.
_ZIP_SKIP_DIRS = frozenset({".folder_metadata"})


def _zip_dos_dt(epoch):
    """(dos_time, dos_date) for a ZIP entry's timestamps.

    DOS timestamps start at 1980; anything earlier (or unparsable) becomes
    1980-01-01, which is what zipfile itself writes for a zero mtime.
    """
    if not epoch:
        return 0, 0x21
    try:
        dt = datetime.fromtimestamp(epoch, tz=timezone.utc)
    except (OverflowError, OSError, ValueError):
        return 0, 0x21
    if dt.year < 1980:
        return 0, 0x21
    dos_time = (dt.hour << 11) | (dt.minute << 5) | (dt.second // 2)
    dos_date = ((dt.year - 1980) << 9) | (dt.month << 5) | dt.day
    return dos_time, dos_date


def _collect_zip_entries(world_writable, folders, segments, fs_root, selection):
    """Files to put in the download zip, as {name, path, mtime} dicts.

    Mirrors the listing's permission filter exactly: a child is included only
    when ``resolve_permission`` returns a permission for it — the same call the
    listing and the gate make — so the archive can never contain a file the
    viewer would be 403'd on. ``.folder_metadata`` (derived data) and symlinks
    are always skipped: the DAV layer refuses to follow symlinks, so the zip
    must not either.

    ``selection`` is None (zip everything readable under ``segments``,
    recursively) or a list of names inside ``segments`` (each a file, or a
    folder to recurse into). Selection names come from the client, so they are
    sanitised: anything that is not a plain filename (a separator, "..", a NUL)
    is dropped, which also rules out traversal out of the share.
    """
    files = []
    disk_root = os.path.join(fs_root, *segments)

    def add(disk_dir, prefix, segs):
        try:
            names = sorted(os.listdir(disk_dir))
        except OSError:
            return
        for name in names:
            if name in _ZIP_SKIP_DIRS:
                continue
            child_segs = segs + [name]
            perm, _ = resolve_permission(world_writable, folders, child_segs)
            if perm is None:
                continue  # would 403 -> do not include (and do not leak)
            disk_path = os.path.join(disk_dir, name)
            if os.path.islink(disk_path):
                continue  # the DAV layer will not follow it; neither do we
            if os.path.isdir(disk_path):
                add(disk_path, prefix + name + "/", child_segs)
            elif os.path.isfile(disk_path):
                try:
                    mtime = os.path.getmtime(disk_path)
                except OSError:
                    mtime = 0
                files.append(
                    {"name": prefix + name, "path": disk_path, "mtime": mtime}
                )

    if selection is None:
        add(disk_root, "", list(segments))
        return files

    for name in selection:
        # Sanitise: a plain filename only (no traversal, no NUL, no separator).
        if (
            not name
            or "\x00" in name
            or "/" in name
            or "\\" in name
            or name in (".", "..")
            or name in _ZIP_SKIP_DIRS
        ):
            continue
        child_segs = segments + [name]
        perm, _ = resolve_permission(world_writable, folders, child_segs)
        if perm is None:
            continue
        disk_path = os.path.join(disk_root, name)
        if os.path.islink(disk_path):
            continue
        if os.path.isdir(disk_path):
            add(disk_path, name + "/", child_segs)
        elif os.path.isfile(disk_path):
            try:
                mtime = os.path.getmtime(disk_path)
            except OSError:
                mtime = 0
            files.append({"name": name, "path": disk_path, "mtime": mtime})
    files.sort(key=lambda f: f["name"].lower())
    return files


def _zip_filename(segments):
    """A safe ASCII archive name for the current folder (e.g. "mika.zip")."""
    base = segments[-1] if segments else "download"
    safe = "".join(
        c if (c.isascii() and (c.isalnum() or c in "-_..")) else "_" for c in base
    ).strip("._")
    return (safe or "download") + ".zip"


def _content_disposition_attachment(filename):
    """A Content-Disposition that forces a download, carrying *filename*.

    The plain ``filename`` is an ASCII fallback for very old clients; the RFC
    5987 ``filename*`` carries the real name percent-encoded as UTF-8, so a
    non-ASCII name (e.g. Chinese) survives the header intact.
    """
    fallback = "".join(
        c if (c.isascii() and (c.isalnum() or c in "-.")) else "_"
        for c in filename
    ).strip("._") or "download"
    quoted = quote(filename, safe="")
    return (
        'attachment; filename="' + fallback + '"; '
        + "filename*=UTF-8''" + quoted
    )


def _stream_file(path):
    """Yield the bytes of *path* in chunks -- a streaming single-file download.

    The read loop mirrors ``_stream_zip`` but without the archive framing, so a
    single-file download never buffers the whole file in memory. A file that
    vanishes before reading yields nothing rather than raising.
    """
    try:
        fh = open(path, "rb")
    except OSError:
        return
    with fh:
        while True:
            chunk = fh.read(_ZIP_CHUNK)
            if not chunk:
                break
            yield chunk


def _stream_zip(file_entries):
    """Yield the bytes of a ZIP archive built from *file_entries*, streaming.

    Each entry is a ``{name, path, mtime}`` dict. File data is read and deflated
    in ``_ZIP_CHUNK`` pieces and yielded immediately, so memory stays flat no
    matter how large the archive is; only the central directory is buffered (and
    it holds headers, not data). A file that vanishes between collection and
    reading is skipped cleanly rather than corrupting the stream.
    """
    central = bytearray()
    offset = 0
    n = 0
    for ent in file_entries:
        try:
            fh = open(ent["path"], "rb")
        except OSError:
            continue  # source vanished; skip it without corrupting the archive
        name = ent["name"].encode("utf-8")
        dos_t, dos_d = _zip_dos_dt(ent.get("mtime"))
        co = zlib.compressobj(_ZIP_LEVEL, zlib.DEFLATED, -zlib.MAX_WBITS)
        local = struct.pack(
            "<IHHHHHIIIHH",
            _LOCAL_SIG,
            20,
            _FLAG_DD | _FLAG_UTF8,
            8,
            dos_t,
            dos_d,
            0,
            0,
            0,
            len(name),
            0,
        )
        yield local
        yield name
        crc = 0
        usize = 0
        csize = 0
        with fh:
            while True:
                chunk = fh.read(_ZIP_CHUNK)
                if not chunk:
                    break
                crc = zlib.crc32(chunk, crc)
                usize += len(chunk)
                comp = co.compress(chunk)
                if comp:
                    csize += len(comp)
                    yield comp
        comp = co.flush()  # finalise the deflate stream (reaches EOF)
        if comp:
            csize += len(comp)
            yield comp
        crc &= 0xFFFFFFFF
        yield struct.pack("<IIII", _DD_SIG, crc, csize, usize)
        central += struct.pack(
            "<IHHHHHHIIIHHHHHII",
            _CD_SIG,
            20,
            20,
            _FLAG_UTF8,
            8,
            dos_t,
            dos_d,
            crc,
            csize,
            usize,
            len(name),
            0,
            0,
            0,
            0,
            0,
            offset,
        )
        central += name  # a CD record is the 46-byte header FOLLOWED by the name
        offset += len(local) + len(name) + csize + 16
        n += 1

    cd = bytes(central)
    yield cd
    yield struct.pack("<IHHHHIIH", _EOCD_SIG, 0, 0, n, n, len(cd), offset, 0)


class Listing:
    """WSGI middleware: render a permission-aware HTML directory listing."""

    def __init__(self, wsgidav_app, next_app, config):
        self.next_app = next_app
        # world_writable lives in the gate's config block (same values the gate
        # uses); resolve_permission needs it to reproduce the boundary exactly.
        conf = (config or {}).get("tailscale_identity") or {}
        self._world_writable = tuple(
            conf.get("world_writable", DEFAULT_WORLD_WRITABLE)
        )

    # -- request handling --------------------------------------------------
    def __call__(self, environ, start_response):
        method = (environ.get("REQUEST_METHOD") or "GET").upper()
        # A POST carrying the download marker is a bulk zip download: stream it.
        # It is a *read* (the gate has already classified it as one and attached
        # the viewer's identity); every file is re-checked as it is collected.
        if method == "POST" and is_download_request(environ):
            return self._handle_download(environ, start_response)
        if method == "PROPFIND":
            return self._handle_propfind(environ, start_response)
        if method not in ("GET", "HEAD"):
            return self.next_app(environ, start_response)

        provider = environ.get("wsgidav.provider")
        if not provider:
            return self.next_app(environ, start_response)

        path = environ.get("PATH_INFO") or ""
        try:
            dav_res = provider.get_resource_inst(path, environ)
        except Exception:  # noqa: BLE001 - an unlisted path falls through to the
            return self.next_app(environ, start_response)  # DAV layer (404 etc.)

        if not dav_res or not dav_res.is_collection:
            # A file (or nothing): let the DAV layer serve it.
            return self.next_app(environ, start_response)

        # Canonicalise to a trailing slash so relative links resolve correctly
        # (the stock dir_browser does the same via its `directory_slash`).
        if not path.endswith("/"):
            location = _abs(environ, path) + "/"
            qs = environ.get("QUERY_STRING") or ""
            if qs:
                location += "?" + qs
            start_response(
                "301 Moved Permanently",
                [("Location", location), ("Content-Length", "0")],
            )
            return [b""]

        # Trigger 2: queue a targeted metadata refresh for this folder every
        # time it is opened — a safety net for mutation triggers that raced or
        # lagged behind a burst of writes. Fire-and-forget; the current render
        # is unaffected and degrades gracefully. See the helper.
        self._maybe_refresh_browsed(provider, path)

        qs = environ.get("QUERY_STRING") or ""
        show_hidden = _query_flag(qs, "hidden")
        # ?ui=grid opts into the grid view; anything else is the table listing.
        # Both render the same permission-filtered entries over the same chrome.
        view = "grid" if _is_grid(qs) else "table"
        body = self._render_page(
            environ, dav_res, path, show_hidden, view
        ).encode("utf-8")
        headers = [
            ("Content-Type", "text/html; charset=utf-8"),
            ("Content-Length", str(len(body))),
            ("Cache-Control", "private"),
        ]
        start_response("200 OK", headers)
        if method == "HEAD":
            return []
        return [body]

    def _parse_selection(self, environ):
        """The selection from the POST body, or None for "the whole folder".

        The JS posts a form (application/x-www-form-urlencoded) carrying one
        "items" field per selected filename. An empty body (or a missing /
        oversized Content-Length) means "no selection" -> zip the whole folder.
        A selection is a list of short names, so it is read whole with a generous
        cap; a body larger than the cap is treated as "whole folder" rather than
        buffered without bound.
        """
        try:
            length = int(environ.get("CONTENT_LENGTH") or 0)
        except ValueError:
            length = 0
        if length <= 0 or length > 16 * 1024 * 1024:
            return None
        stream = environ.get("wsgi.input")
        if stream is None:
            return None
        try:
            raw = stream.read(length)
        except Exception:  # noqa: BLE001 - a broken body degrades to whole folder
            return None
        body = raw.decode("utf-8", "replace")
        ctype = (environ.get("CONTENT_TYPE") or "").lower()
        if "x-www-form-urlencoded" in ctype:
            names = parse_qs(body, keep_blank_values=True).get("items", [])
        else:
            names = body.splitlines()
        names = [n.strip() for n in names]
        return [n for n in names if n] or None

    def _handle_download(self, environ, start_response):
        """Stream a ZIP of the current folder (or the POSTed selection).

        This is a read: the gate has already classified it as one (see
        ``is_read_request``) and handed us the request with the viewer's identity
        attached. Every file is re-checked with ``resolve_permission`` as it is
        collected, so the archive can never leak a file the viewer could not open
        in the listing.
        """
        identity = environ.get("tailscale.identity") or {}
        folders = identity.get("folders") or GUEST_FOLDERS
        path = environ.get("PATH_INFO") or ""
        segments = [seg for seg in path.split("/") if seg and seg != "."]
        provider = environ.get("wsgidav.provider")
        fs_root = getattr(provider, "root_folder_path", "") if provider else ""
        selection = self._parse_selection(environ)
        files = []
        if fs_root:
            files = _collect_zip_entries(
                self._world_writable, folders, segments, fs_root, selection
            )
        # A single selected *file* downloads as a plain file, not a zip: stream
        # its bytes back with an attachment disposition. The response header --
        # not a client-side <a download> attribute -- is what makes the browser
        # save the file instead of opening it. A single selected folder still
        # zips: its entries carry a "folder/" prefix, so the bare-name check
        # below does not match.
        if (
            selection is not None
            and len(selection) == 1
            and len(files) == 1
            and files[0]["name"] == selection[0]
        ):
            ent = files[0]
            start_response(
                "200 OK",
                [
                    ("Content-Type", "application/octet-stream"),
                    (
                        "Content-Disposition",
                        _content_disposition_attachment(ent["name"]),
                    ),
                    ("Cache-Control", "no-store"),
                    ("X-Content-Type-Options", "nosniff"),
                ],
            )
            return _stream_file(ent["path"])
        zip_name = _zip_filename(segments)
        headers = [
            ("Content-Type", "application/zip"),
            ("Content-Disposition", f'attachment; filename="{zip_name}"'),
            ("Cache-Control", "no-store"),
            ("X-Content-Type-Options", "nosniff"),
        ]
        start_response("200 OK", headers)
        return _stream_zip(files)

    def _maybe_refresh_browsed(self, provider, path):
        """Trigger 2: queue a targeted metadata refresh for the folder being
        browsed — every time it is opened, not only when metadata is missing.

        The gate's per-mutation triggers are fire-and-forget: a change landing
        while the worker is mid-walk is re-queued, but a burst of uploads can
        still leave the last write racing the final refresh, and one slow folder
        delays everything queued behind it. The 15-min timer is the backstop but
        far too slow to rely on. So opening a folder — the moment its sizes and
        thumbnails are looked at — queues its own refresh as a safety net. It is
        cheap and bounded: metadata_trigger dedupes (repeated views of a folder
        already pending or refreshing collapse to one), and the targeted refresh
        recomputes from direct files plus children's stored sizes and skips
        unchanged writes, so an up-to-date folder costs a directory listing,
        not a subtree walk. The current render is never waited on: it degrades
        to placeholders, and the next view is complete. The share root is
        folders-only and is never queued.
        """
        fs_root = getattr(provider, "root_folder_path", "") or ""
        if not fs_root:
            return
        segments = [seg for seg in path.split("/") if seg and seg != "."]
        if not segments:
            return
        metadata_trigger.maybe_recalc(os.path.join(fs_root, *segments))

    # -- PROPFIND filtering -------------------------------------------------
    def _handle_propfind(self, environ, start_response):
        """Pass a PROPFIND through, then drop responses the viewer may not open.

        Dolphin and other WebDAV clients enumerate with PROPFIND, which the
        HTML rendering above never sees: RequestResolver lists the raw
        filesystem, so without this a client would show folders (and root-only
        entries) that the gate 403s -- the same visible-but-denied leak the HTML
        listing already avoids. The gate has already allowed the request itself
        (a denied path never reaches a 207), so only the *children* are filtered.
        """
        captured = {}

        def capture(status, headers, exc_info=None):
            captured["status"] = status
            captured["headers"] = list(headers)
            # The real start_response is deferred until the body is filtered so
            # Content-Length can be recomputed; nothing is streamed to the
            # client before that. Return a no-op writer (RequestResolver hands
            # the body back via the iterator, not through write()).
            return lambda data: None

        body = b"".join(self.next_app(environ, capture))
        status = captured.get("status", "")
        if status.startswith("207"):
            body = self._filter_propfind(body, environ)
        headers = [
            (k, v)
            for (k, v) in captured.get("headers", [])
            if k.lower() != "content-length"
        ]
        headers.append(("Content-Length", str(len(body))))
        start_response(status, headers)
        return [body]

    @staticmethod
    def _href_segments(href, script):
        """Share-relative segments for a multistatus ``href``.

        The href is the full server path (``/data/goneweird/``, possibly
        percent-encoded); strip the mount prefix (``SCRIPT_NAME``) and decode so
        the result lines up with what ``resolve_permission`` expects.
        """
        decoded = unquote(href or "")
        if script and decoded.startswith(script):
            rel = decoded[len(script):]
        else:
            rel = decoded
        return [seg for seg in rel.split("/") if seg and seg != "."]

    def _filter_propfind(self, body, environ):
        """Remove ``<D:response>`` entries the viewer has no privilege for.

        Drops a response when ``resolve_permission`` returns None for its path
        -- exactly the set the gate would 403 -- so a client never sees an entry
        it cannot open. The collection being listed is always kept (the gate
        allowed the PROPFIND that produced it). Anything unparseable, or not a
        multistatus, is passed through untouched; so is a body with nothing to
        drop, which stays byte-identical to what RequestResolver produced.
        """
        try:
            root = ET.fromstring(body)
        except ET.ParseError:
            return body
        if root.tag != _DAV_MULTISTATUS:
            return body
        identity = environ.get("tailscale.identity") or {}
        folders = identity.get("folders") or GUEST_FOLDERS
        script = environ.get("SCRIPT_NAME") or ""
        coll_segs = [
            seg
            for seg in (environ.get("PATH_INFO") or "").split("/")
            if seg and seg != "."
        ]
        kept = []
        dropped = 0
        for child in list(root):
            if child.tag != _DAV_RESPONSE:
                kept.append(child)  # not a response; leave it alone
                continue
            href_el = child.find(_DAV_HREF)
            segs = self._href_segments(
                href_el.text if href_el is not None else "", script
            )
            if segs == coll_segs:  # the collection itself
                kept.append(child)
                continue
            perm, _ = resolve_permission(self._world_writable, folders, segs)
            if perm is None:
                dropped += 1  # would 403 -> do not show (and do not leak)
            else:
                kept.append(child)
        if not dropped:
            return body
        root.clear()
        for child in kept:
            root.append(child)
        xml = ET.tostring(root, encoding="unicode")
        return ("<?xml version='1.0' encoding='UTF-8'?>\n" + xml).encode("utf-8")

    # -- listing -----------------------------------------------------------
    def _visible_entries(self, dav_res, path, show_hidden, folders):
        """Children of ``path`` this viewer may see, in name order.

        A child is dropped when ``resolve_permission`` returns None — i.e. the
        gate would 403 on it — so the listing never reveals a folder the viewer
        cannot enter. Dot-entries are dropped unless ``show_hidden``. The caller
        applies the requested sort (``_sort_entries``); name order is the
        deterministic base it builds on.
        """
        segments = [seg for seg in path.split("/") if seg and seg != "."]
        dir_info = dav_res.get_directory_info()
        children = dir_info or dav_res.get_descendants(depth="1", add_self=False)

        entries = []
        for res in children:
            try:
                name = res.get_display_name()
            except Exception:  # noqa: BLE001 - skip an unreadable child, don't 500
                continue
            if not show_hidden and name.startswith("."):
                continue
            child_segments = segments + [name]
            perm, _ = resolve_permission(self._world_writable, folders, child_segments)
            if perm is None:
                continue  # would 403 -> do not show (and do not leak)
            is_dir = bool(res.is_collection)
            entries.append(
                {
                    "name": name,
                    "is_dir": is_dir,
                    "size": res.get_content_length(),
                    "last_modified": res.get_last_modified(),
                    "is_link": bool(res.is_link()),
                }
            )
        entries.sort(key=lambda e: e["name"].lower())
        return entries

    def _render_page(self, environ, dav_res, path, show_hidden, view):
        """Render the folder listing as the table (default) or grid view.

        ``view`` is "grid" when ``?ui=grid`` is set, otherwise "table". Both
        are the same page over the same permission-filtered entries with the
        same chrome — toolbar, multi-select, upload/move/copy/delete/new
        folder, the conflict dialog — and differ only in the entry markup:
        table rows with sortable headers, or grid cards with thumbnails. The
        data, permission filtering and sorting are identical; the interactive
        parts are progressive enhancement, so with JS off every entry is still
        a plain link and both views stay browsable (only selection/acting is
        lost).
        """
        identity = environ.get("tailscale.identity") or {}
        folders = identity.get("folders") or GUEST_FOLDERS
        who_label = identity.get("username") or "guest"
        qs = environ.get("QUERY_STRING") or ""
        entries = self._visible_entries(dav_res, path, show_hidden, folders)
        segments = [seg for seg in path.split("/") if seg and seg != "."]
        # Filesystem root of the share, used to read each child directory's
        # precomputed size from its own .folder_metadata/ (_read_folder_size).
        provider = environ.get("wsgidav.provider")
        fs_root = getattr(provider, "root_folder_path", "") if provider else ""
        # Directories sort AND display by their precomputed recursive size — the
        # same value in both places, so a size sort always agrees with what the
        # size column shows. A directory the reconciler has not reached yet has
        # no size (None): it sorts as 0 and displays the "–" placeholder.
        for e in entries:
            if e["is_dir"]:
                e["size"] = _read_folder_size(fs_root, segments + [e["name"]])
        sort_key, desc = _sort_params(qs)
        _sort_entries(entries, sort_key, desc)

        # Breadcrumb: share root, then each ancestor dir; the last is current.
        script = environ.get("SCRIPT_NAME") or ""
        root_label = script.rstrip("/").rsplit("/", 1)[-1] or "root"
        is_grid = view == "grid"

        # Every navigation link carries the current view (ui=grid for the grid;
        # no ui for the table) plus the sort/dir/hidden state, so browsing never
        # loses context and switching views keeps it.
        def nav(rel):
            if is_grid:
                return _abs(environ, rel) + _url_with(qs, ui="grid")
            return _abs(environ, rel) + _url_with(qs)

        # The link to the *other* view: the grid points back at the table
        # (drop ui), the table points at the grid (add ui=grid).
        if is_grid:
            other_url = _abs(environ, path) + _url_with(qs, ui=None)
            other_label = "list view"
            view_icon = ICON_LIST
        else:
            other_url = _abs(environ, path) + _url_with(qs, ui="grid")
            other_label = "grid view"
            view_icon = ICON_GRID

        crumbs = [f'<a href="{nav("/")}">{escape(root_label)}</a>']
        for i, seg in enumerate(segments):
            if i == len(segments) - 1:
                crumbs.append(f'<span class="cur">{escape(seg)}</span>')
            else:
                rel = "/" + "/".join(segments[: i + 1]) + "/"
                crumbs.append(f'<a href="{nav(rel)}">{escape(seg)}</a>')
        crumb_html = '<span class="sep">/</span>'.join(crumbs)

        # Upload/move/copy/new-folder are offered only where a write would
        # actually be allowed: the current folder must resolve read-write. The
        # share root (no rule covers it) and read-only folders get no
        # affordance, matching the gate's 403. Everything below is progressive
        # enhancement — with JS off, or in a read-only folder, the page is
        # exactly the plain listing.
        writable = (
            resolve_permission(self._world_writable, folders, segments)[0] == "rw"
        )
        path_label = escape((script + path).rstrip("/") + "/")
        if writable:
            body_attrs = (
                f' data-upload-url="{escape(_abs(environ, path), quote=True)}"'
                f' data-root-url="{escape(_abs(environ, "/"), quote=True)}"'
            )
            upload_html = (
                '<button type="button" id="btn-upload">upload</button>\n'
                '<input type="file" id="file-input" multiple hidden>\n'
                '<button type="button" id="btn-uploaddir">upload folder</button>\n'
                '<input type="file" id="dir-input" webkitdirectory hidden>\n'
            )
            rename_html = (
                '<button type="button" id="btn-rename" disabled>rename</button>\n'
            )
            move_html = '<button type="button" id="btn-move" disabled>move</button>\n'
            copy_html = '<button type="button" id="btn-copy" disabled>copy</button>\n'
            mkdir_html = '<button type="button" id="btn-mkdir">new folder</button>\n'
            upload_ui = (
                '<div class="dropzone" id="dropzone" hidden>'
                '<div class="dropbox">Drop files or folders to upload to<br>'
                f"<b>{path_label}</b></div></div>\n"
                '<div class="modal" id="modal-move" hidden>\n'
                '<div class="modalbox" role="dialog" aria-modal="true"'
                ' aria-labelledby="move-title">\n'
                '<p id="move-title">Move items to:</p>\n'
                '<div class="pickerpath" id="picker-path"></div>\n'
                '<div class="pickerlist" id="picker-list"></div>\n'
                '<div class="modalbtns">\n'
                '<button type="button" id="move-cancel">cancel</button>\n'
                '<button type="button" id="move-ok">move</button>\n'
                "</div>\n</div>\n</div>\n"
                '<div class="modal" id="modal-resolve" hidden>\n'
                '<div class="modalbox" role="dialog" aria-modal="true"'
                ' aria-labelledby="resolve-title">\n'
                '<p id="resolve-title">Resolve conflicts</p>\n'
                '<div class="resolvebulk">\n'
                '<button type="button" id="resolve-dup">New as duplicate</button>\n'
                '<button type="button" id="resolve-backup">Backup existing</button>\n'
                '<button type="button" id="resolve-undo">Undo</button>\n'
                "</div>\n"
                '<div class="resolvelist" id="resolve-list"></div>\n'
                '<div class="modalbtns">\n'
                '<button type="button" id="resolve-overwrite">Overwrite</button>\n'
                '<button type="button" id="resolve-skip">Skip</button>\n'
                '<button type="button" id="resolve-proceed" hidden>Proceed</button>\n'
                '<button type="button" id="resolve-cancel">Cancel</button>\n'
                "</div>\n</div>\n</div>\n"
                '<div class="modal" id="modal-mkdir" hidden>\n'
                '<div class="modalbox" role="dialog" aria-modal="true"'
                ' aria-labelledby="mkdir-title">\n'
                '<p id="mkdir-title">New folder</p>\n'
                f'<p class="hint">in <code>{path_label}</code></p>\n'
                '<input type="text" id="mkdir-name" autocomplete="off"'
                ' autocapitalize="off" spellcheck="false"'
                ' placeholder="folder name">\n'
                '<div class="modalbtns">\n'
                '<button type="button" id="mkdir-cancel">cancel</button>\n'
                '<button type="button" id="mkdir-ok">create</button>\n'
                "</div>\n</div>\n</div>\n"
                '<div class="modal" id="modal-rename" hidden>\n'
                '<div class="modalbox" role="dialog" aria-modal="true"'
                ' aria-labelledby="rename-title">\n'
                '<p id="rename-title">Rename items</p>\n'
                '<div class="renameaffix">\n'
                '<div class="renameaffixrow">\n'
                '<input type="text" id="rename-prefix" placeholder="prefix"'
                ' autocomplete="off" autocapitalize="off" spellcheck="false">\n'
                '<button type="button" id="rename-addprefix">add prefix</button>\n'
                "</div>\n"
                '<div class="renameaffixrow">\n'
                '<input type="text" id="rename-suffix" placeholder="suffix"'
                ' autocomplete="off" autocapitalize="off" spellcheck="false">\n'
                '<button type="button" id="rename-addsuffix">add suffix</button>\n'
                "</div>\n"
                '<div class="renameaffixrow">\n'
                '<input type="text" id="rename-from" placeholder="from"'
                ' autocomplete="off" autocapitalize="off" spellcheck="false">\n'
                '<span class="renamearrow">\u2192</span>\n'
                '<input type="text" id="rename-to" placeholder="to"'
                ' autocomplete="off" autocapitalize="off" spellcheck="false">\n'
                '<button type="button" id="rename-replace">replace</button>\n'
                "</div>\n"
                '<div class="renameaffixrow">\n'
                '<button type="button" id="rename-undo">undo</button>\n'
                "</div>\n"
                "</div>\n"
                '<div class="renamelist" id="rename-list"></div>\n'
                '<div class="modalbtns">\n'
                '<button type="button" id="rename-cancel">cancel</button>\n'
                '<button type="button" id="rename-ok">rename</button>\n'
                "</div>\n</div>\n</div>\n"
            )
            upload_js = (
                f"<script>{JS_RESOLVE}</script>\n"
                f"<script>{JS_UPLOAD}</script>\n"
                f"<script>{JS_MOVECOPY}</script>\n"
                f"<script>{JS_MKDIR}</script>\n"
                f"<script>{JS_RENAME}</script>\n"
            )
        else:
            body_attrs = ""
            upload_html = ""
            rename_html = ""
            move_html = ""
            copy_html = ""
            mkdir_html = ""
            upload_ui = ""
            upload_js = ""

        # The grid has no table headers, so sorting lives in the toolbar via the
        # same compact bar; the table view also carries it in the toolbar but
        # hides it on wide screens, where its sortable <th> headers take over
        # (see the body.view-table rules in the CSS).
        sortbar = _sortbar_nav(qs, sort_key, desc)

        # Entries: grid cards or table rows, over the same sorted entries. An
        # up-icon parent link (when not at root) comes first and is not
        # selectable (it carries data-href but no data-name).
        if is_grid:
            cards = []
            if segments:
                parent_segs = segments[:-1]
                parent_rel = "/" + "/".join(parent_segs) + "/" if parent_segs else "/"
                purl = nav(parent_rel)
                cards.append(
                    f'<div class="card up" data-href="{purl}">'
                    f'<a class="cardlink" href="{purl}" aria-label="up">'
                    f'<span class="thumb">{ICON_UP}</span></a></div>'
                )
            for e in entries:
                name = e["name"]
                is_dir = e["is_dir"]
                if is_dir:
                    url = nav(path + name + "/")
                    thumb = ICON_DIR
                    disp = escape(name) + "/"
                else:
                    url = nav(path + name)
                    if _has_thumb(fs_root, segments, name):
                        turl = _abs(
                            environ, path + ".folder_metadata/thumbs/" + name
                        )
                        thumb = (
                            f'<img class="timg" src="{turl}" alt="" loading="lazy">'
                        )
                    else:
                        thumb = _icon_for(name)
                    disp = escape(name)
                iso, fb = _time_attrs(e["last_modified"])
                time_html = (
                    f'<time datetime="{iso}">{escape(fb)}</time>' if iso else escape(fb)
                )
                size_txt = human_size(e["size"])
                # Date and size on separate lines: joined with a middot they
                # wrap to two ragged lines on a narrow card anyway, so give each
                # its own line up front — aligned and predictable.
                meta = f'<span class="cdate">{time_html}</span>'
                if size_txt != "–":
                    meta += f'<span class="csize">{size_txt}</span>'
                link_title = ' title="symlink"' if e["is_link"] else ""
                cards.append(
                    f'<div class="card {"dir" if is_dir else "file"}"'
                    f' data-href="{url}" data-name="{escape(name, quote=True)}"'
                    f' data-isdir="{"1" if is_dir else "0"}">'
                    f'<label class="selhit"><input type="checkbox" class="sel"'
                    f' aria-label="select {escape(name)}"></label>'
                    f'<a class="cardlink" href="{url}"{link_title}>'
                    f'<span class="thumb">{thumb}</span>'
                    f'<span class="cname">{disp}</span>'
                    f'<span class="cmeta">{meta}</span></a></div>'
                )
            if not entries:
                cards.append(
                    '<div class="empty">empty'
                    + ("" if show_hidden else " (no visible items)")
                    + "</div>"
                )
            entries_html = (
                '<div class="grid" id="grid">\n' + "\n".join(cards) + "\n</div>\n"
            )
        else:
            rows = []
            if segments:
                parent_segs = segments[:-1]
                parent_rel = "/" + "/".join(parent_segs) + "/" if parent_segs else "/"
                parent_url = nav(parent_rel)
                rows.append(
                    f'<tr class="parent" data-href="{parent_url}">'
                    f'<td class="selcell"></td>'
                    f'<td class="name"><a class="up" href="{parent_url}" aria-label="up">'
                    f'<span class="ticon">{ICON_UP}</span></a></td>'
                    # Empty size/date cells, not a colspan: under table-layout:
                    # fixed a colspan cell splits its width over the columns it
                    # spans, which squeezed the name column on phones. Real
                    # (empty) cells keep every column in the grid, so the row's
                    # border-bottom — the divider under the up-arrow — runs the
                    # full table width in every engine.
                    f'<td class="size"></td><td class="date"></td>'
                    f"</tr>"
                )
            for e in entries:
                name = e["name"]
                if e["is_dir"]:
                    url = nav(path + name + "/")
                    icon, link_cls = ICON_DIR, "dir"
                    size_txt = human_size(e["size"])  # precomputed, or None
                    disp = escape(name) + "/"
                else:
                    url = nav(path + name)
                    # Same thumbnail logic as the grid cards: when the
                    # reconciler has written .folder_metadata/thumbs/<name>,
                    # show the real image (40x40) in place of the type icon.
                    if _has_thumb(fs_root, segments, name):
                        turl = _abs(
                            environ, path + ".folder_metadata/thumbs/" + name
                        )
                        icon = (
                            f'<img class="timg" src="{turl}" alt="" loading="lazy">'
                        )
                    else:
                        icon = _icon_for(name)
                    link_cls, size_txt = "file", human_size(e["size"])
                    disp = escape(name)
                iso, fb = _time_attrs(e["last_modified"])
                time_html = (
                    f'<time datetime="{iso}">{escape(fb)}</time>' if iso else escape(fb)
                )
                title = ' title="symlink"' if e["is_link"] else ""
                # On phones the size/date columns are hidden; this muted line
                # under the name keeps that metadata reachable: the date always,
                # plus the size whenever it is known.
                meta = time_html
                if size_txt != "–":
                    meta = f"{time_html} · {size_txt}"
                rows.append(
                    f'<tr class="{"dir" if e["is_dir"] else "file"}"'
                    f' data-href="{url}" data-name="{escape(name, quote=True)}"'
                    f' data-isdir="{"1" if e["is_dir"] else "0"}">'
                    f'<td class="selcell"><input type="checkbox" class="sel"'
                    f' aria-label="select {escape(name)}"></td>'
                    f'<td class="name"><a class="{link_cls}" href="{url}"{title}>'
                    f'<span class="ticon">{icon}</span>'
                    f'<span class="ttext"><span class="nm">{disp}</span>'
                    f'<span class="meta">{meta}</span></span></a></td>'
                    f'<td class="size">{size_txt}</td>'
                    f'<td class="date">{time_html}</td>'
                    f"</tr>"
                )
            if not entries:
                rows.append(
                    '<tr><td colspan="4" class="empty">empty'
                    + ("" if show_hidden else " (no visible items)")
                    + "</td></tr>"
                )

            # Sortable column headers: clicking sorts server-side; the active
            # column shows its direction and clicking it again flips. The href
            # is a bare query string, so it keeps the current path and every
            # other param (hidden, and the view — the table carries no ui).
            def sort_link(column, label, css):
                if sort_key == column:
                    href = _url_with(qs, dir="asc" if desc else "desc")
                    arrow = " ↓" if desc else " ↑"
                else:
                    href = _url_with(qs, sort=column, dir=SORT_DEFAULT_DIR[column])
                    arrow = ""
                cls = f' class="{css}"' if css else ""
                return f'<th{cls}><a href="{href}">{label}{arrow}</a></th>'

            thead = (
                "<thead><tr>"
                '<th class="selcell"></th>'
                + sort_link("name", "Name", "")
                + sort_link("size", "Size", "size")
                + sort_link("date", "Modified", "date")
                + "</tr></thead>"
            )
            entries_html = (
                "<table>\n"
                + thead
                + "\n<tbody>\n"
                + "\n".join(rows)
                + "\n</tbody>\n</table>\n"
            )

        n = len(entries)
        count_txt = f"{n} item{'s' if n != 1 else ''}"
        base = _abs(environ, path)
        hidden_val = None if show_hidden else "1"
        if is_grid:
            toggle_url = _url_with(qs, hidden=hidden_val, ui="grid")
        else:
            toggle_url = _url_with(qs, hidden=hidden_val)
        toggle_label = "hide hidden" if show_hidden else "show hidden"
        hidden_icon = ICON_EYE_OFF if show_hidden else ICON_EYE

        body_class = "view-grid" if is_grid else "view-table"
        title = escape((script + path).rstrip("/") + "/")
        return (
            "<!DOCTYPE html>\n"
            '<html lang="en" data-theme="dark">\n<head>\n'
            '<meta charset="utf-8">\n'
            '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
            f"<title>{title}</title>\n"
            f'<link rel="icon" href="{FAVICON}">\n'
            f"<script>{JS_THEME}</script>\n"
            f"<style>{CSS}{GRID_CSS}</style>\n"
            f"</head>\n<body class=\"{body_class}\"{body_attrs}>\n"
            '<div class="wrap">\n'
            '<div class="toolbar toolbar-top">\n'
            f"{sortbar}\n"
            '<span class="bar-actions">\n'
            f'<a id="view-toggle" class="iconbtn" href="{other_url}"'
            f' title="{other_label}" aria-label="{other_label}">{view_icon}</a>\n'
            f'<a id="hidden-toggle" class="iconbtn" href="{base}{toggle_url}"'
            f' title="{toggle_label}" aria-label="{toggle_label}">{hidden_icon}</a>\n'
            '<button id="theme-toggle" class="iconbtn" type="button"'
            ' title="toggle colour theme"'
            f' aria-label="toggle colour theme">{ICON_SUN}{ICON_MOON}</button>\n'
            f'<span class="who">as <b>{escape(who_label)}</b></span>\n'
            "</span>\n"
            "</div>\n"
            '<div class="toolbar toolbar-actions">\n'
            '<button type="button" id="btn-download"'
            ' title="download this folder as a ZIP">download folder</button>\n'
            f"{upload_html}"
            f"{mkdir_html}"
            '<button type="button" id="btn-edit" aria-pressed="false">Edit</button>\n'
            "</div>\n"
            + entries_html
            + "<footer>\n"
            f'<span class="count">{count_txt}</span>\n'
            "</footer>\n"
            '<div class="crumbbar" id="crumbbar">\n'
            '<div class="notiflist" id="notiflist"></div>\n'
            '<div class="toolbar toolbar-edit">\n'
            '<input type="checkbox" id="selall" aria-label="select all">\n'
            '<span class="selcount" id="selcount"></span>\n'
            '<span class="editbtns">\n'
            f"{rename_html}"
            f"{move_html}"
            '<button type="button" id="btn-delete" class="danger"'
            ' disabled>delete</button>\n'
            f"{copy_html}"
            '<button type="button" id="btn-dl-sel" disabled'
            ' title="download the selection" aria-label="download the selection"'
            f'>{ICON_DOWNLOAD}</button>\n'
            '<button type="button" id="btn-exit-edit" title="exit edit mode"'
            ' aria-label="exit edit mode">&times;</button>\n'
            "</span>\n"
            "</div>\n"
            '<div class="crumbrow">\n'
            f'<nav class="crumbs" aria-label="breadcrumb">{crumb_html}</nav>\n'
            '<button id="crumb-toggle" class="iconbtn" type="button"'
            ' title="hide path bar" aria-label="hide path bar"'
            ' aria-expanded="true">'
            f"{ICON_CHEVRON_RIGHT}{ICON_CHEVRON_LEFT}</button>\n"
            "</div>\n"
            "</div>\n"
            "</div>\n"
            f"{upload_ui}"
            '<div class="modal" id="modal-delete" hidden>\n'
            '<div class="modalbox" role="dialog" aria-modal="true"'
            ' aria-labelledby="del-title">\n'
            '<p id="del-title">Delete items?</p>\n'
            '<p class="warn">This cannot be undone.</p>\n'
            '<div class="modalbtns">\n'
            '<button type="button" id="del-cancel">cancel</button>\n'
            '<button type="button" id="del-ok" class="danger">delete</button>\n'
            "</div>\n</div>\n</div>\n"
            f"{upload_js}"
            f"<script data-once>{JS_NOTIFY}</script>\n"
            f"<script data-once>{JS_NAV}</script>\n"
            f"<script>{JS_LISTING}</script>\n"
            f"<script>{JS_DOWNLOAD}</script>\n"
            f"<script>{JS_TOGGLE}</script>\n"
            f"<script>{JS_CRUMB}</script>\n"
            f"<script>{JS_TIME}</script>\n"
            "</body>\n</html>\n"
        )
