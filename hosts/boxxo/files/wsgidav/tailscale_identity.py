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

The module deliberately imports nothing from wsgidav so it can be unit-tested
standalone; WsgiDAV only needs the class to be importable and to honour the
``(wsgidav_app, next_app, config)`` / ``(environ, start_response)`` contract
(see ``wsgidav.mw.base_mw.BaseMiddleware``).
"""

import ipaddress
import json
import logging
import threading
import time
import urllib.parse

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
        ipmap = {_canonical_ip(ip): name for ip, name in ipmap_raw.items()}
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
        username = ipmap.get(_canonical_ip(ip))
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

        # wsgidav already normalised PATH_INFO (no `..`, collapsed `//`);
        # re-check defensively.
        if ".." in path.split("/"):
            return self._deny(environ, start_response, who, "path traversal")

        if path == "*":  # server-wide `OPTIONS *` — no resource, allow
            return self._allow(environ, start_response, who, None)

        segments = [seg for seg in path.split("/") if seg and seg != "."]

        if not segments:
            # Share root: listable, not writable.
            if method not in READ_VERBS:
                return self._deny(
                    environ, start_response, who, "share root is not writable"
                )
            return self._allow(environ, start_response, who, None)

        perm, prefix = self._resolve(folders, segments)
        if perm is None:
            return self._deny(
                environ, start_response, who, f"no privilege for /{segments[0]}"
            )

        if method not in READ_VERBS:  # a write
            if perm != "rw":
                return self._deny(
                    environ, start_response, who, f"/{prefix} is read-only"
                )
            if method in ("MOVE", "COPY"):
                dest = self._destination_segments(
                    environ.get("HTTP_DESTINATION", "")
                )
                if dest is None:
                    return self._deny(
                        environ, start_response, who, "unparseable Destination"
                    )
                dest_perm, _ = self._resolve(folders, dest)
                if dest_perm != "rw":
                    return self._deny(
                        environ,
                        start_response,
                        who,
                        "destination is not writable",
                    )

        return self._allow(environ, start_response, who, perm)

    def _resolve(self, folders, segments):
        """Return ``(perm, matched_prefix)`` for the most specific rule that
        covers ``segments``, or ``(None, None)`` if the user has no rule for
        the path at all.

        A *world-writable* prefix (e.g. ``public/inbox``, the shared drop box)
        wins over the user's folder rights, so it is read-write for everyone —
        identified users and unknown devices alike. Otherwise the longest
        folder-prefix match applies, which lets a nested key such as
        ``public/inbox`` refine its read-only parent ``public``.
        """
        for i in range(1, len(segments) + 1):
            prefix = "/".join(segments[:i])
            if prefix in self._world_writable:
                return "rw", prefix
        for i in range(len(segments), 0, -1):
            prefix = "/".join(segments[:i])
            if prefix in folders:
                return folders[prefix], prefix
        return None, None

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

    def _allow(self, environ, start_response, who, folder_perm):
        # (wsgidav.auth.user_name is already set in __call__.)
        perms = ["browse_dir"]
        if folder_perm == "rw":
            perms += ["edit_resource", "delete_resource"]
        environ["wsgidav.auth.permissions"] = tuple(perms)
        return self.next_app(environ, start_response)

    def _deny(self, environ, start_response, who, reason):
        logger.info(
            "403 %s %s from %s as %s: %s",
            environ.get("REQUEST_METHOD"),
            environ.get("PATH_INFO"),
            environ.get("REMOTE_ADDR"),
            who,
            reason,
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