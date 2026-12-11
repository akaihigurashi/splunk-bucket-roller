#!/usr/bin/env python3
"""Bucket Roller SPA REST handler (v2.9.1, actions v3.0.0): ONE same-origin
JSON endpoint, GET (payload) + POST (actions).

Registered via default/restmap.conf ([script:bucket_roller_api], match=/
bucket_roller/api, handler=br_api.BrApiHandler, output_modes=json). The SPA
fetches it same-origin with the session cookie:
    /en-US/splunkd/__raw/services/bucket_roller/api

GET: single payload (stats + runs + audit tail + candidates + guard verdict)
so the handler needs NO query-string parsing and the SPA can cache one fetch
per refresh. Source of truth: <app>/log/bucket_roller.log + the filesystem
scan (br_logparse.py - pure, unit-tested by harness test 51). Guard verdict is
read from the shared cluster-guard lib via a short-lived subprocess with a
30 s cache; ANY failure degrades to "unknown" (the SPA shows it honestly -
there is NO mock-data fallback anywhere in shipped code).

POST (v3.0.0): action endpoints that EXECUTE server-side, running the SAME
code paths as the CLI (bin/bucket_roller_setup -action ..., bin/
bucket-roller-enqueue). AUTH CHOICE (documented): requireAuthentication=true
in restmap.conf gates every method at the platform level; ON TOP of that the
destructive actions (create_indexes, and a REAL queue = not dry_run and not
test_mode) additionally require the admin role, read via current-context with
the handler's session key and FAIL CLOSED when introspection is unavailable.
Read-only actions (status, detect, count) and rehearsal queueing
(dry_run/test_mode) need any authenticated session. The standalone guard
refusal is enforced HERE, not merely displayed: a REAL queue on a
non-clustered instance is refused unless the operator sets force=true (v3.0.3
audited bypass; the CLI's --force equivalent). Index names are re-validated
against the queue allowlist semantics before enqueue runs.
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
SETUP_BIN = os.path.join(HERE, "bucket_roller_setup")
ENQUEUE_BIN = os.path.join(HERE, "bucket-roller-enqueue")

# v3.0.0 action policy (documented in the module docstring):
READ_ACTIONS = ("status", "detect")          # any authenticated session
ADMIN_ACTIONS = ("create_indexes",)          # admin role required
INDEX_NAME_RE = re.compile(r"^[A-Za-z0-9_.\-]+$")   # parity: enqueue's rule
MAX_QUEUE_INDEXES = 8
JOB_ID_RE = re.compile(r"^(\d+-\d+-[0-9a-f]{4}[0-9a-f]{4})\s*$", re.M)

try:  # Splunk provides splunk.rest at runtime; harness/ast only needs the import to survive.
    from splunk.rest import BaseRestHandler
except ImportError:  # pragma: no cover - unit-test / ast.parse path
    BaseRestHandler = object

_GUARD_CACHE = [0.0, None]
_SCAN_CACHE = [0.0, None]  # m4 (v2.9.4): the SPA polls every 3 s; a full
                           # var/lib/splunk walk per poll is wasteful - same
                           # 30 s TTL as the guard verdict.
# perf pass v3.0.0: parsed log memo, keyed on (size, mtime_ns) of the log file
_LOG_CACHE = [None, None]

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
    """v3.0.3: shared resolution chain, APP-RELATIVE first-class (the app lives
    in <home>/etc/apps/<app>, so home = APP_ROOT/../../.. - correct for ANY
    install location; splunkd does NOT reliably export SPLUNK_HOME to handler
    contexts, so env vars are fallbacks, never the assumption). Every candidate
    validated: etc/instance.cfg + bin/splunk. '' when nothing validates (callers
    show '-' rather than guessing /opt/splunk)."""
    def ok(d):
        return bool(d) and os.path.isfile(os.path.join(d, "etc", "instance.cfg")) \
            and os.access(os.path.join(d, "bin", "splunk"), os.X_OK)
    apprel = os.path.abspath(os.path.join(APP_ROOT, "..", "..", ".."))
    for cand in (os.environ.get("BUCKET_ROLLER_SPLUNK_HOME"),
                 os.environ.get("SPLUNK_HOME"),
                 apprel):
        if ok(cand):
            return cand
    for d in ("/opt/splunk", "/opt/splunkforwarder",
              os.path.join(os.path.expanduser("~"), "splunk")):
        if ok(d):
            return d
    return ""


def _guard():
    """Cluster verdict via the shared lib; fail-safe unknown (never a guess).

    v3.0.3: ONE subprocess call (br_cluster_report) returns the mode line plus
    CSV-safe evidence lines; the evidence is appended to the detail so the
    browser guard panel explains WHY the box landed on its verdict (user
    report 9.4.16: probe + server.conf "inconclusive" with zero diagnosis)."""
    if _GUARD_CACHE[1] and time.time() - _GUARD_CACHE[0] < 30:
        return _GUARD_CACHE[1]
    out = {"mode": "unknown", "detail": "guard probe unavailable from the web UI"}
    try:
        # v3.0.3: the guard's conf scan + btool signal need a VALID home;
        # splunkd-inherited env is not reliable in handler contexts, so pass
        # the app-relative-resolved home EXPLICITLY (never guess).
        env = dict(os.environ)
        env["BUCKET_ROLLER_SPLUNK_HOME"] = _splunk_home()
        proc = subprocess.run(
            ["bash", "-c", 'source "$1"; br_cluster_report', "bash", GUARD_LIB],
            capture_output=True, text=True, timeout=15, env=env)
        lines = [l.strip() for l in (proc.stdout or "").splitlines() if l.strip()]
        mode = lines[0] if lines else ""
        if mode in ("standalone", "clustered", "unknown"):
            # M2 (v2.9.3): br_cluster_detail takes the MODE as $1 - kept as a
            # second tiny call so the canonical wording stays single-sourced.
            detail = out["detail"]
            try:
                d = subprocess.run(
                    ["bash", "-c", 'source "$1"; br_cluster_detail "$2"',
                     "bash", GUARD_LIB, mode],
                    capture_output=True, text=True, timeout=10)
                dlines = [l for l in (d.stdout or "").splitlines() if l.strip()]
                if dlines:
                    detail = dlines[-1].strip()
            except (subprocess.SubprocessError, OSError):
                pass
            if len(lines) > 1:
                detail += " | evidence: " + " ".join(lines[1:])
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
    perf pass v3.0.0: parsed lines are memoized on (size, mtime_ns) - the 3 s
    audit polling re-reads the log only when it actually changed; between
    changes the tail read is one dict hit, not a 4 MiB parse.
    """
    try:
        st = os.stat(LOG_FILE)
    except FileNotFoundError:
        _LOG_CACHE[0] = None
        return "missing", []
    except OSError:
        _LOG_CACHE[0] = None
        return "unreadable", []
    key = (st.st_size, st.st_mtime_ns)
    if _LOG_CACHE[0] == key and _LOG_CACHE[1] is not None:
        return _LOG_CACHE[1]
    try:
        with open(LOG_FILE, errors="replace") as fh:
            if st.st_size > LOG_TAIL_BYTES:
                fh.seek(st.st_size - LOG_TAIL_BYTES)
                fh.readline()  # drop the partial first line
            text = fh.read()
    except OSError:
        _LOG_CACHE[0] = None
        return "unreadable", []
    lines = lp.parse_lines(text)
    if len(lines) > LOG_MAX_LINES:
        lines = lines[-LOG_MAX_LINES:]
    out = ("ok", lines)
    _LOG_CACHE[0] = key
    _LOG_CACHE[1] = out
    return out


