#!/usr/bin/env python3
"""Bucket Roller SPA REST handler (v2.9.1, actions v3.0.0): ONE same-origin
JSON endpoint, GET (payload) + POST (actions).

Registered via default/restmap.conf ([script:bucket_roller_api], match=/
bucket_roller/api, handler=br_api.BrApiHandler, output_modes=json). The SPA
fetches it same-origin with the session cookie:
    /en-US/splunkd/__raw/services/bucket_roller/api

GET: single payload (stats + runs + audit tail + candidates + guard verdict)
so the handler needs NO query-string parsing and the SPA can cache one fetch
per refresh. v3.0.6 SOURCE OF TRUTH: the bucket_roller INDEX (full audit/event
stream) and bucket_roller_snapshot INDEX (per-bucket state), read via the
operator's session key - because a cluster bundle overwrite wipes app-local
state. The app-local log (<app>/log/bucket_roller.log) + filesystem scan
(br_logparse.py - pure, unit-tested by harness test 51) are a LABELED FALLBACK
CACHE only, used when an index is unreachable; payload["read_source"] /
["sources"] tell the UI which source served each section (index vs local-cache).
Guard verdict is read from the shared cluster-guard lib via a short-lived
subprocess with a 30 s cache; ANY failure degrades to "unknown" (the SPA shows
it honestly - there is NO mock-data fallback anywhere in shipped code).

v3.1.0 PERF FIX: every expensive GET stage (guard subprocess, var/lib scan,
the fs bucket-detail fallback, the log parse, the five index reads) keeps its
30 s memo in a FILE-BACKED tier under <app>/state/rest-cache/ in addition to
the module-level memo. Lab evidence 2026-12-12: back-to-back requests on a
cluster peer share NO module state (constant 1.0-1.8 s per call, zero cache
benefit while baseline splunkd REST is 0.011 s), so a TTL that dies with the
worker is no TTL at all. The file tier changes nothing semantically: same
30 s cadence, values are exactly what the live path computed (successes AND
honest errors), every entry is identity-checked against its inputs (home, mgmt
endpoint, probe hook, log path+key), and ANY miss/corruption falls through to
the live path - which stays the only source of truth. state/ is runtime
state (git-ignored, packager-stripped, bundle-overwrite-wiped: harmless for a
cache - it rebuilds cold). Harness tests 77/78 prove the sharing + honesty
legs.

POST (v3.0.0): action endpoints that EXECUTE server-side, running the SAME
code paths as the CLI (bin/bucket_roller_setup -action ..., bin/
bucket-roller-enqueue). AUTH CHOICE (documented): requireAuthentication=true
in restmap.conf gates every method at the platform level; ON TOP of that the
destructive actions (create_indexes, and a REAL queue = not dry_run and not
test_mode) additionally require the admin role, read via current-context with
the handler's session key and FAIL CLOSED when introspection is unavailable.
Read-only actions (status, detect, count) and rehearsal queueing
(dry_run/test_mode) need any authenticated session. v3.0.6 publish_snapshot
(delivers the per-bucket inventory into bucket_roller_snapshot via the operator
session) also needs any authenticated session - it writes app audit data only,
never user indexes/buckets. v3.1.0 verify_now (§3.5 "Run verification now")
dispatches the role-appropriate verification stanzas immediately via the
operator session (v3.1.0 placement leg: counts always + the placement leg
follows the node role - master measurement / member cluster-ack / standalone
N/A) - read-only scans + app-audit writes only, any authenticated session; a
refused stanza defers to the */5 cron backstop, never loses the pass. The standalone guard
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
import tempfile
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
# v3.1.0 PERF FIX: the fs bucket-detail fallback memo (see
# _fs_bucket_detail_cached): [ts, records] + the home it was walked for.
_FS_DETAIL_CACHE = [0.0, None]
_FS_DETAIL_CACHE_ID = [None]

# ---- v3.1.0 PERF FIX: file-backed TTL cache tier (survives handler-worker churn)
# Lab evidence 2026-12-12 (orchestrator probe, v3.1.0 on a cluster peer): the
# SPA endpoint costs 1.0-1.8 s per call and BACK-TO-BACK calls show NO cache
# benefit (cold 1.42 s, immediately-warm 1.19 s, +35 s-cold 1.14 s) while
# baseline splunkd REST (server/info) is 0.011 s -> a CONSTANT per-request cost
# inside the handler path. Every memo above is MODULE-level: it dies with
# whatever worker/context served the previous request, so on the lab node each
# request re-pays the guard subprocess + var/lib walk + index searches + log
# parse. This tier persists the SAME 30 s TTL semantics as JSON files under
# <app>/state/rest-cache/ (atomic replace, input-identity checked): whichever
# worker serves the next request can reuse it. HONESTY (semantics unchanged):
# the cache stores exactly what the live path computed - rows, verdicts and
# errors included, NEVER mock data; a miss / corrupt / foreign / stale entry
# falls through to the live path, which remains the only source of truth.
# state/ is runtime state: git-ignored, packager-stripped, and wiped by a
# cluster bundle overwrite - all harmless for a cache (it rebuilds cold).
CACHE_DIR = os.environ.get("BUCKET_ROLLER_CACHE_DIR") or \
    os.path.join(APP_ROOT, "state", "rest-cache")
CACHE_TTL = 30                      # same cadence as every in-memory memo above
CACHE_MAX_BYTES = 8 * 1024 * 1024   # never churn multi-MB files; the in-memory
                                    # tier keeps serving those within a worker
_CACHE_SCHEMA = 1


def _cache_file(name):
    return os.path.join(CACHE_DIR, name + ".json")


def _cache_read(name):
    """Stored value | None. ANY problem (missing / corrupt / stale / foreign
    schema) is a MISS - the caller falls through to the live path. Never
    raises, never serves data it cannot validate."""
    try:
        with open(_cache_file(name)) as fh:
            doc = json.load(fh)
    except (OSError, ValueError):
        return None
    if not isinstance(doc, dict) or doc.get("schema") != _CACHE_SCHEMA:
        return None
    try:
        age = time.time() - float(doc.get("ts"))
    except (TypeError, ValueError):
        return None
    if age < 0 or age >= CACHE_TTL:
        return None
    return doc.get("value")


def _cache_write(name, value):
    """Best-effort atomic persist (never raises). Oversized payloads are
    skipped - the in-memory tier still serves them within one worker."""
    tmp = None
    try:
        blob = json.dumps({"schema": _CACHE_SCHEMA, "ts": time.time(),
                           "value": value})
        if len(blob) > CACHE_MAX_BYTES:
            return
        os.makedirs(CACHE_DIR, exist_ok=True)
        fd, tmp = tempfile.mkstemp(prefix=os.path.basename(_cache_file(name)) + ".",
                                   dir=CACHE_DIR)
        with os.fdopen(fd, "w") as fh:
            fh.write(blob)
        os.replace(tmp, _cache_file(name))
    except (OSError, ValueError, TypeError):
        pass
    finally:
        if tmp:
            try:
                os.remove(tmp)          # no-op once the replace succeeded
            except OSError:
                pass


def _cache_drop(names):
    """Drop cache files by stage name (best-effort; used by the write-action
    invalidation so a stale memo cannot outlive the action that changed truth)."""
    for name in names:
        try:
            os.remove(_cache_file(name))
        except OSError:
            pass


def _idx_identity():
    """What an index read depends on: the mgmt endpoint override (test seam) +
    the resolved splunk home. A mismatch is a MISS, never cross-box data."""
    return [INDEX_MGMT_URI or "", _splunk_home()]

# m4 (v2.9.4): tail-bounded log read. The console polls every 3 s and only
# ever shows the newest 40 lines + 7-day stats; reading a multi-MB log whole
# on every poll is pointless. Last LOG_TAIL_BYTES, capped at LOG_MAX_LINES
# parsed lines (newest kept).
LOG_TAIL_BYTES = 4 * 1024 * 1024
LOG_MAX_LINES = 20000

# ---- v3.0.6 index-persistence (user: cluster bundle overwrite wipes app-local
# state, so EVERY run artifact must live in a Splunk INDEX) --------------------
# Two indexes, read via the OPERATOR's session key (self.sessionKey - the same
# auth proven for the v3.0.4 count action):
#   bucket_roller           full audit/event stream (sourcetype bucket_roller:cli)
#                           -> runs / audit tail / audit_stats / event_audit
#   bucket_roller_snapshot  per-bucket state inventory (bucket_roller:snapshot)
#                           -> bucket_state detail (names/guid/state/size/
#                              eventCount/earliest/latest/migrated/run_id)
# The app-local log/state is a LABELED FALLBACK CACHE only, used when an index
# is unreachable. Payload keys are unchanged (drop-in for the UI); the new
# additive keys are "bucket_state", "read_source" and "sources".
AUDIT_INDEX = "bucket_roller"
SNAPSHOT_INDEX = "bucket_roller_snapshot"
AUDIT_SOURCETYPE = "bucket_roller:cli"
# v3.0.6 merge-seam: the CLI writer (bin/bucket-roller snapshot_emit) is
# authoritative - sourcetype bucket_roller:snapshot, action snapshot_bucket
# (matches the savedsearches family). NOT bucket_roller:bucket.
SNAPSHOT_SOURCETYPE = "bucket_roller:snapshot"
INDEX_READ_TTL = 30          # same cadence as the guard/scan caches (3 s polls)
INDEX_READ_ENABLED = True    # tests disable to force the labeled local fallback
INDEX_MGMT_URI = None        # test override; None => resolve from splunk home
_AUDIT_IDX_CACHE = [0.0, None]   # (ts, (rows|None, error|None))
_SNAP_IDX_CACHE = [0.0, None]    # (ts, (records|None, error|None))

# v3.0.6 read-seam: delivered _raw is a HEC-style ENVELOPE
# {"time","host","index","source","sourcetype","event":{run_id,level,action,
# message,bucket,...}} (oneshot indexes the whole line). Bare `| spath` does NOT
# flatten event{} on 9.2.x (docs idiom: spath path=event{}.k), so run_id/action
# would be None. Flatten explicitly: extract event{} into ev, then spath ev into
# flat keys. A bare `| spath input=_raw` ALSO runs so a FLAT _raw (HEC-collector
# style, no envelope) still yields its fields - both delivery shapes read.
# v3.0.6 read-seam (lab-proven 9.2.1): bare / two-stage spath leaves event{} keys
# NULL; the WORKING idiom is PER-FIELD `spath input=_raw output=<k> path=event{}.<k>`.
# Extract each event{} key into ev_<k>, then coalesce with the bare-spath <k> so a
# FLAT _raw (HEC-collector style, no envelope) still reads. _time is metadata;
# time is the envelope top-level field (bare spath) - both outside the per-field list.
_AUDIT_FIELDS = ("run_id", "level", "action", "message")
_SNAP_FIELDS = ("run_id", "action", "index", "bucket_index", "bucket", "guid",
                "state", "migrated", "event_count", "size_on_disk_mb",
                "earliest", "latest", "old_name", "new_name", "message")


def _spath_flatten(fields):
    parts = ["| spath input=_raw "]
    for k in fields:
        parts.append("| spath input=_raw output=ev_%s path=event{}.%s " % (k, k))
    for k in fields:
        parts.append("| eval %s=coalesce(ev_%s, %s) " % (k, k, k))
    return "".join(parts)


AUDIT_SPL = (
    "search index=%s sourcetype=%s earliest=-30d " + _spath_flatten(_AUDIT_FIELDS) +
    "| sort 0 -_time | head %d | table _time, time, run_id, level, action, message"
) % (AUDIT_INDEX, AUDIT_SOURCETYPE, LOG_MAX_LINES)
SNAPSHOT_SPL = (
    "search index=%s sourcetype=%s earliest=-30d " + _spath_flatten(_SNAP_FIELDS) +
    "| where action=\"snapshot_bucket\" | sort 0 -_time | head %d "
    "| table _time, time, run_id, index, bucket_index, bucket, guid, state, "
    "migrated, event_count, size_on_disk_mb, earliest, latest, old_name, new_name, message"
) % (SNAPSHOT_INDEX, SNAPSHOT_SOURCETYPE, LOG_MAX_LINES)

# ---- v3.1.0 §6 verification proofs + §6A lifecycle (additive payload keys) --
# §6 Proofs/Management Record data: the §3 verification records (br_verify.py
# + the two savedsearches stanzas land them in bucket_roller_snapshot under
# sourcetype bucket_roller:verify_placement|verify_count|verify_verdict) joined
# with the §3.1 verify_target registry in the AUDIT index (the registry is the
# ONLY source of bucket_old/pre_count/run_id for a proof row). INDEX-ONLY by
# construction - the filesystem can never prove replication; an unreachable
# index renders an honest empty list (source "unavailable"), never a fake.
# §6A lifecycle: the CLI's state file (state/lifecycle.ndjson, fixed NDJSON
# shape) is PRIMARY; the restart-anchor index records (§6A.2: restart_begin /
# recovery_observed / drain_complete / verify_cycle) corroborate and rebuild
# the stepper when the state file is gone (app-state wipe).
# cluster_ack/search_state/status (DEFECT M): the member ack stanza COLLECTS
# them, but `table` is a HARD projection - a field missing here never reaches
# _join_verify, so _pick(pl,"cluster_ack") stayed None and the Proofs UI's
# CLUSTER-ACKED branch could never render. Master-mode placement rows simply
# lack the keys (_pick tolerates absent -> None, never a false ack).
_VERIFY_FIELDS = ("event_key", "bucket_new", "index", "rec_index", "run_id",
                  "indexers_count", "threshold",
                  "ok", "note", "post_count", "peers_found",
                  "pre", "post", "delta", "verdict",
                  "cluster_ack", "search_state", "status")
_VERIFY_SPL = (
    "search index=%s (sourcetype=\"bucket_roller:verify_placement\" OR sourcetype=\"bucket_roller:verify_count\" OR sourcetype=\"bucket_roller:verify_verdict\") earliest=-30d "
    + _spath_flatten(_VERIFY_FIELDS) +
    "| sort 0 -_time | head %d "
    "| table _time, time, sourcetype, event_key, bucket_new, index, rec_index, run_id, indexers_count, threshold, ok, note, post_count, peers_found, pre, post, delta, verdict, cluster_ack, search_state, status"
) % (SNAPSHOT_INDEX, LOG_MAX_LINES)
# registry seam: br_verify's lab-proved read (per-field spath + coalesce);
# same field list as br_verify.REG_FIELDS minus level/message noise.
_VERIFY_REG_FIELDS = ("run_id", "action", "index", "bucket_old", "bucket_new",
                      "earliest", "latest", "pre_count", "guid")
_VERIFY_REGISTRY_SPL = (
    "search index=%s sourcetype=%s earliest=-7d " + _spath_flatten(_VERIFY_REG_FIELDS) +
    "| search action=\"verify_target\" | sort 0 -_time | head %d "
    "| table _time, time, run_id, index, bucket_old, bucket_new, earliest, latest, pre_count, guid"
) % (AUDIT_INDEX, AUDIT_SOURCETYPE, LOG_MAX_LINES)
# §6A.2 anchor records (audit index, spool-first §1 rules).
_LIFECYCLE_ANCHORS = ("restart_begin", "recovery_observed", "drain_complete",
                      "verify_cycle")
_LIFECYCLE_SPL = (
    "search index=%s sourcetype=%s earliest=-7d " + _spath_flatten(_AUDIT_FIELDS) +
    '| search action IN ("restart_begin", "recovery_observed", "drain_complete", "verify_cycle") '
    "| sort 0 _time | head %d | table _time, time, run_id, action, message"
) % (AUDIT_INDEX, AUDIT_SOURCETYPE, LOG_MAX_LINES)
LIFECYCLE_FILE = os.path.join(APP_ROOT, "state", "lifecycle.ndjson")
_VERIFY_IDX_CACHE = [0.0, None]     # (ts, (records|None, error|None))
_LIFECYCLE_IDX_CACHE = [0.0, None]  # (ts, (anchors|None, error|None))
# in-flight heuristic window (§6A.5): a non-terminal state whose last
# transition is newer than this AND has no later "complete" for the same
# run_id counts as in flight. A crashed run's stale state ages out instead of
# pinning the restart banner forever (labelled heuristic - the state file and
# the index records are the evidence, this window only frames them).
LIFECYCLE_INFLIGHT_S = 2 * 3600
# v3.1.1 §4: "aborted" is the honest terminal state for a run that announced
# a lifecycle but ended early (error / operator refusal / early exit) - the
# CLI exit trap emits it, so an aborted run never pins the in-flight banner.
_LIFECYCLE_TERMINAL = ("complete", "aborted")
_LIFECYCLE_ORDER = ("queued", "running", "restarting", "recovering",
                    "draining", "verifying", "complete", "aborted")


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


def _spool_pending():
    """v3.1.0 POST-RESTART DELIVERY-GAP fix (UI visibility, minimal): the
    honest count of records STUCK in the durable spool awaiting delivery.
    Cheapest source = the pending lines of the spool files themselves (the
    same count the CLI's spool_pending_count reports): oneshot.ndjson (audit
    stream) + oneshot_snapshot.ndjson (inventory), plus the HEC spool when it
    exists. Why records get stuck: a REAL run's own splunkd restart kills the
    cached CLI session, so the post-restart drains hit the 401 wall. Recovery
    (name it in the UI): refresh the service user's session (splunk login) +
    `bucket-roller --drain-spool` - delivery without another migration/
    restart. Read-only fs; never raises (a missing/unreadable spool reads 0 -
    the file log remains source of truth, never a fabricated alarm)."""
    home = _splunk_home()
    d = os.environ.get("BUCKET_ROLLER_ONESHOT_SPOOL_DIR")
    if not d and home:
        d = os.path.join(home, "var", "lib", "bucket_roller", "spool")
    n = 0
    files = []
    if d:
        files.append(os.path.join(d, "oneshot.ndjson"))
        files.append(os.path.join(d, "oneshot_snapshot.ndjson"))
        hec_dir = os.environ.get("BUCKET_ROLLER_HEC_SPOOL_DIR") or \
            os.path.join(d, "hec")
        files.append(os.path.join(hec_dir, "events.ndjson"))
    for f in files:
        try:
            with open(f, "r", encoding="utf-8", errors="replace") as fh:
                n += sum(1 for line in fh if line.strip())
        except OSError:
            continue   # absent/unreadable spool file contributes 0 (honest)
    return {"pending": n, "dir": d or ""}


def _guard_identity():
    """What the verdict depends on: the resolved home (passed to the guard
    subprocess) + the probe hooks the shared lib reads from the environment
    (probe file path AND its stat - a rewritten stub is a different input;
    REST base). Any change is a cache MISS, never a stale verdict."""
    ident = {"home": _splunk_home(),
             "rest_base": os.environ.get("BUCKET_ROLLER_CLUSTER_REST_BASE", "")}
    probe = os.environ.get("BUCKET_ROLLER_CLUSTER_PROBE_FILE", "")
    ident["probe"] = probe
    ident["probe_stat"] = None
    if probe:
        try:
            st = os.stat(probe)
            ident["probe_stat"] = [st.st_size, st.st_mtime_ns]
        except OSError:
            pass
    return ident


def _guard():
    """Cluster verdict via the shared lib; fail-safe unknown (never a guess).

    v3.0.3: ONE subprocess call (br_cluster_report) returns the mode line plus
    CSV-safe evidence lines; the evidence is appended to the detail so the
    browser guard panel explains WHY the box landed on its verdict (user
    report 9.4.16: probe + server.conf "inconclusive" with zero diagnosis).
    v3.1.0 PERF FIX: the 30 s verdict memo gained a file-backed tier (same
    TTL, identity-checked) so a fresh handler worker reuses the verdict
    instead of re-spawning the guard subprocess per request."""
    if _GUARD_CACHE[1] and time.time() - _GUARD_CACHE[0] < 30:
        return _GUARD_CACHE[1]
    ident = _guard_identity()
    fc = _cache_read("guard")
    if isinstance(fc, dict) and fc.get("identity") == ident and \
            isinstance(fc.get("verdict"), dict) and \
            fc["verdict"].get("mode") in ("standalone", "clustered", "unknown"):
        _GUARD_CACHE[0] = time.time()
        _GUARD_CACHE[1] = fc["verdict"]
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
    _cache_write("guard", {"identity": ident, "verdict": out})
    return out


_ROLE_CACHE = [0.0, None]   # [ts, {"role": ..., "note": ...}] - 30 s memo


def _key_bad_char(c):
    """True when c is whitespace or a control character - the CLI's charset
    rejection rule for session keys (bucket-roller --auth/BUCKET_ROLLER_AUTH
    validation: any OTHER printable charset is accepted - real Splunk keys
    carry ^ * + / =)."""
    return c.isspace() or ord(c) < 32 or ord(c) == 127


def _cached_session_home():
    """v3.1.2 hermeticity seam: the home dir whose ~/.splunk/authToken_* files
    hold the node's CACHED LOCAL CLI sessions. Mirrors the CLI's service-user
    resolution (autoload_cached_session reads ~<service user>/.splunk): the
    BUCKET_ROLLER_SPLUNK_USER env channel wins when set, else the PROCESS
    user - splunkd handlers run AS the service user, so ~ IS the service
    user's home there (the same established identity the CLI autoloads for
    local ops). Tests point it at a fixture dir (same seam idiom as the CLI's
    splunk_user_home; production behaviour unchanged)."""
    u = os.environ.get("BUCKET_ROLLER_SPLUNK_USER", "")
    if u:
        try:
            import pwd
            return pwd.getpwnam(u).pw_dir
        except (ImportError, KeyError):
            return "/home/" + u
    return os.path.expanduser("~")


def _cached_session_key():
    """v3.1.2: the node's CACHED LOCAL CLI session key ("" when none is
    usable) - a minimal Python reader mirroring the CLI's
    autoload_cached_session read rules. No such helper existed in br_api or
    the guard lib (the bash autoload is not callable from the handler), so
    the rules are mirrored minimally here: glob ~/.splunk/authToken_* and
    pick the NEWEST by mtime (the CLI's rule); parse defensively (an XML
    <sessionkey> element, else a raw key with a `username:` prefix stripped
    when the remainder still looks like a key); strip ONE stray trailing CR;
    reject via the SAME charset rule as an operator-supplied key (empty /
    whitespace / control chars / > 1024 chars). NEVER raises, NEVER logs or
    returns anything but '' or the key (the value never rides notes, argv or
    payloads). Consumed ONLY as the _node_role fallback when the handler has
    no operator session; the operator key keeps precedence there."""
    try:
        import glob
        files = glob.glob(os.path.join(_cached_session_home(),
                                       ".splunk", "authToken_*"))
        newest, newest_mt = "", -1.0
        for f in files:
            try:
                mt = os.stat(f).st_mtime
            except OSError:
                continue
            if mt >= newest_mt:
                newest_mt, newest = mt, f
        if not newest:
            return ""
        with open(newest, "r", encoding="utf-8", errors="replace") as fh:
            content = fh.read()
    except (OSError, ValueError):
        return ""
    content = content.rstrip("\n")   # the CLI's $(cat) strips trailing newlines
    key = ""
    if "<sessionkey>" in content:
        key = content.split("<sessionkey>", 1)[1].split("</sessionkey>", 1)[0]
    elif "<" not in content and ">" not in content:
        key = content
        if ":" in key:
            maybe = key.split(":", 1)[1]
            if maybe and not any(_key_bad_char(c) for c in maybe):
                key = maybe
    else:
        key = ""                     # markup without a sessionkey element
    if key.endswith("\r"):           # the CLI strips ONE stray trailing CR
        key = key[:-1]
    if not key or len(key) > 1024 or any(_key_bad_char(c) for c in key):
        return ""
    return key


def _node_role(force=False, session_key=None):
    """Node placement role via the shared guard lib (v3.1.0 placement leg):
    master|member|standalone|unknown. ONE subprocess (br_role_self_configure -
    the SAME function the CLI entry and the worker cycle call): it re-probes
    localhost master/buckets + peer/buckets AND re-asserts the role-managed
    conf overlay, so every UI verify-dispatch self-heals too. Decision: SHELL
    OUT to the shared lib rather than reimplement the probe in Python - the
    probe/overlay/auth discipline + test hooks are single-sourced in bash
    (same precedent as _guard above); a Python copy would drift. Fail-safe:
    any spawn/parse problem -> unknown (the lib itself never touches the
    overlay on an inconclusive probe). force=True skips the 30 s memo -
    verify_dispatch uses it so every user-initiated kick re-probes +
    re-asserts (the spec's self-healing contract); the 10 s GET poll keeps
    the memo (no subprocess per poll).

    DEFECT Q fix: session_key (the handler's operator session) is threaded
    into the probe env as BR_ROLE_SESSION_KEY so the guard lib's keyed retry
    can authenticate master/buckets + peer/buckets instead of eating 401x2
    and falling to the designed "unknown" fail-safe. ENV-PASSING ONLY: the
    key must NEVER appear in logs, notes, error text, or status payloads.
    No key (anonymous context) -> var absent -> unauth probe -> honest
    fail-safe, byte-identical to pre-fix behavior. Memo note: a memoized
    "unknown" can persist up to the 30 s TTL after a key becomes available
    (acceptable - the TTL expiry re-probes with the key).

    v3.1.2 fallback: splunkd's dispatch hands the handler a sessionKey ONLY
    for cookie-auth contexts - header-auth REST ("Authorization: Splunk
    <key>") leaves self.sessionKey falsy (live p1 2026-12-15: the API under
    header auth reported verify.node_role=unknown even though the node HAD
    a valid cached CLI session). When the caller passes no session key,
    _node_role falls back to the node's CACHED LOCAL session
    (_cached_session_key - ~/.splunk/authToken_*, the SAME established
    identity the CLI autoloads for local ops) through the SAME
    BR_ROLE_SESSION_KEY env channel. The operator key keeps precedence;
    with neither key the var stays ABSENT -> unchanged honest fail-safe.
    Memo semantics unchanged."""
    if not force and _ROLE_CACHE[1] and time.time() - _ROLE_CACHE[0] < 30:
        return _ROLE_CACHE[1]
    out = {"role": "unknown", "note": "role probe unavailable from the web UI"}
    try:
        env = dict(os.environ)
        env["BUCKET_ROLLER_SPLUNK_HOME"] = _splunk_home()
        if session_key:
            # DEFECT Q: operator session key -> probe env ONLY (never logged,
            # never returned); the guard lib reads BR_ROLE_SESSION_KEY first.
            env["BR_ROLE_SESSION_KEY"] = session_key
        else:
            # v3.1.2: keyless API context (header-auth dispatch) -> the node's
            # cached local CLI session instead of an unauth probe (ENV-only;
            # never logged/returned). No usable cache -> var ABSENT -> the
            # honest fail-safe, byte-identical to pre-v3.1.2.
            cached = _cached_session_key()
            if cached:
                env["BR_ROLE_SESSION_KEY"] = cached
        proc = subprocess.run(
            ["bash", "-c", 'source "$1"; br_role_self_configure', "bash", GUARD_LIB],
            capture_output=True, text=True, timeout=15, env=env)
        lines = [l.strip() for l in (proc.stdout or "").splitlines() if l.strip()]
        if lines and lines[0] in ("master", "member", "standalone", "unknown"):
            out = {"role": lines[0],
                   "note": " | ".join(lines[1:]) if len(lines) > 1 else ""}
    except (subprocess.SubprocessError, OSError):
        pass
    _ROLE_CACHE[0] = time.time()
    _ROLE_CACHE[1] = out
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
    v3.1.0 PERF FIX: the memo gained a file-backed tier (same (size, mtime_ns)
    key + log path identity): a fresh handler worker reuses the previous parse
    instead of re-parsing up to 20k lines per request (bench: the parse alone
    was 0.16 s of the 0.26 s cold-process request).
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
    ident = [LOG_FILE, st.st_size, st.st_mtime_ns]
    fc = _cache_read("log")
    if isinstance(fc, dict) and fc.get("identity") == ident and \
            fc.get("state") == "ok" and isinstance(fc.get("lines"), list):
        try:
            lines = [{"ts": datetime.fromisoformat(t) if t else None,
                      "level": lv, "msg": msg} for t, lv, msg in fc["lines"]]
        except (TypeError, ValueError):
            lines = None
        if lines is not None:
            out = ("ok", lines)
            _LOG_CACHE[0] = key
            _LOG_CACHE[1] = out
            return out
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
    _cache_write("log", {"identity": ident, "state": "ok",
                         "lines": [[ev["ts"].isoformat() if ev["ts"] else None,
                                    ev["level"], ev["msg"]] for ev in lines]})
    return out


def _scan(home):
    """Candidate scan with a 30 s TTL (m4, v2.9.4). v3.1.0 PERF FIX: the memo
    gained a file-backed tier (identity = home) so worker churn cannot re-walk
    var/lib/splunk per request."""
    if _SCAN_CACHE[1] and time.time() - _SCAN_CACHE[0] < 30:
        return _SCAN_CACHE[1]
    fc = _cache_read("scan")
    if isinstance(fc, dict) and fc.get("identity") == home and \
            isinstance(fc.get("records"), list):
        out = fc["records"]
    else:
        out = lp.scan_indexes(os.path.join(home, "var", "lib", "splunk"))
        _cache_write("scan", {"identity": home, "records": out})
    _SCAN_CACHE[0] = time.time()
    _SCAN_CACHE[1] = out
    return out


def _fs_bucket_detail_cached(home):
    """v3.1.0 PERF FIX: the per-bucket filesystem fallback inventory had NO
    cache of any kind - with the snapshot index unreachable it re-walked every
    candidate index's db/ + colddb/ (and _dir_bytes over every bucket dir) on
    EVERY request (bench: the walk dominated the unreachable-index path).
    Same 30 s TTL as the scan/guard memos, file-backed tier included (identity
    = home). publish_snapshot keeps calling the RAW _fs_bucket_detail: a
    delivery must see the tree as it is NOW, never a 30 s-old memo."""
    if _FS_DETAIL_CACHE[1] and time.time() - _FS_DETAIL_CACHE[0] < 30 \
            and _FS_DETAIL_CACHE_ID[0] == home:
        return _FS_DETAIL_CACHE[1]
    fc = _cache_read("fsdetail")
    if isinstance(fc, dict) and fc.get("identity") == home and \
            isinstance(fc.get("records"), list):
        out = fc["records"]
    else:
        out = _fs_bucket_detail(home)
        _cache_write("fsdetail", {"identity": home, "records": out})
    _FS_DETAIL_CACHE[0] = time.time()
    _FS_DETAIL_CACHE[1] = out
    _FS_DETAIL_CACHE_ID[0] = home
    return out


def invalidate_scan_cache():
    """v3.0.2 (lab bug): a successful WRITE action changes what the filesystem
    scan sees - a created index gets its var/lib/splunk/<name> right away - but
    the 30 s TTL cache would keep serving the pre-action list, so the setup
    screen could still show MISSING after create_indexes said "created". Every
    successful write action (admin actions + queue) resets the memo; READ
    actions never do (they change nothing). v3.1.0: the verification/lifecycle
    index caches join the reset - a verify_now dispatch or a queued run moves
    what the Proofs screen / lifecycle stepper must show (§6.9 immediate
    re-poll reads FRESH index truth, not a 30 s-old memo). v3.1.0 PERF FIX:
    the file-backed tier joins the reset with the SAME split as the in-memory
    memos (scan + fs-detail + verify + lifecycle; the audit/snapshot/guard/log
    memos keep their 30 s TTL exactly as before) - a write action must not
    leave a stale file for the next worker to serve."""
    _SCAN_CACHE[0] = 0.0
    _SCAN_CACHE[1] = None
    _VERIFY_IDX_CACHE[0] = 0.0
    _VERIFY_IDX_CACHE[1] = None
    _LIFECYCLE_IDX_CACHE[0] = 0.0
    _LIFECYCLE_IDX_CACHE[1] = None
    _FS_DETAIL_CACHE[0] = 0.0
    _FS_DETAIL_CACHE[1] = None
    _FS_DETAIL_CACHE_ID[0] = None
    # v3.1.0 placement leg: the role memo joins the write-action reset (a
    # successful verify_now dispatch re-probes on the NEXT call - the memo
    # never serves a pre-write role across a state change).
    _ROLE_CACHE[0] = 0.0
    _ROLE_CACHE[1] = None
    _cache_drop(("scan", "fsdetail", "verify", "lifecycle"))


# ---- v3.0.0 action helpers (pure where possible; harness test 55) --------
def _tail_error(out):
    """Last meaningful line of a failed action's output - the honest reason a
    non-zero exit happened (lab-proved v3.0.0: the UI used to show bare
    'http_500' because the failure body carried no error key)."""
    lines = [l for l in (out or "").splitlines() if l.strip()]
    return lines[-1][:300] if lines else "action exited non-zero"


def _run(cmd, timeout, env=None):
    """Run a CLI code path; (returncode, combined output). env=None inherits
    the parent environment; pass an explicit dict for env-only secrets."""
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                          env=env)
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


def queue_command(idxs, dry_run, test_mode, test_buckets, test_events, force=False):
    # requested-via 'app': the CLI's audit vocabulary knows exactly two origins
    # ('app' = via the Splunk Web app surface - dashboards AND the SPA - 'cli');
    # lab-proved v3.0.0: anything else exits 2 before the queue file exists.
    # v3.1.1 argv hygiene: the OPERATOR's session key NEVER rides this argv
    # (ps-visible) - it goes ENV-only via queue_env() below; the worker still
    # passes it to the CLI via ENV and blanks it before terminal job moves.
    cmd = ["bash", ENQUEUE_BIN, "--requested-via", "app"]
    for name in idxs:
        cmd += ["--index", name]
    if dry_run:
        cmd.append("--dry-run")
    if force:
        cmd.append("--force")  # v3.0.3 operator bypass (job spec records it)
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


def queue_env(session_key=None):
    """Environment for the enqueue spawn - v3.1.1 argv hygiene. The operator
    session key rides ENV ONLY, via BUCKET_ROLLER_AUTH: the app's EXISTING
    operator-session env channel (the CLI reads it, the worker threads it to
    the CLI via env, the guard lib reads it - no new credential name). argv
    is ps-visible, so the key NEVER goes there. None/empty => inherit the
    parent environment untouched (the no-key path is byte-identical)."""
    if not session_key:
        return None
    env = dict(os.environ)
    env["BUCKET_ROLLER_AUTH"] = str(session_key)
    return env


# ---- v3.0.6 index-read helpers (operator-session search; labeled fallback) --
def _idx_transport(session_key):
    """REST transport authenticated with the OPERATOR's session key (no stored
    creds). Reuses br_eventcount.RestTransport (the v3.0.4 count-action path,
    live-proven). INDEX_MGMT_URI overrides the endpoint for hermetic tests."""
    import br_eventcount as ec
    home = _splunk_home()
    auth = {"session_key": session_key} if session_key else None
    uri = INDEX_MGMT_URI or ec._mgmt_uri_from_home(home)
    return ec.RestTransport(splunk_home=home, auth=auth, mgmt_uri=uri, deadline_s=30)


# v3.1.0 §3 verification stanzas (savedsearches.conf): the UI "Run verification
# now" button dispatches them immediately instead of waiting for the */5 cron.
# v3.1.0 placement leg: THREE stanzas - counts always; the placement leg is
# ROLE-AWARE (master measures placement, member cluster-acks, standalone has no
# cluster to prove; unknown defers to the cron backstop - see _verify_stanzas_
# for_role). Both placement stanzas ship disabled=1 in the default conf; the
# role probe's overlay enables exactly one.
VERIFY_STANZAS = ("bucket_roller_verification_counts",
                  "bucket_roller_verification_placement",
                  "bucket_roller_verification_placement_ack")


def _verify_stanzas_for_role(role):
    """Role-aware stanza pick for the verify kick: counts always; placement
    follows the node role. unknown/standalone kick counts ONLY - the overlay
    was NOT re-asserted on an inconclusive probe (fail-safe, never a guess) and
    a standalone node has no cluster placement to prove; the cron backstop
    re-probes + re-asserts every cycle."""
    stanzas = [VERIFY_STANZAS[0]]
    if role == "master":
        stanzas.append(VERIFY_STANZAS[1])
    elif role == "member":
        stanzas.append(VERIFY_STANZAS[2])
    return stanzas


def verify_dispatch(session_key):
    """POST /servicesNS/nobody/bucket_roller/saved/searches/<stanza>/dispatch
    for the role-appropriate verification stanzas via the operator session.
    HONEST state: a stanza that refuses (auth wall, endpoint not served on this
    node) is reported per-stanza - the */5 cron cycle still runs the full
    pass, so a refusal defers, never loses, the verification. v3.1.0 placement
    leg: the node role is probed FIRST via the shared lib (which also
    re-asserts the managed overlay - self-healing) and picks the stanzas.
    Returns {ok, dispatched[], refused[{name, error}], note}."""
    import br_eventcount as ec
    try:
        tr = _idx_transport(session_key)
    except ec.CountError as e:
        return {"ok": False, "dispatched": [], "refused": [],
                "error": "transport unavailable: %s" % e,
                "note": "the */5 cron cycle still runs the verification pass"}
    # DEFECT Q: the operator session key rides into the probe env so the
    # re-probe authenticates (env-only; never logged/returned).
    role_info = _node_role(force=True, session_key=session_key)
                                         # every user-initiated kick re-probes +
                                         # re-asserts the overlay (self-healing)
    role = role_info["role"]
    names = _verify_stanzas_for_role(role)
    dispatched, refused = [], []
    for name in names:
        url = "%s/servicesNS/nobody/bucket_roller/saved/searches/%s/dispatch" % (tr.mgmt, name)
        try:
            # dispatch answers 200/201 with an empty-ish body; _request parses
            # JSON or raises - treat any exception as a refusal (honest).
            tr._request("POST", url, params={})
            dispatched.append(name)
        except Exception as e:   # noqa: BLE001 - any refusal is reported per-stanza
            refused.append({"name": name, "error": str(e)})
    ok = bool(dispatched)
    role_note = {
        "master": "node role=master: counts + placement measurement",
        "member": "node role=member: counts + cluster-ack (per-indexer replica "
                  "counts are master-side only)",
        "standalone": "no cluster detected on this node (role=standalone): "
                      "counts dispatched; placement is N/A here",
        "unknown": "node role inconclusive: counts dispatched; the placement "
                   "leg defers to the cron backstop (overlay untouched until "
                   "a probe succeeds)",
    }.get(role, "")
    note = ("%s dispatched now (cron cycle is the backstop)" % role_note
            if not refused else
            "%s; %d stanza(s) refused: %s - the */5 cron cycle still runs the full pass"
            % (role_note, len(refused), ", ".join(r["name"] for r in refused)))
    return {"ok": ok, "dispatched": dispatched, "refused": refused, "note": note}


def _scalar(v):
    """Coerce a Splunk JSON field value to a scalar BEFORE parsing. Splunk can
    hand back multi-value fields as lists - the AUDIT_SPL spath double-
    extraction repeats the envelope `time` per event{} recursion, so live
    rows arrive as ["1796994642", "1796994642"] (v3.0.9 browser E2E F1: the
    list fell through float() with a swallowed TypeError and the isinstance
    str check skipped it -> every timestamp rendered "--:--"). Take the FIRST
    element; an empty list coerces to None (never a fabricated time)."""
    while isinstance(v, (list, tuple)):
        if not v:
            return None
        v = v[0]
    return v


def _parse_evt_time(row):
    """Event time -> datetime|None. Prefers the event's own epoch `time` field
    (HEC), falls back to Splunk `_time` (epoch number OR human string). Splunk
    JSON renders `_time` as "YYYY-MM-DD HH:MM:SS.mmm UTC" (space separator,
    millisecond part, " UTC" suffix) - no format matched it pre-v3.0.9, so
    index-mode timestamps all rendered "--:--" (F1). Multi-value list payloads
    are normalized to their first element first."""
    for key in ("time", "_time"):
        v = _scalar(row.get(key))
        if v is None or v == "":
            continue
        try:
            return datetime.fromtimestamp(float(v))
        except (TypeError, ValueError, OSError, OverflowError):
            pass
        if isinstance(v, str):
            try:
                return datetime.fromisoformat(v.replace("Z", "+00:00"))
            except ValueError:
                pass
            s = v[:-4] if v.endswith(" UTC") else v   # strip the Splunk suffix
            for fmt in ("%Y-%m-%dT%H:%M:%S.%f%z", "%Y-%m-%dT%H:%M:%S%z",
                        "%Y-%m-%d %H:%M:%S.%f", "%Y-%m-%d %H:%M:%S"):
                try:
                    return datetime.strptime(s, fmt)
                except ValueError:
                    continue
    return None


def _rows_to_lines(rows):
    """Index search rows (newest-first) -> lp.parse_lines-shaped events in
    ASCENDING order, so lp.group_runs/audit_tail/audit_stats/event_audit_tail
    work UNCHANGED (payload keys stay drop-in). Hostile/string payloads are
    coerced/skipped at the boundary - never a fabricated line."""
    out = []
    for r in rows:
        if not isinstance(r, dict):
            continue
        msg, lvl = r.get("message"), r.get("level")
        if not isinstance(msg, str) or not isinstance(lvl, str):
            continue
        out.append({"ts": _parse_evt_time(r), "level": lvl.upper(), "msg": msg})
    out.reverse()   # newest-first rows -> ascending for the lp parsers
    return out


def _audit_lines_with_source(session_key, local_state, local_lines):
    """(lines, source, log_state). Index primary; local log = labeled fallback
    cache when the index is unreachable. source in {index, local-cache}.
    v3.1.0 PERF FIX: the 30 s read memo gained a file-backed tier (identity =
    mgmt endpoint + home; successes AND honest errors cached) so worker churn
    cannot re-run the export search per request."""
    if INDEX_READ_ENABLED and (session_key or INDEX_MGMT_URI):
        if _AUDIT_IDX_CACHE[1] is None or time.time() - _AUDIT_IDX_CACHE[0] >= INDEX_READ_TTL:
            ident = _idx_identity()
            fc = _cache_read("audit")
            if isinstance(fc, dict) and fc.get("identity") == ident:
                rows, err = fc.get("rows"), fc.get("error")
            else:
                try:
                    rows = _idx_transport(session_key).search(AUDIT_SPL)
                    err = None
                except Exception as e:  # CountError / ImportError / transport - honest fallback
                    rows, err = None, str(e)
                _cache_write("audit", {"identity": ident, "rows": rows, "error": err})
            _AUDIT_IDX_CACHE[0] = time.time()
            _AUDIT_IDX_CACHE[1] = (rows, err)
        rows, _err = _AUDIT_IDX_CACHE[1]
        if rows is not None:
            return _rows_to_lines(rows), "index", "ok"
    return local_lines, "local-cache", local_state


def _coerce_int(v):
    if isinstance(v, bool):
        return None
    if isinstance(v, int):
        return v
    if isinstance(v, float):
        return int(v) if v == int(v) else None
    if isinstance(v, str):
        s = v.strip()
        if s in ("", "null", "None"):
            return None
        try:
            return int(s)
        except ValueError:
            return None
    return None


def _coerce_bool(v):
    if isinstance(v, bool):
        return v
    if isinstance(v, str):
        return v.strip().lower() in ("true", "1", "yes")
    if isinstance(v, (int, float)):
        return bool(v)
    return False


def _coerce_float(v):
    if isinstance(v, bool):
        return None
    if isinstance(v, (int, float)):
        return float(v)
    if isinstance(v, str):
        s = v.strip()
        if s in ("", "null", "None"):
            return None
        try:
            return float(s)
        except ValueError:
            return None
    return None


def _guid_from_name(name):
    """GUID suffix is derivable from the bucket dir name (A emits no guid field
    for snapshot_bucket). Returns '' when the name carries no GUID (legacy)."""
    m = lp.GUID_DIR_RE.search(name or "")
    return name[m.start() + 1:] if m else ""


def _name_from_message(msg):
    """A's snapshot_bucket message is 'bucket state: <name> index=...'. The
    event 'bucket' key can be shadowed by the empty standard bucket field, so
    the message is the robust name source (never fabricated)."""
    m = re.search(r"bucket state: (\S+)", msg or "")
    return m.group(1) if m else ""


def _norm_bucket_record(r):
    """One snapshot row -> normalized per-bucket record, mapped to A's ACTUAL
    emitted fields (bin/bucket-roller snapshot_emit, sourcetype
    bucket_roller:snapshot, action snapshot_bucket):
      bucket(name), bucket_index/index(data index), state, migrated(0/1),
      event_count, size_on_disk_mb (MB - NOT invented bytes), earliest/latest
      (present only when dbinspect-enriched), run_id.
    guid/subdir are NOT emitted by A: guid is derived from the name's GUID
    suffix when present (else None); subdir stays None (not derivable from the
    name - never fabricated). old_name/new_name exist only on snapshot_rename
    pairs (None for inventory rows). Missing numbers stay None (unavailable != 0).
    """
    name = r.get("bucket") if isinstance(r.get("bucket"), str) and r.get("bucket") else ""
    if not name:
        name = _name_from_message(r.get("message"))
    idx = r.get("bucket_index") if isinstance(r.get("bucket_index"), str) and r.get("bucket_index") else r.get("index")
    idx = idx if isinstance(idx, str) else ""
    guid = r.get("guid") if isinstance(r.get("guid"), str) and r.get("guid") else ""
    if not guid:
        guid = _guid_from_name(name)
    return {
        "index": idx,
        "bucket": name,
        "guid": guid or None,
        "state": r.get("state") if isinstance(r.get("state"), str) else "",
        "subdir": None,                       # A emits no subdir; not derivable
        "size_on_disk_mb": _coerce_float(r.get("size_on_disk_mb")),
        "event_count": _coerce_int(r.get("event_count")),
        "earliest": _coerce_int(r.get("earliest")),
        "latest": _coerce_int(r.get("latest")),
        "migrated": _coerce_bool(r.get("migrated")),
        "run_id": r.get("run_id") if isinstance(r.get("run_id"), str) else "",
        "old_name": r.get("old_name") if isinstance(r.get("old_name"), str) else None,
        "new_name": r.get("new_name") if isinstance(r.get("new_name"), str) else None,
    }


def _dedup_snapshot(rows):
    """Newest-first rows -> one record per (index, bucket), newest wins."""
    seen, out = set(), []
    for r in rows:
        if not isinstance(r, dict):
            continue
        rec = _norm_bucket_record(r)
        key = (rec["index"], rec["bucket"])
        if not rec["bucket"] or key in seen:
            continue
        seen.add(key)
        out.append(rec)
    return out


def _bucket_state_with_source(session_key, home):
    """(bucket_state_records, source). Snapshot INDEX primary; filesystem
    detail = labeled fallback when the index is unreachable. v3.1.0 PERF FIX:
    file-backed read memo (identity = mgmt endpoint + home) + the fallback's
    new 30 s memo (_fs_bucket_detail_cached) - the fallback walk used to run
    on EVERY request while the index was down."""
    if INDEX_READ_ENABLED and (session_key or INDEX_MGMT_URI):
        if _SNAP_IDX_CACHE[1] is None or time.time() - _SNAP_IDX_CACHE[0] >= INDEX_READ_TTL:
            ident = _idx_identity()
            fc = _cache_read("snapshot")
            if isinstance(fc, dict) and fc.get("identity") == ident:
                recs, err = fc.get("records"), fc.get("error")
            else:
                try:
                    rows = _idx_transport(session_key).search(SNAPSHOT_SPL)
                    recs, err = _dedup_snapshot(rows), None
                except Exception as e:
                    recs, err = None, str(e)
                _cache_write("snapshot", {"identity": ident, "records": recs, "error": err})
            _SNAP_IDX_CACHE[0] = time.time()
            _SNAP_IDX_CACHE[1] = (recs, err)
        recs, _err = _SNAP_IDX_CACHE[1]
        if recs is not None:
            return recs, "index"
    return _fs_bucket_detail_cached(home), "local-cache"


def _mv(v):
    """Multi-value field normalizer: the transport hands MV fields back as
    lists (v3.0.9 F1 lesson); a FLAT _raw shape can hand a comma string.
    Anything else -> None (never a fabricated list)."""
    if isinstance(v, (list, tuple)):
        return [str(x) for x in v if str(x).strip()]
    if isinstance(v, str) and v.strip():
        return [p.strip() for p in v.split(",") if p.strip()]
    return None


def _verify_records_with_source(session_key):
    """(records, source, error) - §6 Proofs data.

    Joins the §3.1 verify_target REGISTRY (audit index: bucket_old, index,
    run_id, pre_count, range) with the LATEST verify_placement / verify_count
    / verify_verdict records per bucket_new (snapshot index). One row per
    registered bucket - the Proofs table and the Management Record sections
    3-6 read exactly these.

    HONESTY: index-only by construction (the filesystem can never prove
    replication or post-replication counts). Unreachable index -> ([],
    "unavailable", error): the UI renders an honest empty state, NEVER a
    fabricated proof. `via` is evidence-based, never guessed: a record with
    an event_key came from the CLI pass (br_verify --event-key-prefix=<run>);
    stanza-collected records carry no key -> "scheduled". The UI's explicit
    "Run verification now" dispatches the SAME stanzas, so its records also
    read "scheduled" - the dispatch itself is audited separately (verify_now
    response + the */5 cron backstop note). Labelled deviation from the
    mockup's "scheduled/ui" wording: a stanza cannot self-report its trigger.
    """
    if not INDEX_READ_ENABLED or not (session_key or INDEX_MGMT_URI):
        return [], "unavailable", "index read disabled"
    if _VERIFY_IDX_CACHE[1] is None or time.time() - _VERIFY_IDX_CACHE[0] >= INDEX_READ_TTL:
        ident = _idx_identity()
        fc = _cache_read("verify")
        if isinstance(fc, dict) and fc.get("identity") == ident:
            res = (fc.get("records"), fc.get("error"))
        else:
            try:
                tr = _idx_transport(session_key)
                reg_rows = tr.search(_VERIFY_REGISTRY_SPL)
                ver_rows = tr.search(_VERIFY_SPL)
                res = (_join_verify(reg_rows, ver_rows), None)
            except Exception as e:   # noqa: BLE001 - any failure is an honest empty
                res = (None, str(e))
            _cache_write("verify", {"identity": ident, "records": res[0], "error": res[1]})
        _VERIFY_IDX_CACHE[0] = time.time()
        _VERIFY_IDX_CACHE[1] = res
    recs, err = _VERIFY_IDX_CACHE[1]
    if recs is not None:
        return recs, "index", None
    return [], "unavailable", err


def _join_verify(reg_rows, ver_rows):
    """Registry + verify-record rows -> one proof record per bucket_new.
    Rows arrive newest-first; first seen per key wins (latest record)."""
    reg = {}
    for r in reg_rows or []:
        if not isinstance(r, dict):
            continue
        bn = _scalar(r.get("bucket_new"))
        if not bn:
            continue
        reg[str(bn)] = {
            "bucket_old": _scalar(r.get("bucket_old")),
            "index": _scalar(r.get("index")),
            "run_id": _scalar(r.get("run_id")),
            "guid": (_scalar(r.get("guid")) or "").upper() or None,
            "pre_count": _coerce_int(r.get("pre_count")),
            "earliest": _coerce_int(r.get("earliest")),
            "latest": _coerce_int(r.get("latest")),
        }
    latest = {}   # bucket_new -> {"placement": row, "count": row, "verdict": row}
    for r in ver_rows or []:
        if not isinstance(r, dict):
            continue
        bn = _scalar(r.get("bucket_new"))
        st = str(_scalar(r.get("sourcetype")) or "")
        if not bn or not st:
            continue
        slot_kind = st.rsplit(":", 1)[-1]
        # sourcetype tail is verify_placement|verify_count|verify_verdict (§3.2c)
        kind = slot_kind[len("verify_"):] if slot_kind.startswith("verify_") else slot_kind
        if kind not in ("placement", "count", "verdict"):
            continue
        slot = latest.setdefault(str(bn), {})
        if kind not in slot:      # newest-first: first seen wins
            slot[kind] = r

    out = []
    for bn in sorted(set(reg) | set(latest)):
        g = reg.get(bn, {})
        slot = latest.get(bn, {})
        pl, ct, vd = slot.get("placement"), slot.get("count"), slot.get("verdict")

        def _pick(row, key):
            return _scalar(row.get(key)) if row else None

        pre = _coerce_int(_pick(vd, "pre"))
        if pre is None:
            pre = g.get("pre_count")          # registry PRE (measured pre-restart)
        post = _coerce_int(_pick(vd, "post"))
        if post is None:
            post = _coerce_int(_pick(ct, "post_count"))
        delta = _coerce_int(_pick(vd, "delta"))
        if delta is None and pre is not None and post is not None:
            delta = post - pre
        verdict = _pick(vd, "verdict")
        if verdict not in ("match", "mismatch", "pending"):
            # no verdict record yet -> honestly pending (never fabricated)
            verdict = "pending" if (pl or ct) else None
        verified_at = None
        for row in (vd, ct, pl):
            if row:
                verified_at = _parse_evt_time(row)
                break
        event_key = _pick(pl, "event_key") or _pick(ct, "event_key") or _pick(vd, "event_key")
        # v3.1.0 placement leg: member-mode records carry the cluster-ack
        # proof (cluster_ack true/false + search_state/status) with
        # indexers_count=NULL (per-indexer replica counts are master-side
        # only). Pass them through UNCHANGED - the Proofs screen renders the
        # ack honestly instead of an endless placement-pending state. Master-
        # mode records have no cluster_ack field -> None (not a false ack).
        ack_raw = _pick(pl, "cluster_ack")
        cluster_ack = None if ack_raw is None else str(ack_raw).lower() in ("true", "1", "yes")
        out.append({
            "bucket_old": g.get("bucket_old"),
            "bucket_new": bn,
            # v3.1.2 rec_index: `collect` renames a result field named `index`
            # to `orig_index` on metadata collision, so stanza-collected
            # records carry their own index as rec_index (verbatim) while the
            # bare `index` field reads as the DESTINATION index metadata -
            # rec_index is therefore the reliable per-record fallback, ahead
            # of the bare index (envelope records carry event{}.index via
            # ev_index; they have no rec_index). Registry remains first.
            "index": (g.get("index")
                      or _pick(pl, "rec_index") or _pick(ct, "rec_index") or _pick(vd, "rec_index")
                      or _pick(pl, "index") or _pick(ct, "index") or _pick(vd, "index")),
            "run_id": g.get("run_id") or _pick(pl, "run_id") or _pick(ct, "run_id") or _pick(vd, "run_id"),
            "guid": g.get("guid"),
            "pre": pre,
            "post": post,
            "delta": delta,
            "verdict": verdict,
            "indexers_count": _coerce_int(_pick(pl, "indexers_count")),
            "threshold": _coerce_int(_pick(pl, "threshold")) or 2,
            "ok": (lambda v: None if v is None else str(v).lower() in ("true", "1", "yes"))(_pick(pl, "ok")),
            # peers_found is MULTI-VALUE: _scalar() would unwrap it to the
            # first peer (v3.0.9 F1 lesson runs the OTHER way here) - read the
            # raw field and normalize list/str/None explicitly.
            "peers_found": _mv(pl.get("peers_found")) if pl else None,
            # v3.2.1 note precedence: VERDICT leg first. On member nodes the
            # ack-mode placement note ("cluster master acknowledged bucket; ...")
            # is ALWAYS present, so ack-first masked the verdict leg's honesty
            # notes (br_verify LEGACY_SCOPE_NOTE / mismatch alarms): legacy pills
            # stayed dead and _run_verify_summary saw only ack text. Match rows
            # carry vd.note="" (falsy) -> falls through to ct/pl, ack context
            # still shows; rows without a verdict record fall back as before.
            "note": _pick(vd, "note") or _pick(ct, "note") or _pick(pl, "note"),
            # member-mode placement fields (None on master-mode records -
            # the UI branches on cluster_ack != null, never on a guess)
            "cluster_ack": cluster_ack,
            "search_state": _pick(pl, "search_state"),
            "status": _pick(pl, "status"),
            "verified_at": verified_at.timestamp() if verified_at else None,
            "via": "cli" if event_key else ("scheduled" if (pl or ct or vd) else None),
        })
    return out


def _run_verify_summary(recs):
    """v3.1.3 RUN-HISTORY EVENT BACKFILL (owner: "counts are never available?").

    The CLI's run_end event_audit token is captured BEFORE replication
    settles, so a REAL run's POST count is legitimately unknown at run end -
    and nothing ever backfilled it. The §3.1 verify registry + the scheduled
    verification stanzas DO settle later (per-bucket verify_verdict/
    verify_count records). This joins the already-joined proof records
    (_join_verify output: registry run_id/bucket_new + latest verdict rows)
    into a per-run honest summary:

      registered      - verify_target rows carrying this run_id
      measured        - buckets with an HONEST per-dir verdict (match or
                        genuine mismatch) that are NOT legacy-scope
      delta_sum       - sum of deltas over measured buckets ONLY (None when
                        no measured bucket carries a delta - never 0-invented)
      mismatched      - measured buckets whose verdict is mismatch
      legacy_pending  - buckets whose note marks the superseded legacy scope
                        (br_verify LEGACY_SCOPE_NOTE): counted, NEVER summed
                        (the co-range pre vs per-dir post delta is a scope
                        artifact, not data loss)
      not_measured    - registered buckets without a verdict yet

    Honesty contract: a legacy-scope or never-measured bucket NEVER
    contributes a number; a run whose buckets are ALL legacy-scope/
    never-measured reads "unavailable" in the UI, never a fabricated 0.
    Pure function over the proof records (harness-testable)."""
    out = {}
    for r in recs or []:
        if not isinstance(r, dict):
            continue
        rid = r.get("run_id")
        if not rid:
            continue
        s = out.setdefault(str(rid), {
            "registered": 0, "measured": 0, "delta_sum": None,
            "mismatched": 0, "legacy_pending": 0, "not_measured": 0})
        s["registered"] += 1
        verdict = r.get("verdict")
        note = str(r.get("note") or "")
        legacy = "superseded scope" in note.lower()   # br_verify LEGACY_SCOPE_NOTE
        delta = _coerce_int(r.get("delta"))
        if verdict in ("match", "mismatch") and not legacy:
            s["measured"] += 1
            if verdict == "mismatch":
                s["mismatched"] += 1
            if delta is not None:
                s["delta_sum"] = (s["delta_sum"] or 0) + delta
        elif legacy:
            s["legacy_pending"] += 1        # counted, never summed (fix-3 rule)
        else:
            s["not_measured"] += 1          # pending-without-legacy / no verdict
    return out


def _lifecycle(session_key=None):
    """§6A restart lifecycle visibility. Returns:
      {"transitions": [state-file lines, oldest-first],
       "anchors":     [index restart-anchor records, oldest-first],
       "current":     {state, ts, detail, run_id} | None,
       "in_flight":   bool (labelled heuristic: non-terminal state, no later
                      complete for the run_id, transition < 2 h old),
       "downtime":    {begin_ts, end_ts|None, seconds|None} | None
                      (restart_begin -> recovery_observed band, §6A.3),
       "source":      "state-file" | "index-records" | "none"}
    The state file is PRIMARY (CLI-written, fixed shape); the index anchors
    corroborate and REBUILD the stepper when the file is gone (§6A.2)."""
    transitions = []
    try:
        with open(LIFECYCLE_FILE, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    t = json.loads(line)
                except ValueError:
                    continue          # malformed line: skipped, never guessed
                if not isinstance(t, dict) or t.get("state") not in _LIFECYCLE_ORDER:
                    continue
                try:
                    ts = float(t.get("ts"))
                except (TypeError, ValueError):
                    continue
                transitions.append({"ts": ts, "run_id": str(t.get("run_id") or ""),
                                    "state": str(t["state"]),
                                    "detail": str(t.get("detail") or "")})
    except OSError:
        pass                          # no state file yet: honest empty

    anchors, a_err = _lifecycle_anchors(session_key)
    if transitions:
        source = "state-file"
    elif anchors:
        source = "index-records"      # §6A.2 rebuild-after-wipe path
    else:
        source = "none"

    # current state: last non-empty source, newest first
    seq = transitions if transitions else [
        {"ts": a["ts"], "run_id": a["run_id"],
         "state": _ANCHOR_STATE.get(a["action"], ""), "detail": a["message"]}
        for a in anchors if a.get("action") in _ANCHOR_STATE]
    current = None
    if seq:
        last = max(seq, key=lambda t: t["ts"])
        current = {"state": last["state"], "ts": last["ts"],
                   "detail": last.get("detail", ""), "run_id": last.get("run_id", "")}

    in_flight = False
    if current and current["state"] not in _LIFECYCLE_TERMINAL:
        age = time.time() - current["ts"]
        completed_after = any(
            t["state"] in _LIFECYCLE_TERMINAL and t.get("run_id") == current.get("run_id")
            and t["ts"] >= current["ts"] for t in transitions)
        in_flight = age <= LIFECYCLE_INFLIGHT_S and not completed_after

    # downtime band (§6A.3): restart_begin -> the NEXT recovery_observed.
    downtime = None
    band_src = [(t["ts"], t["state"]) for t in transitions] if transitions else \
               [(a["ts"], _ANCHOR_STATE.get(a["action"], "")) for a in anchors]
    band_src.sort(key=lambda x: x[0])
    begin = None
    for ts, st in band_src:
        if st == "restarting" and begin is None:
            begin = ts
        elif st == "recovering" and begin is not None:
            downtime = {"begin_ts": begin, "end_ts": ts, "seconds": max(0, ts - begin)}
            begin = None
    if begin is not None:
        downtime = {"begin_ts": begin, "end_ts": None, "seconds": None}  # open band

    return {"transitions": transitions, "anchors": anchors or [],
            "current": current, "in_flight": in_flight,
            "downtime": downtime, "source": source,
            "anchors_error": a_err}


# anchor action -> lifecycle state (the §6A.2 vocabulary, §6A.7 stepper)
_ANCHOR_STATE = {"restart_begin": "restarting", "recovery_observed": "recovering",
                 "drain_complete": "verifying", "verify_cycle": "verifying"}


def _lifecycle_anchors(session_key=None):
    """(anchors, error) - §6A.2 restart-anchor records from the audit index.
    INDEX-ONLY (the local log fallback is the CLI's own log - it carries the
    same lines via log(); reading them back through the index keeps ONE
    source of truth). Unreachable -> ([], error): honest empty."""
    if not INDEX_READ_ENABLED or not (session_key or INDEX_MGMT_URI):
        return [], "index read disabled"
    if _LIFECYCLE_IDX_CACHE[1] is None or time.time() - _LIFECYCLE_IDX_CACHE[0] >= INDEX_READ_TTL:
        ident = _idx_identity()
        fc = _cache_read("lifecycle")
        if isinstance(fc, dict) and fc.get("identity") == ident:
            res = (fc.get("anchors"), fc.get("error"))
        else:
            try:
                rows = _idx_transport(session_key).search(_LIFECYCLE_SPL)
                res = (_norm_anchors(rows), None)
            except Exception as e:   # noqa: BLE001
                res = (None, str(e))
            _cache_write("lifecycle", {"identity": ident, "anchors": res[0], "error": res[1]})
        _LIFECYCLE_IDX_CACHE[0] = time.time()
        _LIFECYCLE_IDX_CACHE[1] = res
    anchors, err = _LIFECYCLE_IDX_CACHE[1]
    return (anchors if anchors is not None else []), err


def _norm_anchors(rows):
    out = []
    for r in rows or []:
        if not isinstance(r, dict):
            continue
        action = _scalar(r.get("action"))
        if action not in _LIFECYCLE_ANCHORS:
            continue
        ts = _parse_evt_time(r)
        out.append({"ts": ts.timestamp() if ts else None,
                    "run_id": str(_scalar(r.get("run_id")) or ""),
                    "action": action,
                    "message": str(_scalar(r.get("message")) or "")})
    out = [a for a in out if a["ts"] is not None]
    out.sort(key=lambda a: a["ts"])
    return out


def _fs_bucket_detail(home):
    """Per-bucket filesystem inventory (fallback + publish source): name/guid/
    state/size/earliest/latest/migrated/subdir for every db_/rb_/tb_/hot_v1_
    bucket dir in db/ + colddb/ of every candidate index."""
    import br_eventcount as ec
    out = []
    dbroot = os.path.join(home, "var", "lib", "splunk")
    try:
        idxs = sorted(os.listdir(dbroot))
    except OSError:
        return out
    for idx in idxs:
        if not lp.is_candidate_index(idx):
            continue
        for sub in ("db", "colddb"):
            d = os.path.join(dbroot, idx, sub)
            try:
                names = sorted(os.listdir(d))
            except OSError:
                continue
            for name in names:
                p = os.path.join(d, name)
                if not os.path.isdir(p):
                    continue
                migrated = bool(lp.GUID_DIR_RE.search(name))
                rng = ec._range_of_dir(name) if ec.BUCKET_DIR_RE.match(name) else None
                if name.startswith("hot_v1_"):
                    state = "hot"
                elif sub == "colddb":
                    state = "cold"
                elif name.startswith("rb_"):
                    state = "replicated"
                elif name.startswith("tb_"):
                    state = "thawed"
                else:
                    state = "warm"
                guid = ""
                gm = lp.GUID_DIR_RE.search(name)
                if gm:
                    guid = name[gm.start() + 1:]
                out.append({"index": idx, "bucket": name, "guid": guid or None,
                            "state": state, "subdir": sub,
                            "size_on_disk_mb": round(lp._dir_bytes(p) / 1e6, 6),
                            "event_count": None,
                            "earliest": rng[0] if rng else None,
                            "latest": rng[1] if rng else None,
                            "migrated": migrated, "run_id": "",
                            "old_name": None, "new_name": None})
    return out


def publish_snapshot(session_key, run_id=None, user=None):
    """Deliver the CURRENT per-bucket inventory into bucket_roller_snapshot via
    the operator session (oneshot input REST). This is the write side that makes
    the snapshot index real WITHOUT a bin/ change; the CLI also emits snapshots
    at run time (see docs/index-persistence-integration.md). Best-effort enrich
    of event_count/state from dbinspect. Returns {ok, delivered, error}."""
    import br_eventcount as ec
    home = _splunk_home()
    records = _fs_bucket_detail(home)
    # enrich event_count + Splunk-side state from dbinspect (bounded to candidates)
    try:
        tr = _idx_transport(session_key)
        by_idx = {}
        for rec in records:
            by_idx.setdefault(rec["index"], []).append(rec)
        for idx, recs in by_idx.items():
            try:
                rows = tr.search("| dbinspect index=%s" % idx)
            except Exception:
                continue
            by_path = {}
            for row in rows:
                if isinstance(row, dict) and isinstance(row.get("path"), str):
                    by_path[os.path.basename(row["path"])] = row
            for rec in recs:
                row = by_path.get(rec["bucket"])
                if row:
                    rec["event_count"] = _coerce_int(row.get("eventCount"))
                    rec["size_on_disk_mb"] = _coerce_float(row.get("sizeOnDiskMB"))
                    rec["earliest"] = _coerce_int(row.get("startEpoch"))
                    rec["latest"] = _coerce_int(row.get("endEpoch"))
                    if isinstance(row.get("state"), str):
                        rec["state"] = row["state"]
    except Exception:
        pass  # enrichment is best-effort; FS inventory still delivers
    if not records:
        return {"ok": True, "delivered": 0, "error": None}
    now = int(time.time())
    host = os.environ.get("HOSTNAME", "localhost")
    lines = []
    for rec in records:
        # Emit A's snapshot_bucket schema (bin/bucket-roller snapshot_emit) so
        # the read side is uniform whether the CLI or this action wrote it.
        mig = 1 if rec["migrated"] else 0
        msg = "bucket state: %s index=%s state=%s migrated=%d" % (
            rec["bucket"], rec["index"], rec["state"], mig)
        inner = {"run_id": run_id or "", "level": "INFO", "action": "snapshot_bucket",
                 "index": rec["index"], "bucket": rec["bucket"],
                 "bucket_index": rec["index"], "guid": "", "state": rec["state"],
                 "migrated": mig, "requested_via": "app", "published_by": user or ""}
        if rec.get("event_count") is not None:
            inner["event_count"] = rec["event_count"]; msg += " events=%s" % rec["event_count"]
        if rec.get("size_on_disk_mb") is not None:
            inner["size_on_disk_mb"] = rec["size_on_disk_mb"]; msg += " size_on_disk_mb=%s" % rec["size_on_disk_mb"]
        if rec.get("earliest") is not None:
            inner["earliest"] = rec["earliest"]; msg += " earliest=%s" % rec["earliest"]
        if rec.get("latest") is not None:
            inner["latest"] = rec["latest"]; msg += " latest=%s" % rec["latest"]
        inner["message"] = msg
        lines.append(json.dumps({"time": now, "host": host, "index": SNAPSHOT_INDEX,
                                 "source": "bucket-roller", "sourcetype": SNAPSHOT_SOURCETYPE,
                                 "event": inner}))
    tmp = None
    try:
        import tempfile
        fd, tmp = tempfile.mkstemp(prefix="br_snapshot_", suffix=".ndjson")
        with os.fdopen(fd, "w") as fh:
            fh.write("\n".join(lines) + "\n")
        tr = _idx_transport(session_key)
        tr._request("POST", tr.mgmt + "/services/data/inputs/oneshot",
                    {"name": tmp, "index": SNAPSHOT_INDEX,
                     "sourcetype": SNAPSHOT_SOURCETYPE, "output_mode": "json"})
        return {"ok": True, "delivered": len(records), "error": None}
    except Exception as e:
        return {"ok": False, "delivered": 0, "error": str(e)}
    finally:
        if tmp:
            try:
                os.remove(tmp)
            except OSError:
                pass


def build_payload(session_key=None):
    state, local_lines = _read_log()
    home = _splunk_home()
    scan = _scan(home)
    # v3.0.0 candidate honesty (user screenshot: 20+ "0 legacy · clean" rows):
    # an index is a CANDIDATE only when it actually holds legacy buckets
    # (db/ with non-GUID dirs), so "indexes" stays candidate-only. The full
    # scan ships as "buckets" for the progress totals AND - v3.1.0 -
    # as the migration screen's row source: test mode must be launchable on
    # a 0-legacy scratch index (its purpose is seeding fixtures into one),
    # so every scanned index renders a selectable row with an honest count.
    # Existing consumers of either field see byte-identical semantics.
    cands = [r for r in scan if r["legacy_db"] + r["legacy_colddb"] > 0]
    # v3.0.6: audit/runs/event_audit come from the bucket_roller INDEX when
    # reachable (operator session); the local log is a labeled fallback cache.
    lines, audit_src, log_state = _audit_lines_with_source(session_key, state, local_lines)
    # v3.0.6: per-bucket inventory from the bucket_roller_snapshot INDEX; the
    # filesystem detail is the labeled fallback. (buckets/indexes aggregates
    # stay the live FS scan - var/lib/splunk is index data, NOT app state, so it
    # survives an app-dir bundle overwrite too.)
    bucket_state, bs_src = _bucket_state_with_source(session_key, home)
    # v3.1.0 §6/§6A additive keys (existing keys above are UNCHANGED):
    # verification proofs (Proofs screen + Management Record sections 3-6) and
    # the restart lifecycle (stepper / catch-up / downtime band).
    verify_recs, verify_src, verify_err = _verify_records_with_source(session_key)
    lifecycle = _lifecycle(session_key)
    return {
        "generated": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "version": _version(),
        "log": {"state": log_state, "lines": len(lines)},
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
        # ---- v3.0.6 additive keys (existing keys above are UNCHANGED) ----
        "bucket_state": bucket_state,
        "read_source": audit_src,
        "sources": {"audit_stream": audit_src, "runs": audit_src,
                    "event_audit": audit_src, "bucket_state": bs_src},
        # ---- v3.1.0 §6/§6A additive keys ----
        # v3.1.0 placement leg: node_role (master|member|standalone|unknown) via
        # the shared guard lib - the Proofs screen renders "no cluster detected -
        # placement N/A" only when the role is KNOWN standalone (never a guess).
        # DEFECT Q: the operator session key rides into the probe env (only
        # the ROLE string reaches this payload - the key never does).
        "verify": {"records": verify_recs, "source": verify_src,
                   "error": verify_err,
                   "node_role": _node_role(session_key=session_key)["role"]},
        # v3.1.3 run-history backfill (additive): per-run honest verification
        # summary over the verify registry + settled verdict records. The UI's
        # history EVENTS column renders it when a run has >=1 honest per-dir
        # verdict (BACKFILLED marker); all-legacy/never-measured runs stay
        # "unavailable" - the run_end token alone can never prove POST counts.
        "run_verify": _run_verify_summary(verify_recs),
        "lifecycle": lifecycle,
        # v3.1.0 delivery-gap fix (additive): stuck-spool visibility - the
        # Setup screen names the count + the restart-free recovery when > 0.
        "spool": _spool_pending(),
    }


class BrApiHandler(BaseRestHandler):
    def handle_GET(self):
        payload = build_payload(session_key=getattr(self, "sessionKey", None))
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
            elif action == "publish_snapshot":
                # v3.0.6: deliver the current per-bucket inventory into the
                # bucket_roller_snapshot INDEX via the operator session. Writes
                # app audit data only (non-destructive to user indexes/buckets),
                # so any authenticated session suffices - no admin gate.
                rid = body.get("run_id")
                if rid is not None and not isinstance(rid, str):
                    self._reply(400, {"ok": False, "error": "run_id must be a string"})
                    return
                key = getattr(self, "sessionKey", None)
                if not key:
                    self._reply(401, {"ok": False, "error":
                                      "operator session unavailable - cannot publish to the index"})
                    return
                res = publish_snapshot(key, run_id=rid, user=user)
                if res.get("ok"):
                    invalidate_scan_cache()
                self._reply(200 if res.get("ok") else 500, res)
            elif action == "verify_now":
                # v3.1.0 §3.5 "Run verification now": dispatch the verification
                # stanzas immediately (instead of waiting for the */5 cron).
                # v3.1.0 placement leg: role-aware - counts always, the
                # placement leg follows the node role (master measurement /
                # member cluster-ack / standalone N-A).
                # READ-ONLY scans + app-audit writes only - non-destructive, so
                # any authenticated session suffices (same class as count/
                # publish_snapshot). HONEST per-stanza state: refusals defer to
                # the cron backstop, they never lose the pass.
                key = getattr(self, "sessionKey", None)
                if not key:
                    self._reply(401, {"ok": False, "error":
                                      "operator session unavailable - cannot dispatch the verification schedules"})
                    return
                res = verify_dispatch(key)
                if res.get("ok"):
                    invalidate_scan_cache()  # §6.9: the next poll reads FRESH verify records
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
                                             force), 300,
                               env=queue_env(getattr(self, "sessionKey", None)))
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
