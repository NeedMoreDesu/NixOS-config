"""metadata_trigger — fire-and-forget, deduplicated folder metadata refreshes.

When something changes under the share (a WebDAV mutation lands, or a folder is
browsed that has no precomputed metadata yet), that folder's recursive size and
image thumbnails go stale. The 15-minute timer eventually repairs them, but up
to 15 minutes of ``–`` placeholders and missing thumbnails in the meantime is
needless. This module closes that gap: it queues the affected folder and a
single background worker brings it up to date by running the *same* reconciler
the timer uses, in its targeted mode:

    <FOLDER_METADATA_PYTHON> <FOLDER_METADATA_SCRIPT> <share-root> --refresh <folder>

Design notes:

- **Fire-and-forget.** ``maybe_recalc`` only enqueues; it never blocks the
  caller and never raises. The request that triggered it (a WebDAV mutation, or
  a page render) is already done by the time the refresh runs, so a slow refresh
  never adds latency to a response.
- **The reconciler runs out of process.** The worker spawns
  ``folder_metadata.py`` as a subprocess rather than importing it: Pillow stays
  out of the server process (it is declared only for this and the timer
  service), and a long thumbnail run can never stall the WSGI server. The
  interpreter and script are store paths handed in via the environment (see
  ``hosts/boxxo/default.nix``), the very same ones the timer service uses.
- **Deduplicated queue.** A folder is queued at most once while it is pending;
  a burst of changes to one folder (a batch upload, a recursive copy) collapses
  to a single refresh. Once the worker picks a folder up it is no longer
  *pending*, so a change arriving mid-refresh re-queues it and the next pass
  catches it — the refresh always reads the filesystem as of when it runs.
- **One worker, sequential, in submission order.** Refreshes run one at a time,
  so a burst does not spawn a pile of concurrent walks. The worker is a lazily
  started daemon thread: it is created on the first trigger, dies with the
  server, and is restarted by the next trigger if it ever exits.
- **Best effort.** A failed refresh is logged and skipped — the timer is the
  safety net that re-walks anything this missed. The queue is in-memory only; a
  server restart drops it, which the timer likewise repairs within 15 minutes.
"""

import logging
import os
import subprocess
import threading
from collections import deque

logger = logging.getLogger("wsgidav.metadata_trigger")

# Store paths for the reconciler, set by the wsgidav service environment (see
# hosts/boxxo/default.nix). They are the same interpreter (a Python bundling
# Pillow, for thumbnails) and script the folder-metadata timer service runs, so
# there is exactly one implementation of the size/thumbnail/prune logic. If
# either is unset the module is inert: maybe_recalc becomes a no-op and the
# timer remains the only refresher.
_PYTHON = os.environ.get("FOLDER_METADATA_PYTHON")
_SCRIPT = os.environ.get("FOLDER_METADATA_SCRIPT")

# The share root, matching the /data hardcoded in the folder-metadata service's
# ExecStart. Only used to guard against refreshing the share root itself (it is
# folders-only by design and must never get a .folder_metadata/).
_SHARE_ROOT = os.environ.get("FOLDER_METADATA_SHARE", "/data")

# Refreshes never take minutes; a folder of ordinary size is sub-second. The
# cap exists only so a pathological case (a huge folder on a stalled mount)
# cannot pin the single worker forever — the timer picks up whatever it missed.
_TIMEOUT = 300

_cond = threading.Condition()
_pending = set()  # folders queued or currently being refreshed (dedup set)
_queue = deque()  # folders awaiting a refresh, FIFO
_worker = None  # the single daemon worker thread, started on first trigger


def maybe_recalc(folder):
    """Queue an absolute ``folder`` path for a metadata refresh, at most once.

    Never blocks and never raises: refreshing is best effort and the timer is
    the safety net. Folders that are not strictly inside the share root are
    ignored — the root itself is folders-only, and anything outside it is none
    of our business. Callers pass an absolute path (the listing builds one from
    ``provider.root_folder_path`` + segments; the gate from its share + the
    mutation's path).
    """
    if not _PYTHON or not _SCRIPT:
        return  # not configured (e.g. running outside the service): inert
    folder = os.path.abspath(folder)
    if not folder.startswith(_SHARE_ROOT + os.sep):
        return
    _ensure_worker()
    with _cond:
        if folder in _pending:
            return  # already queued or being refreshed
        _pending.add(folder)
        _queue.append(folder)
        _cond.notify()


def _ensure_worker():
    """Start the worker thread if it is not already running."""
    global _worker
    with _cond:
        if _worker is None or not _worker.is_alive():
            _worker = threading.Thread(
                target=_worker_loop, name="metadata-trigger", daemon=True
            )
            _worker.start()


def _worker_loop():
    """Pop folders one at a time and refresh each; run until the server dies."""
    while True:
        with _cond:
            while not _queue:
                _cond.wait()
            folder = _queue.popleft()
            # Drop from the dedup set now: the folder is being worked on, not
            # pending. A change arriving during the refresh re-queues it.
            _pending.discard(folder)
        _refresh(folder)


def _refresh(folder):
    """Run the reconciler's targeted refresh for one folder; log, never raise."""
    cmd = [_PYTHON, _SCRIPT, _SHARE_ROOT, "--refresh", folder]
    try:
        proc = subprocess.run(
            cmd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
            timeout=_TIMEOUT,
            start_new_session=True,
        )
    except Exception as exc:  # a failed refresh is logged, never fatal
        logger.warning("metadata-trigger: refresh of %s failed: %s", folder, exc)
        return
    if proc.returncode != 0:
        detail = (proc.stderr or "").strip()
        logger.warning(
            "metadata-trigger: refresh of %s exited %d%s",
            folder,
            proc.returncode,
            f": {detail}" if detail else "",
        )