def _scan(home):
    """Candidate scan with a 30 s TTL (m4, v2.9.4)."""
    if _SCAN_CACHE[1] and time.time() - _SCAN_CACHE[0] < 30:
        return _SCAN_CACHE[1]
    out = lp.scan_indexes(os.path.join(home, "var", "lib", "splunk"))
    _SCAN_CACHE[0] = time.time()
    _SCAN_CACHE[1] = out
    return out


def invalidate_scan_cache():
    """v3.0.2 (lab bug): a successful WRITE action changes what the filesystem
    scan sees - a created index gets its var/lib/splunk/<name> right away - but
    the 30 s TTL cache would keep serving the pre-action list, so the setup
    screen could still show MISSING after create_indexes said "created". Every
    successful write action (admin actions + queue) resets the memo; READ
    actions never do (they change nothing)."""
    _SCAN_CACHE[0] = 0.0
    _SCAN_CACHE[1] = None


# ---- v3.0.0 action helpers (pure where possible; harness test 55) --------
def _tail_error(out):
    """Last meaningful line of a failed action's output - the honest reason a
    non-zero exit happened (lab-proved v3.0.0: the UI used to show bare
    'http_500' because the failure body carried no error key)."""
    lines = [l for l in (out or "").splitlines() if l.strip()]
    return lines[-1][:300] if lines else "action exited non-zero"


