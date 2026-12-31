#!/usr/bin/env python3
"""folder-metadata — keep precomputed folder sizes and file thumbnails current.

The web listing (wsgidav ``listing.Listing``) shows a size in the size column
for every entry. For a file that is a single stat; for a directory it would mean
walking the whole subtree on every page view, which is wasteful. This service
does that walk out of band: it computes every directory's recursive size and
writes it to ``<dir>/.folder_metadata/size.json`` (a tiny JSON document), so a
page view is just one small file read.

It also generates the thumbnails the grid view (``?ui=grid``) shows — for
images, videos, PDFs and office documents — into each directory's
``.folder_metadata/thumbs/``, and removes any thumbnail whose source file has
disappeared.

Design notes:

- **Per-folder metadata, no root entry.** Each directory holds its own size (and
  thumbnails) in its own hidden ``.folder_metadata/``. The share root
  deliberately gets none — it is folders-only. Because the metadata lives
  *inside* the directory it describes, deleting a directory deletes its size
  with it. A thumbnail's *source file*, though, can disappear while its
  directory lives on, so those are pruned explicitly (see ``_reconcile_thumbs``).
- **Idempotent.** A directory whose size has not changed is not rewritten, so
  the timer can run often without churning the disk. The walk is the cost; for a
  personal share that is small.
- **Atomic writes.** ``size.json`` is written to a temp file in the same
  directory and ``os.replace``d into place, so a reader (the listing) never sees
  a partial document.
- **Pillow is optional and lives here, never in the server.** Folder sizes are
  pure stdlib. Thumbnails need Pillow, which is imported lazily: without it the
  tool still computes sizes and simply skips thumbnails (the listing then falls
  back to type icons). The systemd service runs this script under a Python that
  has Pillow; the wsgidav stack stays dependency-free.
- **Two modes: full walk and targeted refresh.** The timer runs the full walk
  (``folder_metadata.py <share-root>``), which visits every directory under the
  root and is the safety net. The WebDAV gate and listing enqueue a *targeted*
  refresh (``folder_metadata.py <share-root> --refresh <folder>``) for a folder
  something just changed: that folder is recomputed and its ancestors walked
  upward, trusting the sizes already stored for sibling subtrees rather than
  re-walking them. A folder with no stored size yet (freshly copied in) is
  rebuilt in full, since there is nothing to trust.

Usage: ``folder_metadata.py <share-root>`` (e.g. ``/data``), or
``folder_metadata.py <share-root> --refresh <folder>`` for a targeted refresh.
"""

import argparse
import glob
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

META_DIR = ".folder_metadata"
META_FILE = "size.json"
THUMB_DIR = "thumbs"
THUMB_MAX = 320  # longest edge of a generated thumbnail, in pixels

# Image extensions worth thumbnailing, mapped to the Pillow format they are
# saved as. Deliberately conservative: SVG (vector, Pillow can't read it) and
# AVIF/ICO (need extra plugins) are skipped — those files just keep their type
# icon in the listing.
_THUMB_FORMAT = {
    ".jpg": "JPEG", ".jpeg": "JPEG", ".png": "PNG", ".gif": "GIF",
    ".webp": "WEBP", ".bmp": "BMP", ".tif": "TIFF", ".tiff": "TIFF",
}

# Non-image formats worth thumbnailing, and the external renderer each needs.
# The grid shows a thumbnail for every file that has one, so extending this is
# all it takes to give videos, PDFs and office documents a preview instead of
# their generic type icon. A renderer that is not installed — or one that fails
# on a particular file — simply skips it, and the file keeps its type icon
# exactly as an unthumbnailed image does.
_VIDEO_EXT = frozenset({
    ".mp4", ".m4v", ".mkv", ".webm", ".mov", ".avi", ".wmv", ".flv",
    ".mpg", ".mpeg", ".3gp", ".ogv", ".ts", ".m2ts", ".mts", ".vob",
})
_PDF_EXT = frozenset({".pdf"})
_DOC_EXT = frozenset({
    ".doc", ".docx", ".odt", ".rtf",   # word processing
    ".xls", ".xlsx", ".ods",           # spreadsheets
    ".ppt", ".pptx", ".odp",           # presentations
    ".docm", ".xlsm", ".pptm",         # macro-enabled variants
})
# kind -> the executable that renders it, resolved on PATH at runtime.
_THUMB_TOOL = {"video": "ffmpeg", "pdf": "pdftoppm", "doc": "soffice"}
_tool_paths = {}  # kind -> resolved path (or None), cached for the run


