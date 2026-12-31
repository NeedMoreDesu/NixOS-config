"""TailscaleIdentity — a WsgiDAV middleware that authenticates requests by
Tailscale peer identity and enforces per-user, per-folder read/write rights.

This is the *security boundary* for the boxxo ``/data`` WebDAV share. Identity
is derived from the client's source address::

    REMOTE_ADDR  --(ip-map.json)-->  username  --(settings.json)-->  {dir: rw|ro}

- ``/run/wsgidav/ip-map.json`` maps tailnet IPs to usernames; it is generated
  from ``tailscale status --json`` by the ``wsgidav-ipmap`` oneshot service
  (see ``gen_ipmap.py`` beside this file).
- ``/home/boxxo/user_privileges/settings.json`` is USER-MANAGED (Q1/Q4): it
  maps usernames to logins and per-folder rights. Both files are re-read on a
  short TTL, so editing them takes effect without a restart.

Enforcement (option A: the 403 *is* the boundary; listings are not filtered):

- The most specific rule covering the path wins (longest segment-prefix
  match), so a nested key can refine its parent. A top-level dir under
  ``/data`` is looked up in the requesting user's ``folders``.
- A dir the user has no right for  ->  ``403 Forbidden``.
- A dir marked ``ro`` rejects write verbs; ``rw`` allows everything.
- Paths under a *world-writable* prefix (``world_writable``, default
  ``public/inbox`` — the shared drop box) are read-write for *everyone*,
  unknown devices included, regardless of folder rights.
- ``MOVE``/``COPY`` also check ``HTTP_DESTINATION``, so a file cannot be moved
  into a dir the user cannot write to.
- The share root (empty path) is listable but not writable — top-level dirs
  are created by ``data-layout``, not over WebDAV.
- An address absent from the map (unknown device) falls back to a
  public-only default (Q2: same as the old anonymous FTP), not a hard 403.

Every mutation (and every denied write) is also recorded to an append-only
audit log (``webdav_audit.AuditLog``, default
``/home/boxxo/logs/webdav/webdav.log``) carrying the client's IP **and** its
tailnet login, so an actor stays attributable even if the device later leaves
the tailnet. Reads are never logged. A PUT is bracketed by start/finish
records, so a large upload carries two distinct timestamps.

The module deliberately imports nothing from wsgidav so it can be unit-tested
standalone; WsgiDAV only needs the class to be importable and to honour the
``(wsgidav_app, next_app, config)`` / ``(environ, start_response)`` contract
(see ``wsgidav.mw.base_mw.BaseMiddleware``).
"""

import ipaddress
import json
import logging
import os
import threading
import time
import urllib.parse

import metadata_trigger  # beside this file; deduped queue + worker for --refresh
import webdav_audit  # beside this file; installed on PYTHONPATH together with it

logger = logging.getLogger("wsgidav.tailscale_identity")

# Verbs that mutate state. Everything else (GET, HEAD, OPTIONS, PROPFIND,
# REPORT, ...) counts as a read. Unknown verbs are treated as writes — the
# safe default.
READ_VERBS = frozenset({"GET", "HEAD", "OPTIONS", "PROPFIND", "REPORT"})

# Defaults; every one is overridable via the `tailscale_identity` config block.
DEFAULT_SETTINGS_PATH = "/home/boxxo/user_privileges/settings.json"
DEFAULT_IP_MAP_PATH = "/run/wsgidav/ip-map.json"
DEFAULT_FOLDERS = {"public": "ro"}
# Path prefixes that are read-write for *everyone* (identified users and
# unknown devices alike) regardless of folder rights — the shared drop box.
DEFAULT_WORLD_WRITABLE = ("public/inbox",)
DEFAULT_SHARE = "/data"
DEFAULT_TTL = 2.0  # seconds between re-reads of settings.json / ip-map.json
# Append-only audit log for mutations + denied writes (webdav_audit.AuditLog).
DEFAULT_LOG_PATH = "/home/boxxo/logs/webdav/webdav.log"


def is_download_request(environ):
    """True when this request carries the bulk-zip download marker.

    A bulk download is a *read* that ships its (potentially large) selection
    list in the POST body instead of the URL, so it is signalled by a
    ``download`` query parameter on a POST. The gate (which must classify it
    as a read, not a write) and the listing middleware (which streams the zip)
    both key off this one predicate, so they can never disagree about what a
    download is.
    """
    qs = environ.get("QUERY_STRING") or ""
    if not qs:
        return False
    try:
        return "download" in urllib.parse.parse_qs(qs, keep_blank_values=True)
    except ValueError:
        return False