def _run(cmd, timeout):
    """Run a CLI code path; (returncode, combined output)."""
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    out = proc.stdout or ""
    if proc.stderr:
        out += ("\n" if out else "") + proc.stderr
    return proc.returncode, out.strip()


def validate_queue_indexes(idxs):
    """Re-validate the queue selection with the SAME semantics enqueue uses
    (name regex, "_" prefix rule, system-index set) BEFORE anything runs.
    Raises ValueError with the operator-facing reason."""
    if not isinstance(idxs, list) or not idxs:
        raise ValueError("queue needs a non-empty indexes list")
    if len(idxs) > MAX_QUEUE_INDEXES:
        raise ValueError("queue accepts at most %d indexes per job" % MAX_QUEUE_INDEXES)
    for name in idxs:
        if not isinstance(name, str) or not INDEX_NAME_RE.match(name or ""):
            raise ValueError("rejected index name: %r (only letters, digits, "
                             "underscore, dot, hyphen allowed)" % (name,))
        if name.startswith("_"):
            raise ValueError("rejected index name: %s (names starting with \"_\" "
                             "are not allowed)" % name)
        if name in lp.SERVICE_INDEXES:
            raise ValueError("rejected index name: %s (system/service index)" % name)
    return list(idxs)


def guard_refusal(mode, dry_run, test_mode, force=False):
    """v3.0.3 policy, enforced server-side: a REAL run needs a clustered
    verdict OR an explicit force=true (operator bypass, audited). Standalone
    and unknown verdicts refuse otherwise; dry runs and test mode never do."""
    if dry_run or test_mode or force:
        return None
    if mode in ("standalone", "unknown"):
        return ("refused: %s instance - a REAL migration is only meaningful on "
                "an indexer cluster; dry_run / test_mode / force=true are the "
                "unaffected paths" % mode)
    return None


def audit_force_line(user, mode, force, outcome):
    """v3.0.3: append the operator-bypass audit line (verdict + force flag) to
    the app log - best effort, never fails the request."""
    ts = time.strftime("%Y-%m-%d %H:%M:%S")
    line = ('[%s] [WARN] cluster_force user=%s verdict=%s force=%s outcome=%s '
            '(v3.0.3 operator bypass)\n' % (ts, user or "?", mode,
                                            "true" if force else "false", outcome))
    try:
        os.makedirs(os.path.dirname(LOG_FILE), exist_ok=True)
        with open(LOG_FILE, "a") as fh:
            fh.write(line)
    except OSError:
        pass


def roles_ok(roles, destructive):
    """Destructive actions need an explicit admin role; None (introspection
    unavailable) fails closed. Non-destructive: any authenticated session."""
    if not destructive:
        return True
    return bool(roles) and "admin" in roles