def _thumb_kind(ext):
    """The thumbnailer for a lowercased extension: image/video/pdf/doc/None."""
    if ext in _THUMB_FORMAT:
        return "image"
    if ext in _VIDEO_EXT:
        return "video"
    if ext in _PDF_EXT:
        return "pdf"
    if ext in _DOC_EXT:
        return "doc"
    return None


def _tool(kind):
    """Absolute path of the tool ``kind`` needs, or None when it is missing.

    Resolved once per run and cached — PATH cannot change mid-run — so a missing
    renderer is looked up a single time and its files are silently left to their
    type icons.
    """
    if kind not in _tool_paths:
        _tool_paths[kind] = shutil.which(_THUMB_TOOL[kind])
    return _tool_paths[kind]


def _dir_sizes(root):
    """Map every directory under ``root`` to its recursive size in bytes.

    Bottom-up walk: a directory's size is the sum of its own files plus the
    already-computed sizes of its child directories. Anything under a
    ``.folder_metadata`` directory — this tool's own output, including the
    ``thumbs/`` subdirectory and anything in it — is skipped entirely: never
    sized, never rewritten, and never counted toward a parent. (os.walk with
    ``topdown=False`` has already descended into subdirectories by the time the
    loop body sees ``dirnames``, so pruning the list here would be too late to
    stop the descent; the skip has to be explicit. Checking the whole path, not
    just the basename, also catches ``thumbs/`` and any future nested dir.)
    """
    sizes = {}
    for dirpath, dirnames, filenames in os.walk(root, topdown=False):
        if META_DIR in dirpath.split(os.sep):
            continue  # .folder_metadata itself, or anything nested inside it
        total = 0
        for name in filenames:
            try:
                total += os.path.getsize(os.path.join(dirpath, name))
            except OSError:
                pass  # a file that vanished mid-walk counts as 0 bytes
        for name in dirnames:
            if name == META_DIR:
                continue
            total += sizes.get(os.path.join(dirpath, name), 0)
        sizes[dirpath] = total
    return sizes