def is_read_request(environ, method):
    """Does this request count as a read — no write privilege needed, never
    audited?

    A request is a read when its verb is a read verb, or when it is a POST
    carrying the download marker: a zip download only reads files and changes
    nothing, so it must be gated (and audited) as the read it is, not as the
    mutation its verb suggests.
    """
    if method in READ_VERBS:
        return True
    return method == "POST" and is_download_request(environ)


def _canonical_ip(ip):
    """Canonicalise an IPv4/IPv6 literal so map keys and REMOTE_ADDR match
    however each side spelled it (``fd7a:...::1`` vs the fully expanded form,
    or a v4-mapped v6). Unparseable values are returned unchanged."""
    try:
        addr = ipaddress.ip_address(ip)
    except ValueError:
        return ip
    if addr.version == 6 and getattr(addr, "ipv4_mapped", None):
        return str(addr.ipv4_mapped)
    return addr.compressed


def _read_json(path):
    """Return the parsed JSON object, or None if it cannot be read/parsed.

    Never raises: a transient bad read (e.g. settings.json caught mid-edit)
    must not take the server down; the caller keeps the last known-good value.
    """
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return json.load(fh)
    except Exception as exc:  # noqa: BLE001 - deliberately broad
        logger.warning("cannot read %s: %s", path, exc)
        return None


def resolve_permission(world_writable, folders, segments):
    """Return ``(perm, matched_prefix)`` for the most specific rule covering
    ``segments``, or ``(None, None)`` if there is no rule for the path.

    ``world_writable`` is a collection of share-relative path prefixes (e.g.
    ``("public/inbox",)``) that are read-write for *everyone* — identified
    users and unknown devices alike — and it wins over per-folder rights.
    Otherwise the longest folder-prefix match in ``folders`` wins, so a nested
    key such as ``public/inbox`` can refine its read-only parent ``public``.

    This is the single source of truth for the access decision: the gate
    middleware and the read-only web listing (``listing.py``) both call it, so
    the listing can never show a folder the gate would 403.
    """
    for i in range(1, len(segments) + 1):
        prefix = "/".join(segments[:i])
        if prefix in world_writable:
            return "rw", prefix
    for i in range(len(segments), 0, -1):
        prefix = "/".join(segments[:i])
        if prefix in folders:
            return folders[prefix], prefix
    return None, None


