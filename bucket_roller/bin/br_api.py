#!/usr/bin/env python3
"""Bucket Roller webapp REST handler (v2.9.1): ONE same-origin JSON endpoint.

Registered via default/restmap.conf ([script:bucket_roller_api], match=/
bucket_roller/api, handler=br_api.BrApiHandler, output_modes=json). The SPA
fetches it same-origin with the session cookie:
    /en-US/splunkd/__raw/services/bucket_roller/api

Single payload (stats + runs + audit tail + candidates + guard verdict) so the
handler needs NO query-string parsing and the SPA can cache one fetch per
refresh. Source of truth: <app>/log/bucket_roller.log + the filesystem scan
(br_logparse.py - pure, unit-tested by harness test 51). Guard verdict is
read from the shared cluster-guard lib via a short-lived subprocess with a
30 s cache; ANY failure degrades to "unknown" (the SPA shows it honestly -
there is NO mock-data fallback anywhere in shipped code).
"""
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import br_logparse as lp  # noqa: E402  (sibling module, bin/ is on splunk's path)

APP_ROOT = os.path.abspath(os.path.join(HERE, ".."))
LOG_FILE = os.path.join(APP_ROOT, "log", "bucket_roller.log")
CONF_FILE = os.path.join(APP_ROOT, "default", "app.conf")
GUARD_LIB = os.path.join(HERE, "br-cluster-guard.sh")

try:  # Splunk provides splunk.rest at runtime; harness/ast only needs the import to survive.
    from splunk.rest import BaseRestHandler
except ImportError:  # pragma: no cover - unit-test / ast.parse path
    BaseRestHandler = object

_GUARD_CACHE = [0.0, None]
_SCAN_CACHE = [0.0, None]  # m4 (v2.9.4): the SPA polls every 3 s; a full
                           # var/lib/splunk walk per poll is wasteful - same
                           # 30 s TTL as the guard verdict.

# m4 (v2.9.4): tail-bounded log read. The console polls every 3 s and only
# ever shows the newest 40 lines + 7-day stats; reading a multi-MB log whole
# on every poll is pointless. Last LOG_TAIL_BYTES, capped at LOG_MAX_LINES
# parsed lines (newest kept).
LOG_TAIL_BYTES = 4 * 1024 * 1024
LOG_MAX_LINES = 20000


def _version():
    try:
        with open(CONF_FILE) as fh:
            m = re.search(r"^version = (.+)$", fh.read(), re.M)
            if m:
                return m.group(1).strip()
    except OSError:
        pass
    return "unknown"


def _splunk_home():
    return os.environ.get("SPLUNK_HOME") or "/opt/splunk"


def _guard():
    """Cluster verdict via the shared lib; fail-safe unknown (never a guess)."""
    if _GUARD_CACHE[1] and time.time() - _GUARD_CACHE[0] < 30:
        return _GUARD_CACHE[1]
    out = {"mode": "unknown", "detail": "guard probe unavailable from webapp"}
    try:
        proc = subprocess.run(
            ["bash", "-c", 'source "$1"; br_detect_cluster_mode', "bash", GUARD_LIB],
            capture_output=True, text=True, timeout=10)
        mode = (proc.stdout or "").strip().splitlines()[-1] if proc.stdout.strip() else ""
        if mode in ("standalone", "clustered", "unknown"):
            detail = out["detail"]
            try:
                # M2 (v2.9.3): br_cluster_detail takes the MODE as $1 (the lib's
                # case switch); without it every verdict fell through to the
                # wildcard "could not be determined" text, contradicting the
                # mode chip shown next to it.
                d = subprocess.run(
                    ["bash", "-c", 'source "$1"; br_cluster_detail "$2"',
                     "bash", GUARD_LIB, mode],
                    capture_output=True, text=True, timeout=10)
                lines = [l for l in (d.stdout or "").splitlines() if l.strip()]
                if lines:
                    detail = lines[-1].strip()
            except (subprocess.SubprocessError, OSError):
                pass
            out = {"mode": mode, "detail": detail}
    except (subprocess.SubprocessError, OSError):
        pass
    _GUARD_CACHE[0] = time.time()
    _GUARD_CACHE[1] = out
    return out


def _read_log():
    """(state, lines) for <app>/log/bucket_roller.log.

    m4 (v2.9.4): tail-bounded read (LOG_TAIL_BYTES from the end, partial
    first line dropped; parsed lines capped at LOG_MAX_LINES, newest kept).
    m5 (v2.9.4): "missing" (no log yet - first run not logged) is distinct
    from "unreadable" (permissions); the SPA surfaces both honestly instead
    of showing a bare empty state for either.
    """
    try:
        size = os.path.getsize(LOG_FILE)
    except FileNotFoundError:
        return "missing", []
    except OSError:
        return "unreadable", []
    try:
        with open(LOG_FILE, errors="replace") as fh:
            if size > LOG_TAIL_BYTES:
                fh.seek(size - LOG_TAIL_BYTES)
                fh.readline()  # drop the partial first line
            text = fh.read()
    except OSError:
        return "unreadable", []
    lines = lp.parse_lines(text)
    if len(lines) > LOG_MAX_LINES:
        lines = lines[-LOG_MAX_LINES:]
    return "ok", lines


def _scan(home):
    """Candidate scan with a 30 s TTL (m4, v2.9.4)."""
    if _SCAN_CACHE[1] and time.time() - _SCAN_CACHE[0] < 30:
        return _SCAN_CACHE[1]
    out = lp.scan_indexes(os.path.join(home, "var", "lib", "splunk"))
    _SCAN_CACHE[0] = time.time()
    _SCAN_CACHE[1] = out
    return out


def build_payload():
    state, lines = _read_log()
    home = _splunk_home()
    return {
        "generated": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "version": _version(),
        "log": {"state": state, "lines": len(lines)},
        "indexes": _scan(home),
        "runs": lp.group_runs(lines),
        "audit": lp.audit_tail(lines, 40),
        "audit_stats": lp.audit_stats(lines),
        "guard": _guard(),
        "host": {"disk": lp.disk_free(home), "splunk_home": home},
    }


class BrApiHandler(BaseRestHandler):
    def handle_GET(self):
        payload = build_payload()
        self.response.setHeader("content-type", "application/json")
        self.response.setHeader("cache-control", "no-store")
        self.response.write(json.dumps(payload))
