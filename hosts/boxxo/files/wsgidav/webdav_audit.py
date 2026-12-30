#!/usr/bin/env python3
"""Append-only audit log for the boxxo WebDAV share.

Deliberately separated from the access-control gate (tailscale_identity.py) so
the security-critical gate stays focused. The gate decides WHAT gets recorded
(every mutation + denied write, never a read) and WHEN (a PUT is bracketed by
start/finish records, so a large upload carries two distinct timestamps); this
module owns the on-disk format and the file I/O.

Every line carries the client's Tailscale IP *and* its tailnet login, so an
actor can still be pinned down after the fact — even if the peer has already
left the tailnet (hit-and-run defence). One line per event; the target path is
the request's PATH_INFO, which wsgidav makes *relative to the share root* (the
`/data` mount prefix goes into SCRIPT_NAME), so a PUT to `/data/public/x` logs
as `/public/x`:

    2026-12-31 12:00:00 user=mika login=desudesudesu1919@gmail.com ip=100.93.12.85 PUT-END /mika/big.bin 1048576 bytes 3.2s -> 201

    2026-12-31 12:01:02 user=goneweird login=dev.gone.weird@gmail.com ip=100.124.239.113 PUT-DENIED /public/x.txt -> 403 (/public is read-only)

A logging failure must never break the file operation being logged, so every
write is best-effort: on error the line is dropped and a warning goes to the
wsgidav logger (journald).
"""

import logging
import os
import time

_LOG = logging.getLogger("wsgidav.webdav_audit")


class AuditLog:
    """Append-only, one-line-per-event audit log. Never raises."""

    def __init__(self, path):
        self.path = path

    def write(self, who, login, ip, event, target, extra=""):
        """Append one timestamped record.

        `who`/`login`/`ip` attribute the actor (the login is the tailnet
        identity, stable even if the device later leaves the tailnet); `event`
        is the WebDAV method (or ``METHOD-DENIED``); `target` is the request
        path; `extra` carries method-specific detail (byte count, elapsed
        seconds, destination, status). Best-effort: never raises.
        """
        if not self.path:
            return
        parts = [
            time.strftime("%Y-%m-%d %H:%M:%S"),
            "user=%s" % (who or "?"),
            "login=%s" % (login or "?"),
            "ip=%s" % (ip or "?"),
            event,
            target or "?",
        ]
        if extra:
            parts.append(extra)
        line = " ".join(parts) + "\n"
        try:
            directory = os.path.dirname(self.path)
            if directory:
                os.makedirs(directory, exist_ok=True)
            with open(self.path, "a", encoding="utf-8") as fh:
                fh.write(line)
        except Exception as exc:  # logging must never break the request
            _LOG.warning("audit log write failed (%s): %s", self.path, exc)