class TailscaleIdentity:
    """WSGI middleware: resolve REMOTE_ADDR -> username -> folder rights and
    403 anything the user may not touch."""

    def __init__(self, wsgidav_app, next_app, config):
        self.next_app = next_app
        conf = (config or {}).get("tailscale_identity") or {}
        self._settings_path = conf.get("settings", DEFAULT_SETTINGS_PATH)
        self._ipmap_path = conf.get("ip_map", DEFAULT_IP_MAP_PATH)
        self._default_folders = conf.get("default_folders", DEFAULT_FOLDERS)
        self._world_writable = tuple(
            conf.get("world_writable", DEFAULT_WORLD_WRITABLE)
        )
        self._share = (conf.get("share", DEFAULT_SHARE) or "").rstrip("/")
        self._ttl = float(conf.get("ttl", DEFAULT_TTL))
        self._audit = webdav_audit.AuditLog(conf.get("log", DEFAULT_LOG_PATH))
        self._lock = threading.Lock()
        self._cache = None  # {"settings": dict, "ipmap": dict, "at": float}

    # -- privilege cache ---------------------------------------------------
    def _refresh_locked(self):
        prev = self._cache or {}
        settings = _read_json(self._settings_path)
        if not isinstance(settings, dict):
            settings = prev.get("settings", {})
        ipmap_raw = _read_json(self._ipmap_path)
        if not isinstance(ipmap_raw, dict):
            ipmap_raw = prev.get("ipmap", {})
        # Map values are {user, login} objects (gen_ipmap.py). A bare string is
        # the legacy {ip: username} format, kept so an old map on disk keeps
        # working until the next regeneration (login then unknown -> "?").
        ipmap = {}
        for ip, val in ipmap_raw.items():
            key = _canonical_ip(ip)
            if isinstance(val, dict):
                ipmap[key] = (val.get("user"), val.get("login"))
            elif isinstance(val, str):
                ipmap[key] = (val, None)
        self._cache = {
            "settings": settings,
            "ipmap": ipmap,
            "at": time.monotonic(),
        }

    def _privileges(self):
        now = time.monotonic()
        cache = self._cache
        if cache is None or now - cache["at"] >= self._ttl:
            with self._lock:
                now = time.monotonic()
                cache = self._cache
                if cache is None or now - cache["at"] >= self._ttl:
                    self._refresh_locked()
                    cache = self._cache
        return cache["settings"], cache["ipmap"]

    # -- request handling --------------------------------------------------
    def __call__(self, environ, start_response):
        method = (environ.get("REQUEST_METHOD") or "GET").upper()
        path = environ.get("PATH_INFO") or ""
        ip = environ.get("REMOTE_ADDR") or ""

        settings, ipmap = self._privileges()
        resolved = ipmap.get(_canonical_ip(ip))
        if resolved is not None:
            username, login = resolved
        else:
            username, login = None, None
        if username is not None:
            entry = settings.get(username)
            folders = (
                entry.get("folders") or self._default_folders
                if isinstance(entry, dict)
                else self._default_folders
            )
            who = username
        else:
            folders = self._default_folders
            who = "(anonymous)"

        # Record the resolved identity before the allow/deny decision, so
        # WsgiDAV's request log attributes every request -- including denied
        # ones -- to a tailnet user. Unknown devices get "" (the log's own
        # "(anonymous)" fallback), matching http_authenticator's convention and
        # keeping dir_browser's is_authenticated correct.
        environ["wsgidav.auth.user_name"] = username or ""

        # Hand the resolved identity to downstream middleware (the read-only
        # web listing) so it can show only the folders this user may actually
        # enter, without re-deriving ip -> user -> folders. Purely additive:
        # nothing on the allow/deny path reads it.
        environ["tailscale.identity"] = {
            "username": username,
            "login": login,
            "who": who,
            "folders": folders,
        }

        # wsgidav already normalised PATH_INFO (no `..`, collapsed `//`);
        # re-check defensively.
        if ".." in path.split("/"):
            return self._deny(environ, start_response, who, "path traversal", login)

        if path == "*":  # server-wide `OPTIONS *` — no resource, allow
            return self._allow(environ, start_response, who, None, login)

        segments = [seg for seg in path.split("/") if seg and seg != "."]

        if not segments:
            # Share root: listable, not writable — except a zip download, which
            # is a read (see is_read_request).
            if not is_read_request(environ, method):
                return self._deny(
                    environ, start_response, who, "share root is not writable", login
                )
            return self._allow(environ, start_response, who, None, login)

        perm, prefix = self._resolve(folders, segments)
        if perm is None:
            return self._deny(
                environ, start_response, who, f"no privilege for /{segments[0]}", login
            )

        if not is_read_request(environ, method):  # a write
            if perm != "rw":
                return self._deny(
                    environ, start_response, who, f"/{prefix} is read-only", login
                )
            if method in ("MOVE", "COPY"):
                dest = self._destination_segments(
                    environ.get("HTTP_DESTINATION", "")
                )
                if dest is None:
                    return self._deny(
                        environ, start_response, who, "unparseable Destination", login
                    )
                dest_perm, _ = self._resolve(folders, dest)
                if dest_perm != "rw":
                    return self._deny(
                        environ,
                        start_response,
                        who,
                        "destination is not writable",
                        login,
                    )

        return self._allow(environ, start_response, who, perm, login)

    def _resolve(self, folders, segments):
        # Delegates to the module-level resolve_permission so the web listing
        # shares this exact algorithm (single source of truth for the boundary).
        return resolve_permission(self._world_writable, folders, segments)

    def _destination_segments(self, destination):
        """Segment list of a MOVE/COPY Destination URL, relative to the share,
        or None if it cannot be parsed or points at the share root."""
        if not destination:
            return None
        try:
            path = urllib.parse.urlsplit(destination).path
        except ValueError:
            return None
        share = self._share
        if path == share:
            return None
        if share and path.startswith(share + "/"):
            path = path[len(share) :]
        segments = [seg for seg in path.split("/") if seg and seg != "."]
        return segments or None

    def _short_dest(self, destination):
        """Path component of a MOVE/COPY Destination URL, for the audit log."""
        if not destination:
            return "?"
        try:
            return urllib.parse.urlsplit(destination).path or "?"
        except ValueError:
            return destination

    def _queue_metadata_refresh(self, method, path, environ):
        """Queue a targeted metadata refresh for the folder(s) a successful
        mutation may have changed.

        Fire-and-forget: metadata_trigger enqueues on a deduped queue drained
        by a single out-of-process worker, so this never blocks the response
        and a burst of changes to one folder collapses to a single refresh.

        The affected folder is the one whose recursive size could have moved:
        for PUT/DELETE the folder *containing* the path, for MKCOL the created
        folder itself (it had no metadata before), and for MOVE/COPY the
        parents of both source and destination. The share root is never
        queued — it is folders-only — and metadata_trigger guards that too.
        """
        segments = [seg for seg in path.split("/") if seg and seg != "."]
        targets = []
        if method == "MKCOL":
            targets.append(segments)
        else:
            targets.append(segments[:-1])
        if method in ("MOVE", "COPY"):
            dest = self._destination_segments(environ.get("HTTP_DESTINATION", ""))
            if dest:
                targets.append(dest[:-1])
        for segs in targets:
            if segs:  # empty -> the share root, which stays metadata-free
                metadata_trigger.maybe_recalc(os.path.join(self._share, *segs))

    def _allow(self, environ, start_response, who, folder_perm, login=None):
        # (wsgidav.auth.user_name is already set in __call__.)
        perms = ["browse_dir"]
        if folder_perm == "rw":
            perms += ["edit_resource", "delete_resource"]
        environ["wsgidav.auth.permissions"] = tuple(perms)

        method = (environ.get("REQUEST_METHOD") or "GET").upper()
        if is_read_request(environ, method):
            # A read: never audited ("don't log that the user saw something").
            return self.next_app(environ, start_response)

        # Everything else is a mutation (an unknown verb is treated as a write,
        # matching the permission check above): audited. A PUT additionally is
        # bracketed by start/finish records so a large upload carries two
        # distinct timestamps. The finish record is emitted from a wrapper
        # around the response iterator, NOT right after next_app returns:
        # wsgidav's RequestServer.__call__ is a generator, so do_PUT (and the
        # start_response call our `traced` wraps) only runs while the body is
        # iterated. Wrapping the iterator means the finish record carries the
        # real status and the true upload duration (the body is drained inside
        # do_PUT, request_server.py _stream_data).
        path = environ.get("PATH_INFO") or ""
        ip = environ.get("REMOTE_ADDR") or "?"
        length = environ.get("CONTENT_LENGTH") or "?"

        captured = {}

        def traced(status, headers, exc_info=None):
            captured["status"] = status
            return start_response(status, headers, exc_info)

        if method == "PUT":
            self._audit.write(who, login, ip, "PUT-START", path, f"({length} bytes)")
        t0 = time.monotonic()

        def _finish(app_iter):
            rejected = None
            try:
                for chunk in app_iter:
                    yield chunk
            except Exception as exc:
                # wsgidav rejects some mutations we let through (405 MKCOL on an
                # existing collection, 409, 400, ...) by raising a DAVError that
                # the ErrorPrinter middleware upstream turns into the response --
                # that path bypasses our `traced`, so recover the HTTP status
                # from the exception (DAVError carries it in `.value`) instead of
                # logging "???". Duck-typed so the gate stays standalone.
                code = getattr(exc, "value", None)
                if isinstance(code, int):
                    rejected = str(code)
                raise
            finally:
                elapsed = time.monotonic() - t0
                # A status from start_response (success, or an error that was
                # returned rather than raised) wins; else the rejected code.
                status = captured.get("status") or rejected or "???"
                if method == "PUT":
                    self._audit.write(
                        who, login, ip, "PUT-END", path,
                        f"{length} bytes {elapsed:.1f}s -> {status}",
                    )
                elif method in ("MOVE", "COPY"):
                    dest = self._short_dest(environ.get("HTTP_DESTINATION", ""))
                    self._audit.write(who, login, ip, method, path, f"-> {dest} -> {status}")
                else:
                    self._audit.write(who, login, ip, method, path, f"-> {status}")
                # Fire-and-forget: a mutation that succeeded (2xx) may have
                # changed a folder's recursive size or thumbnails. Queue a
                # targeted refresh of the affected folder(s). The response is
                # already fully sent by now, so this only adds an in-memory
                # enqueue (microseconds); the refresh runs out of process. A
                # rejected/failed mutation changes nothing, so it queues
                # nothing.
                if status.startswith("2") and method in (
                    "PUT", "DELETE", "MKCOL", "MOVE", "COPY"
                ):
                    self._queue_metadata_refresh(method, path, environ)
                if hasattr(app_iter, "close"):
                    app_iter.close()

        return _finish(self.next_app(environ, traced))

    def _deny(self, environ, start_response, who, reason, login=None):
        method = (environ.get("REQUEST_METHOD") or "GET").upper()
        logger.info(
            "403 %s %s from %s as %s: %s",
            method,
            environ.get("PATH_INFO"),
            environ.get("REMOTE_ADDR"),
            who,
            reason,
        )
        if not is_read_request(environ, method):
            # A denied *write* is audited (reads are not): this is the record of
            # someone trying to change something they may not touch.
            self._audit.write(
                who,
                login,
                environ.get("REMOTE_ADDR") or "?",
                f"{method}-DENIED",
                environ.get("PATH_INFO") or "",
                f"-> 403 ({reason})",
            )
        body = ("403 Forbidden\n" + reason + "\n").encode("utf-8")
        start_response(
            "403 Forbidden",
            [
                ("Content-Type", "text/plain; charset=utf-8"),
                ("Content-Length", str(len(body))),
            ],
        )
        return [body]