def queue_command(idxs, dry_run, test_mode, test_buckets, test_events, force=False,
                  session_key=None):
    # requested-via 'app': the CLI's audit vocabulary knows exactly two origins
    # ('app' = via the Splunk Web app surface - dashboards AND the SPA - 'cli');
    # lab-proved v3.0.0: anything else exits 2 before the queue file exists.
    cmd = ["bash", ENQUEUE_BIN, "--requested-via", "app"]
    for name in idxs:
        cmd += ["--index", name]
    if dry_run:
        cmd.append("--dry-run")
    if force:
        cmd.append("--force")  # v3.0.3 operator bypass (job spec records it)
    # v3.0.4 enterprise auth-wall fix: thread the OPERATOR's session key so the
    # CLI can do authenticated local management REST (roll-hot-buckets on
    # enterprise). Short-lived argv of the enqueue spawn only; the worker
    # passes it to the CLI via ENV and blanks it before terminal job moves.
    if session_key:
        cmd += ["--session-key", str(session_key)]
    if test_mode:
        cmd.append("--test-mode")
        for knob, val, lo, hi in (("test_buckets", test_buckets, 1, 50),
                                  ("test_events", test_events, 1, 10000)):
            if val is None:
                continue
            try:
                n = int(val)
            except (TypeError, ValueError):
                raise ValueError("--%s must be an integer" % knob.replace("_", "-"))
            if not lo <= n <= hi:
                raise ValueError("--%s must be %d-%d" % (knob.replace("_", "-"), lo, hi))
            cmd += ["--" + knob.replace("_", "-"), str(n)]
    return cmd


def build_payload():
    state, lines = _read_log()
    home = _splunk_home()
    scan = _scan(home)
    # v3.0.0 candidate honesty (user screenshot: 20+ "0 legacy · clean" rows):
    # an index is a CANDIDATE only when it actually holds legacy buckets
    # (db/ with non-GUID dirs). Zero-legacy indexes are never offered; the
    # full scan still ships as "buckets" for the scene/progress totals and
    # the transparent "N indexes clean (not shown)" line.
    cands = [r for r in scan if r["legacy_db"] + r["legacy_colddb"] > 0]
    return {
        "generated": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "version": _version(),
        "log": {"state": state, "lines": len(lines)},
        "indexes": cands,
        "buckets": scan,
        "runs": lp.group_runs(lines),
        "audit": lp.audit_tail(lines, 40),
        "audit_stats": lp.audit_stats(lines),
        # v3.0.4: per-index event-count audit records (PRE/POST delta proof);
        # honest empty list when no run has counted yet (never a mock 0).
        "event_audit": lp.event_audit_tail(lines, 40),
        "guard": _guard(),
        "host": {"disk": lp.disk_free(home), "splunk_home": home},
    }


