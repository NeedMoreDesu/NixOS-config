#!/usr/bin/env python3
"""folder-metadata — keep precomputed folder sizes under /data current.

The web listing (wsgidav ``listing.Listing``) shows a size in the size column
for every entry. For a file that is a single stat; for a directory it would mean
walking the whole subtree on every page view, which is wasteful. This service
does that walk out of band: it computes every directory's recursive size and
writes it to ``<dir>/.folder_metadata/size.json`` (a tiny JSON document), so a
page view is just one small file read.

Design notes:

- **Per-folder metadata, no root entry.** Each directory holds its own size in
  its own hidden ``.folder_metadata/``. The share root deliberately gets none —
  it is folders-only and its size is never displayed. Because the metadata lives
  *inside* the directory it describes, deleting a directory deletes its metadata
  with it, so there are no orphans to clean up (unlike the thumbnails planned
  for later, whose sources can disappear and which will then need explicit
  removal).
- **Idempotent.** A directory whose size has not changed is not rewritten, so
  the timer can run often without churning the disk. The walk is the cost; for a
  personal share that is small.
- **Atomic writes.** ``size.json`` is written to a temp file in the same
  directory and ``os.replace``d into place, so a reader (the listing) never sees
  a partial document.
- **Stdlib only.** No Pillow, no wsgidav import — this is not the server. If
  image thumbnails are added later, Pillow will live here, on this service, and
  never in the wsgidav stack.

Usage: ``folder_metadata.py <share-root>`` (e.g. ``/data``).
"""

import json
import os
import sys
import tempfile
import time

META_DIR = ".folder_metadata"
META_FILE = "size.json"


def _dir_sizes(root):
    """Map every directory under ``root`` to its recursive size in bytes.

    Bottom-up walk: a directory's size is the sum of its own files plus the
    already-computed sizes of its child directories. ``.folder_metadata``
    directories — this tool's own output — are skipped entirely: never sized,
    never rewritten, and never counted toward a parent. (os.walk with
    ``topdown=False`` has already descended into subdirectories by the time the
    loop body sees ``dirnames``, so pruning the list here would be too late to
    stop the descent; the skip has to be explicit.)
    """
    sizes = {}
    for dirpath, dirnames, filenames in os.walk(root, topdown=False):
        if os.path.basename(dirpath) == META_DIR:
            continue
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


def main(argv):
    if len(argv) != 2:
        print(
            f"usage: {os.path.basename(argv[0])} <share-root>",
            file=sys.stderr,
        )
        return 2
    root = os.path.abspath(argv[1])
    if not os.path.isdir(root):
        # Not an error: the share may simply not be mounted yet. Exit 0 so the
        # timer's next run tries again rather than the unit entering failed.
        print(
            f"folder-metadata: {root} is not a directory; nothing to do",
            file=sys.stderr,
        )
        return 0
    written = 0
    for dirpath, size in _dir_sizes(root).items():
        if os.path.abspath(dirpath) == root:
            continue  # the share root stays folders-only: no root metadata
        try:
            if _write_size(dirpath, size):
                written += 1
        except OSError as exc:
            print(f"folder-metadata: {dirpath}: {exc}", file=sys.stderr)
    print(f"folder-metadata: {written} size(s) updated under {root}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