def _write_size(dirpath, size):
    """Write ``size`` to ``<dirpath>/.folder_metadata/size.json``.

    Returns True when a write happened, False when the stored size already
    matched (nothing to do). The write is atomic: a temp file in the same
    directory, then ``os.replace``.
    """
    meta = os.path.join(dirpath, META_DIR)
    target = os.path.join(meta, META_FILE)
    try:
        with open(target, "r", encoding="utf-8") as fh:
            if json.load(fh).get("size") == size:
                return False
    except (OSError, ValueError):
        pass  # missing or malformed: (re)write it
    os.makedirs(meta, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=meta, prefix=".size-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump({"size": size, "updated": int(time.time())}, fh)
            fh.write("\n")
        os.replace(tmp, target)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return True


def _thumb_stale(src, thumb):
    """True when ``thumb`` is missing or older than its source ``src``."""
    try:
        return os.path.getmtime(thumb) < os.path.getmtime(src)
    except OSError:
        return True


def _write_thumb(src, thumb, fmt, Image, ImageOps):
    """Write a downsampled thumbnail of ``src`` to ``thumb``, atomically.

    ``Image``/``ImageOps`` are passed in so the Pillow import stays lazy (and
    optional). JPEG has no alpha channel, so an RGBA/P image is converted to
    RGB; other formats keep whatever mode they have.
    """
    os.makedirs(os.path.dirname(thumb), exist_ok=True)
    fd, tmp = tempfile.mkstemp(
        dir=os.path.dirname(thumb), prefix=".thumb-", suffix=".tmp"
    )
    os.close(fd)
    try:
        with Image.open(src) as im:
            im = ImageOps.exif_transpose(im)
            im.thumbnail((THUMB_MAX, THUMB_MAX))
            if fmt == "JPEG":
                if im.mode not in ("RGB", "L"):
                    im = im.convert("RGB")
                im.save(tmp, format="JPEG", quality=82)
            else:
                im.save(tmp, format=fmt)
        os.replace(tmp, thumb)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _run_tool(cmd, timeout, env=None):
    """Run an external renderer quietly; return its exit code, or None on error.

    A missing binary, a crash or a timeout all come back as None/non-zero rather
    than raising — a single bad file must never fail the whole reconciliation.
    """
    try:
        proc = subprocess.run(
            cmd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=timeout,
            env=env,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.returncode


def _video_duration(src):
    """Length of ``src`` in seconds, or None when it cannot be read.

    Uses ffprobe (shipped alongside ffmpeg, so it is on PATH whenever the video
    renderer is). An unprobeable duration is not fatal — the caller simply
    falls back to fixed seek points.
    """
    try:
        proc = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "format=duration",
             "-of", "csv=p=0", src],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    try:
        return float(proc.stdout.decode().strip())
    except (ValueError, AttributeError):
        return None


def _render_video_frame(src, tmpdir):
    """Extract a representative frame from a video into ``tmpdir`` as a PNG.

    Seeks to a fifth of the way in — past the fade-in black and title cards
    that open so many clips, and a representative moment at any length — then
    falls back to one second and finally the very first frame when the duration
    cannot be read or that frame cannot be grabbed. Returns the frame's path,
    or None when ffmpeg produced nothing usable.
    """
    out = os.path.join(tmpdir, "frame.png")
    seeks = []
    duration = _video_duration(src)
    if duration is not None and duration > 0:
        seeks.append(f"{0.2 * duration:.3f}")
    seeks += ["1", "0"]
    for seek in seeks:
        rc = _run_tool(
            ["ffmpeg", "-y", "-ss", seek, "-i", src, "-frames:v", "1", out],
            timeout=60,
        )
        if rc == 0 and os.path.exists(out) and os.path.getsize(out) > 0:
            return out
    return None


def _render_pdf_page(src, tmpdir):
    """Render a PDF's first page into ``tmpdir`` as a PNG; return its path.

    pdftoppm pads the page number in its output filename to the width of the
    document's total page count, which is not known up front, so the one file
    produced is found by globbing rather than by guessing its name.
    """
    prefix = os.path.join(tmpdir, "page")
    rc = _run_tool(
        ["pdftoppm", "-png", "-f", "1", "-l", "1", "-r", "150", src, prefix],
        timeout=60,
    )
    if rc != 0:
        return None
    pages = sorted(glob.glob(prefix + "*.png"))
    return pages[0] if pages else None


def _render_doc_page(src, tmpdir):
    """Render an office document's first page, via LibreOffice; return a PNG.

    LibreOffice converts the document to PDF headless — with a throwaway user
    profile and HOME so concurrent runs never share state and the sandboxed
    service stays happy — then the PDF's first page is rendered exactly like a
    native PDF. Returns the PNG path, or None when any step fails.
    """
    base = os.path.splitext(os.path.basename(src))[0]
    pdf = os.path.join(tmpdir, base + ".pdf")
    profile = os.path.join(tmpdir, "lo-profile")
    os.makedirs(profile, exist_ok=True)
    rc = _run_tool(
        [
            "soffice", "--headless", "--norestore",
            f"-env:UserInstallation=file://{profile}",
            "--convert-to", "pdf", "--outdir", tmpdir, src,
        ],
        timeout=120,
        env=dict(os.environ, HOME=tmpdir),
    )
    if rc != 0 or not os.path.exists(pdf):
        return None
    return _render_pdf_page(pdf, tmpdir)


def _write_rendered_thumb(src, thumb, kind, Image, ImageOps):
    """Thumbnail a non-image file by rendering it to an image first.

    A video becomes one of its frames (saved JPEG — frames are photographic);
    a PDF or office document becomes its first page (saved PNG, so rendered text
    stays crisp). The intermediate image lives only for the duration of the
    call; a file that cannot be rendered raises, and the caller skips it.
    """
    fmt = "JPEG" if kind == "video" else "PNG"
    with tempfile.TemporaryDirectory() as tmpdir:
        if kind == "video":
            page = _render_video_frame(src, tmpdir)
        elif kind == "pdf":
            page = _render_pdf_page(src, tmpdir)
        else:
            page = _render_doc_page(src, tmpdir)
        if page is None:
            raise RuntimeError(f"could not render a {kind} thumbnail")
        _write_thumb(page, thumb, fmt, Image, ImageOps)


def _reconcile_dir_thumbs(dirpath, filenames, Image, ImageOps):
    """Prune orphaned and (re)generate thumbnails for one directory's files.

    Returns ``(updated, pruned)``. A thumbnail shares its source's filename; a
    thumbnail whose source file is gone is pruned (this also clears any
    crash-leftover temp file), and the ``thumbs/`` directory is removed once
    empty. A thumbnail is regenerated only when missing or older than its
    source. An unreadable, unsupported or unrenderable file is skipped, not
    fatal — it simply keeps its type icon.
    """
    updated = pruned = 0
    thumbdir = os.path.join(dirpath, META_DIR, THUMB_DIR)

    if os.path.isdir(thumbdir):
        for tname in os.listdir(thumbdir):
            if os.path.isfile(os.path.join(dirpath, tname)):
                continue
            try:
                os.unlink(os.path.join(thumbdir, tname))
                pruned += 1
            except OSError:
                pass
        try:
            if not os.listdir(thumbdir):
                os.rmdir(thumbdir)
        except OSError:
            pass

    for name in filenames:
        ext = os.path.splitext(name)[1].lower()
        kind = _thumb_kind(ext)
        if kind is None:
            continue
        if kind != "image" and _tool(kind) is None:
            continue  # that renderer is not installed; keep the type icon
        src = os.path.join(dirpath, name)
        thumb = os.path.join(thumbdir, name)
        if not _thumb_stale(src, thumb):
            continue
        try:
            if kind == "image":
                _write_thumb(src, thumb, _THUMB_FORMAT[ext], Image, ImageOps)
            else:
                _write_rendered_thumb(src, thumb, kind, Image, ImageOps)
            updated += 1
        except Exception:  # noqa: BLE001 - an unreadable/odd/unrenderable file
            continue  # must not fail the whole run; it keeps its type icon
    return updated, pruned


def _reconcile_thumbs(root, include_root=False):
    """Generate/update file thumbnails under ``root``; prune the ones gone.

    Returns ``(updated, pruned)``. With ``include_root`` False the root itself is
    skipped — the share root stays folders-only; a targeted refresh passes True
    so the refreshed folder's own direct files are thumbnailed too. Orphan
    pruning is needed here (unlike folder sizes): a thumbnail's source file can
    be deleted while its directory lives on.
    """
    try:
        from PIL import Image, ImageOps
    except ImportError:
        print(
            "folder-metadata: Pillow not available; skipping thumbnails",
            file=sys.stderr,
        )
        return 0, 0

    updated = pruned = 0
    for dirpath, dirnames, filenames in os.walk(root):
        if os.path.basename(dirpath) == META_DIR:
            continue
        # Top-down: pruning here *does* stop the descent (unlike the
        # topdown=False size walk), so .folder_metadata is never walked into.
        dirnames[:] = [d for d in dirnames if d != META_DIR]
        if not include_root and os.path.abspath(dirpath) == root:
            continue  # the share root stays folders-only: no root metadata
        d_updated, d_pruned = _reconcile_dir_thumbs(
            dirpath, filenames, Image, ImageOps
        )
        updated += d_updated
        pruned += d_pruned
    return updated, pruned


def _read_stored_size(dirpath):
    """The size in ``<dirpath>/.folder_metadata/size.json``, or None if unusable.

    None means "no stored size to trust" — missing or malformed — so the caller
    must derive the size another way rather than guess.
    """
    target = os.path.join(dirpath, META_DIR, META_FILE)
    try:
        with open(target, "r", encoding="utf-8") as fh:
            return json.load(fh).get("size")
    except (OSError, ValueError):
        return None


def _is_within(path, root):
    """True when ``path`` is ``root`` itself or lives somewhere under it."""
    return path == root or path.startswith(root + os.sep)


def _sum_children(dirpath, override=None):
    """``dirpath``'s size from its direct files plus its children's sizes.

    This is the cheap, non-walking half of a directory's size. A child's size is
    read from its stored ``size.json`` instead of re-walking its subtree; a child
    with no stored size (freshly copied in) is recursed into read-only — its size
    is computed but never written — so a missing number never becomes a wrong
    one. ``override`` maps a child path to a size that supersedes its stored
    value, used when walking ancestors with the freshly-computed folder.
    """
    total = 0
    try:
        names = os.listdir(dirpath)
    except OSError:
        return 0
    override = override or {}
    for name in names:
        if name == META_DIR:
            continue
        path = os.path.join(dirpath, name)
        if os.path.isdir(path):
            if path in override:
                total += override[path]
            else:
                child = _read_stored_size(path)
                total += child if child is not None else _sum_children(path)
        else:
            try:
                total += os.path.getsize(path)
            except OSError:
                pass  # a file that vanished mid-scan counts as 0 bytes
    return total


def _rebuild(folder):
    """Full subtree rebuild of ``folder`` (sizes and thumbnails), root included.

    Used when ``folder`` has no stored size yet: nothing is trustworthy, so the
    whole subtree is walked and ``folder`` itself gets a ``size.json`` too.
    Returns ``(sizes_written, thumbs_updated, thumbs_pruned)``.
    """
    written = 0
    for dirpath, size in _dir_sizes(folder).items():
        try:
            if _write_size(dirpath, size):
                written += 1
        except OSError as exc:
            print(f"folder-metadata: {dirpath}: {exc}", file=sys.stderr)
    thumbs_updated, thumbs_pruned = _reconcile_thumbs(folder, include_root=True)
    return written, thumbs_updated, thumbs_pruned


def _refresh(folder, share_root):
    """Bring ``folder``'s metadata — and its ancestors' — up to date, cheaply.

    ``folder`` must be a directory strictly inside ``share_root``. If it has no
    stored size it is rebuilt in full; otherwise its size is recomputed from its
    direct files plus its children's stored sizes and only its own direct files
    are thumbnailed — no child subtree is walked. Each ancestor up to (but not
    including) ``share_root`` is then recomputed the same cheap way, with
    ``folder``'s fresh size feeding the walk. The share root is never written.
    Returns ``(exit_code, sizes_written, thumbs_updated, thumbs_pruned)``.
    """
    folder = os.path.abspath(folder)
    share_root = os.path.abspath(share_root)
    if not os.path.isdir(folder):
        print(
            f"folder-metadata: {folder} is not a directory; nothing to do",
            file=sys.stderr,
        )
        return 0, 0, 0, 0
    if folder == share_root or not _is_within(folder, share_root):
        print(
            f"folder-metadata: {folder} is not inside {share_root}; refusing",
            file=sys.stderr,
        )
        return 2, 0, 0, 0

    sizes_written = 0
    thumbs_updated = thumbs_pruned = 0
    if _read_stored_size(folder) is None:
        sizes_written, thumbs_updated, thumbs_pruned = _rebuild(folder)
    else:
        try:
            if _write_size(folder, _sum_children(folder)):
                sizes_written = 1
        except OSError as exc:
            print(f"folder-metadata: {folder}: {exc}", file=sys.stderr)
        try:
            from PIL import Image, ImageOps
        except ImportError:
            print(
                "folder-metadata: Pillow not available; skipping thumbnails",
                file=sys.stderr,
            )
        else:
            filenames = [
                n for n in os.listdir(folder)
                if os.path.isfile(os.path.join(folder, n))
            ]
            t_updated, t_pruned = _reconcile_dir_thumbs(
                folder, filenames, Image, ImageOps
            )
            thumbs_updated += t_updated
            thumbs_pruned += t_pruned

    # Walk upward: each ancestor from its direct files plus its children's stored
    # sizes, with the child on the path contributing the size just computed.
    cur_size = _read_stored_size(folder)
    child_on_path = folder
    parent = os.path.dirname(folder)
    while cur_size is not None and _is_within(parent, share_root) and parent != share_root:
        new_size = _sum_children(parent, override={child_on_path: cur_size})
        try:
            if _write_size(parent, new_size):
                sizes_written += 1
        except OSError as exc:
            print(f"folder-metadata: {parent}: {exc}", file=sys.stderr)
        cur_size = new_size
        child_on_path = parent
        parent = os.path.dirname(parent)
    return 0, sizes_written, thumbs_updated, thumbs_pruned


def main(argv):
    parser = argparse.ArgumentParser(
        prog=os.path.basename(argv[0]),
        description="Keep precomputed folder sizes and file thumbnails current.",
    )
    parser.add_argument(
        "share_root",
        help="the share root to walk (e.g. /data)",
    )
    parser.add_argument(
        "--refresh",
        metavar="FOLDER",
        default=None,
        help=(
            "targeted refresh: bring FOLDER (a directory under share_root) and "
            "its ancestors up to date instead of walking the whole share"
        ),
    )
    args = parser.parse_args(argv[1:])
    share_root = os.path.abspath(args.share_root)
    if not os.path.isdir(share_root):
        # Not an error: the share may simply not be mounted yet. Exit 0 so the
        # timer's next run tries again rather than the unit entering failed.
        print(
            f"folder-metadata: {share_root} is not a directory; nothing to do",
            file=sys.stderr,
        )
        return 0
    if args.refresh is not None:
        rc, written, updated, pruned = _refresh(args.refresh, share_root)
        if rc == 0:
            print(
                f"folder-metadata: {written} size(s), {updated} thumbnail(s) "
                f"updated, {pruned} pruned under {os.path.abspath(args.refresh)}"
            )
        return rc
    written = 0
    for dirpath, size in _dir_sizes(share_root).items():
        if os.path.abspath(dirpath) == share_root:
            continue  # the share root stays folders-only: no root metadata
        try:
            if _write_size(dirpath, size):
                written += 1
        except OSError as exc:
            print(f"folder-metadata: {dirpath}: {exc}", file=sys.stderr)
    thumbs_updated, thumbs_pruned = _reconcile_thumbs(share_root)
    print(
        f"folder-metadata: {written} size(s), {thumbs_updated} thumbnail(s) "
        f"updated, {thumbs_pruned} pruned under {share_root}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