class BrApiHandler(BaseRestHandler):
    def handle_GET(self):
        payload = build_payload()
        self.response.setHeader("content-type", "application/json")
        self.response.setHeader("cache-control", "no-store")
        self.response.write(json.dumps(payload))

    # ---- v3.0.0 POST actions -------------------------------------------
    def _reply(self, status, obj):
        self.response.setStatus(status)
        self.response.setHeader("content-type", "application/json")
        self.response.setHeader("cache-control", "no-store")
        self.response.write(json.dumps(obj))

    def _roles(self):
        """(username, roles|None). Roles come from current-context with the
        dispatcher's session key; None = introspection unavailable (fail
        closed for destructive actions). Evidence: splunk/rest dispatch()
        provides request['userName'] + sessionKey (9.2.1 source); and
        simpleRequest returns a (serverStatus, serverResp) TUPLE - lab-proved
        v3.0.0 (json.loads on the tuple raised TypeError and failed closed)."""
        user = ""
        try:
            user = (self.request or {}).get("userName") or ""
        except Exception:
            pass
        roles = None
        try:
            from splunk.rest import simpleRequest
            status, raw = simpleRequest("/services/authentication/current-context?output_mode=json",
                                        sessionKey=self.sessionKey)
            if isinstance(raw, bytes):
                raw = raw.decode()
            entry = json.loads(raw)["entry"][0]["content"]
            roles = entry.get("roles") or []
        except Exception:
            roles = None
        return user, roles

    def handle_POST(self):
        raw = (self.request or {}).get("payload") or ""
        try:
            body = json.loads(raw) if raw.strip() else {}
        except ValueError:
            self._reply(400, {"ok": False, "error": "body is not JSON"})
            return
        if not isinstance(body, dict):
            self._reply(400, {"ok": False, "error": "body is not a JSON object"})
            return
        action = body.get("action")
        user, roles = self._roles()
        destructive = action in ADMIN_ACTIONS or (
            action == "queue" and not (body.get("dry_run") or body.get("test_mode")))
        if destructive and not roles_ok(roles, True):
            self._reply(403, {"ok": False, "error":
                              "admin role required for destructive actions (user=%s)" % (user or "?")})
            return
        try:
            if action in READ_ACTIONS:
                rc, out = _run(["bash", SETUP_BIN, "-action", action], 120)
                payload = {"ok": rc == 0, "action": action, "user": user, "output": out}
                if rc != 0:
                    payload["error"] = _tail_error(out)  # UI shows the reason, not "http_500"
                self._reply(200 if rc == 0 else 500, payload)
            elif action in ADMIN_ACTIONS:
                rc, out = _run(["bash", SETUP_BIN, "-action", action], 120)
                payload = {"ok": rc == 0, "action": action, "user": user, "output": out}
                if rc == 0:
                    invalidate_scan_cache()  # v3.0.2: the action changed the tree
                if rc != 0:
                    payload["error"] = _tail_error(out)
                self._reply(200 if rc == 0 else 500, payload)
            elif action == "count":
                # v3.0.4: on-demand event-count audit (READ-ONLY, no destructive
                # gate). REST auth = the operator's session key (in-process, no
                # stored creds); missing key => honest module unavailable.
                import br_eventcount as ec
                idx = body.get("index")
                ranges = body.get("ranges")
                method = body.get("method", "dbinspect")
                if not isinstance(idx, str) or not re.match(r"^[A-Za-z0-9_.\-]+$", idx):
                    self._reply(400, {"ok": False, "error": "bad index name"})
                    return
                if not isinstance(ranges, list) or any(
                        not isinstance(r, dict)
                        or not isinstance(r.get("earliest"), int)
                        or not isinstance(r.get("latest"), int) for r in ranges):
                    self._reply(400, {"ok": False, "error":
                                      "ranges must be a list of {earliest,latest} int objects"})
                    return
                if method not in ("tstats", "dbinspect"):
                    self._reply(400, {"ok": False, "error": "bad method (tstats|dbinspect)"})
                    return
                auth = {"session_key": self.sessionKey} if getattr(self, "sessionKey", None) else None
                res = ec.count_events(_splunk_home(), idx, ranges, auth=auth, method=method)
                self._reply(200 if res.get("ok") else 500, res)
            elif action == "queue":
                idxs = validate_queue_indexes(body.get("indexes"))
                force = bool(body.get("force"))  # v3.0.3 operator bypass
                mode = _guard()["mode"]
                refusal = guard_refusal(mode, bool(body.get("dry_run")),
                                        bool(body.get("test_mode")), force)
                if refusal:
                    audit_force_line(user, mode, force, "refused")
                    self._reply(403, {"ok": False, "error": refusal})
                    return
                rc, out = _run(queue_command(idxs, bool(body.get("dry_run")),
                                             bool(body.get("test_mode")),
                                             body.get("test_buckets"), body.get("test_events"),
                                             force,
                                             session_key=getattr(self, "sessionKey", None)), 300)
                m = JOB_ID_RE.search(out or "")
                payload = {"ok": rc == 0, "action": "queue", "user": user,
                           "job_id": m.group(1) if m else None,
                           "dry_run": bool(body.get("dry_run")),
                           "test_mode": bool(body.get("test_mode")),
                           "force": force,
                           "output": out}
                if rc == 0:
                    invalidate_scan_cache()  # v3.0.2: a queued job moves buckets
                    if force:
                        # audit records verdict + forced flag on every queue
                        audit_force_line(user, mode, force, "queued")
                else:
                    payload["error"] = _tail_error(out)
                    if force:
                        audit_force_line(user, mode, force, "failed")
                self._reply(200 if rc == 0 else 500, payload)
            else:
                self._reply(400, {"ok": False, "error": "unknown action %r" % (action,)})
        except ValueError as e:
            self._reply(400, {"ok": False, "error": str(e)})
        except subprocess.SubprocessError:
            self._reply(504, {"ok": False, "error": "action timed out"})
        except OSError as e:
            self._reply(500, {"ok": False, "error": "spawn failed: %s" % (e,)})
