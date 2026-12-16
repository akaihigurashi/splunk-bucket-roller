#!/usr/bin/env python3
"""Bucket Roller event-count audit module (v3.0.4 integration candidate).

AUDIT REQUIREMENT (user, verbatim): "for auditing a requirement is to have a
count of the event pre migration (legacy buckets) and after migration (prove
all legacy events are clustered)". The caller runs count_events() PRE and POST
with the SAME bucket time-ranges; reconcile() turns the two results into the
per-index audit record {events_before, events_after, delta, verdict}.

FIXED INTERFACE CONTRACT (integration depends on it):
    count_events(splunk_home, index, ranges, auth=None, method="tstats", ...)
    input : splunk home (str) + index name (str) + bucket time-ranges
            [{"earliest": <epoch>, "latest": <epoch>}, ...] + auth means
            (None | {"session_key": ...} | {"username":..., "password":...}).
            Bucket dir names are db_<latest>_<earliest>_<localid>[_<guid>]
            (Splunk convention - LIVE-verified on 9.2.1: os/db carries
            db_1636689087_1375048138_2, i.e. latest FIRST). The PRE legacy
            range list comes from the existing scan; legacy_ranges() mirrors
            the CLI predicate for callers that want it from the filesystem.
    output: {"ok": bool, "method": str, "index": str, "total": int|None,
             "per_bucket": [{"earliest": int, "latest": int, "count": int|None}],
             "error": str|None}          (+ additive "elapsed_ms": int)
    UNAVAILABLE != 0: any failure yields ok=False, method="unavailable",
    total=None and the honest error. A transport/validation failure gives
    per_bucket=[]; a per-bucket DATA error (garbage/missing count) keeps the
    good buckets and sets the failed one's count=None. Counts are NEVER invented.

COUNTING METHODS - both LIVE-probed on the lab (akasplunk 9.2.1, index os,
53 bucket dirs, 2026-12-11; probe transcripts /tmp/opencode/ec-probe1.out):
  * "tstats" (default): one `| tstats count where index=X earliest=E latest=L`
    search job per range. Measured: 53 jobs in 66.3 s total; min 522 ms,
    median 959 ms, max 6997 ms per job (create+poll+results). Semantics:
    SEARCHABLE events whose _time falls in [earliest, latest) - the range is
    evaluated against the WHOLE index, so with OVERLAPPING bucket ranges (the
    lab os index has them: db_1636689087_1375048138_2 spans 2013..2021) the
    sum over ranges DOUBLE-COUNTS shared events (live: tstats sum 719,369,293
    vs 344,606,655 physical events). That is fine for the PRE/POST delta audit
    (identical ranges both sides) but "total" is a sum-over-ranges, not the
    index event count. Time boundaries match bucket semantics: earliest
    inclusive, latest exclusive.
  * "dbinspect": ONE `| dbinspect index=X` job (live: 524 ms for 53 buckets).
    9.2.1 output HAS a per-bucket eventCount field (NOT "numEvents" - fields
    live-probed: bucketId, startEpoch, endEpoch, eventCount, guId, state, ...).
    Physical per-bucket counts: sum(eventCount) == /services/data/indexes/os
    totalEventCount EXACTLY (344,606,655 == 344,606,655, live). Rows are matched
    to the requested ranges by (startEpoch, endEpoch); a range with no row is
    NOT registered -> count None + ok=False (never a fabricated 0).
    Use this method for exact per-bucket physics; use tstats for searchable
    semantics. Both are proven; the audit record stores which was used.
    ZERO-WIDTH RANGE CAVEAT (live-proved): degenerate buckets db_X_X_<id>
    hold events AT epoch X (dbinspect eventCount 1/12), but tstats
    earliest=X latest=X is the empty range [X,X) -> 0. latest is EXCLUSIVE.
    The PRE/POST delta is still valid (same ranges both sides); for exact
    absolute counts on such ranges use method="dbinspect".

AUTH PATHS (live-probed; no stored credentials anywhere):
  * auth=None: local management REST on 127.0.0.1:8089 needs NO auth for local
    requests - the CLI's existing, lab-verified pattern (bucket-roller
    test_mode_indexed_count, v2.6.0; re-probed: unauth search jobs succeeded).
    This is the CLI/worker path.
  * auth={"session_key": ...}: Authorization: Splunk <key> header. br_api's
    handler context ALREADY has self.sessionKey (dispatcher-provided; the
    v3.0.0 _roles() current-context read is lab-proved on 9.2.1) - the browser-UI
    path runs read-only searches server-side with the OPERATOR'S session, no
    stored creds. Token-charset validated before it touches a header.
  * auth={"username","password"}: explicit basic auth (caller-supplied, never
    persisted) - escape hatch for remote/CI use.
  * Browser fallback (design, live-probed): same-origin
    /en-US/splunkd/__raw/services/search/jobs with the Splunk Web session
    cookie + X-Splunk-Form-Key (data.js csrfHeaders pattern). Only needed if
    server-side auth is unavailable; see docs/eventcount-integration.md.

CLUSTER-PROOF SEMANTICS (honest labels - this is an audit artifact):
    cluster_ready() combines (a) filesystem evidence: GUID-suffixed dir per
    migrated range, (b) registration evidence: dbinspect row per range
    (bucketId + path + state; the path basename proves the RENAMED dir is the
    registered bucket - the guId field alone does NOT, see cluster_ready),
    (c) searchability: the POST count succeeded.
    That is REPLICATION-READY proof. Actual peer receipt needs cluster-manager
    API access and is labelled "not verifiable from this member" - always.

TRANSPORT: stdlib urllib against the local management REST (https, self-signed
cert accepted exactly like the CLI's curl -k). One retry on transport failure
(the lab Splunk may be mid-restart by another operator); HTTP 401/403 fail
fast and honestly. Python 3.7-compatible (Splunk 9.2's bundled python3).

TESTABILITY: every network-touching function accepts a duck-typed transport
(.search(spl) -> [row dicts], .get_json(path, params=None) -> dict). The
harness (tests/test-eventcount.sh) stubs it with fixture/hostile payloads -
string-typed counts are COERCED at the boundary (this codebase's history of
string-payload bugs), garbage becomes an explicit error, never a 0.
"""
import argparse
import base64
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
# NOTE: `ssl` is imported LAZILY inside RestTransport (not at module top):
# Splunk's bundled python3.7 cannot import ssl unless launched via
# `splunk cmd python3` (which sets LD_LIBRARY_PATH to Splunk's openssl) -
# live-proved on 9.2.1 (bare bin/python3 -> ImportError libssl.so.1.0.0).
# Keeping ssl out of the top level lets the PURE paths (coercion, ranges,
# reconcile, filesystem evidence) and `reconcile` CLI run under ANY python,
# while the REST transport is invoked via `splunk cmd python3` (integration).

HERE = os.path.dirname(os.path.abspath(__file__))

INDEX_NAME_RE = re.compile(r"^[A-Za-z0-9_.\-]+$")   # parity: br_api.INDEX_NAME_RE
SESSION_KEY_RE = re.compile(r"^[\x21-\x7E]+$")  # printable ASCII, no space/CTL:
# blocks CRLF header injection but accepts real Splunk tokens (live-proved
# 9.2.1 admin sessionKey carries '^' and '_', so an alnum-only rule rejects
# valid keys). The threat is control chars/whitespace, not specific symbols.
# Parity with the CLI is_legacy_bucket()/br_logparse GUID_DIR_RE: bucket dirs
# are (db|rb|tb)_<latest>_<earliest>_<localid>[_<uuid>]; legacy = NO uuid tail.
BUCKET_DIR_RE = re.compile(r"^(db|rb|tb)_(\d+)_(\d+)_(\d+)"
                           r"(?:_[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}"
                           r"-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})?$")
GUID_TAIL_RE = re.compile(r"_[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}"
                          r"-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")
MAX_RANGES = 10000
DEFAULT_MGMT = "https://127.0.0.1:8089"
PEER_RECEIPT_LABEL = "not verifiable from this member"


class CountError(Exception):
    """Any counting failure. Message is operator-facing and honest."""


# ---------------------------------------------------------------------------
# Boundary coercion (string-typed payload history: coerce HERE, once)
# ---------------------------------------------------------------------------
def _to_epoch(value, label):
    """int | integer-string -> non-negative int. bool/float-junk/garbage raise.
    Accepts int-valued floats ONLY when they came from JSON numbers like
    1600000000.0 - still coerced explicitly, never silently."""
    if isinstance(value, bool):
        raise CountError("%s: boolean is not an epoch" % label)
    if isinstance(value, int):
        n = value
    elif isinstance(value, float):
        if value != int(value):
            raise CountError("%s: fractional epoch %r" % (label, value))
        n = int(value)
    elif isinstance(value, str):
        s = value.strip()
        if not re.match(r"^\d+$", s):
            raise CountError("%s: not a non-negative integer epoch: %r" % (label, value))
        n = int(s)
    else:
        raise CountError("%s: unsupported epoch type %s" % (label, type(value).__name__))
    if n < 0:
        raise CountError("%s: negative epoch %d" % (label, n))
    return n


def _to_count(value, label):
    """Search-result count coercion: tstats/dbinspect return STRING numbers
    ('123'). int | integer-string | int-valued float -> int; anything else
    raises (a garbage count must never become 0)."""
    if isinstance(value, bool):
        raise CountError("%s: boolean is not a count" % label)
    if isinstance(value, int):
        n = value
    elif isinstance(value, float):
        if value != int(value):
            raise CountError("%s: fractional count %r" % (label, value))
        n = int(value)
    elif isinstance(value, str):
        s = value.strip()
        if not re.match(r"^-?\d+$", s):
            raise CountError("%s: non-numeric count %r" % (label, value))
        n = int(s)
    else:
        raise CountError("%s: unsupported count type %s" % (label, type(value).__name__))
    if n < 0:
        raise CountError("%s: negative count %d" % (label, n))
    return n


def validate_index(index):
    if not isinstance(index, str) or not INDEX_NAME_RE.match(index or ""):
        raise CountError("rejected index name: %r (letters, digits, underscore, "
                         "dot, hyphen only)" % (index,))
    return index


def normalize_ranges(ranges):
    """[{'earliest','latest'}] -> sorted, deduped [{'earliest':int,'latest':int}].
    Coerces string epochs; rejects earliest>latest (no silent swapping - the
    contract names the fields, a reversed pair is a caller bug worth surfacing).
    Duplicate ranges collapse: the contract counts EVENTS IN THE UNION OF
    RANGES, and two dirs sharing one range must not double-count it."""
    if not isinstance(ranges, (list, tuple)):
        raise CountError("ranges must be a list of {earliest, latest} objects")
    if len(ranges) > MAX_RANGES:
        raise CountError("too many ranges (%d > %d)" % (len(ranges), MAX_RANGES))
    seen = set()
    out = []
    for i, r in enumerate(ranges):
        if not isinstance(r, dict):
            raise CountError("ranges[%d] is not an object" % i)
        if "earliest" not in r or "latest" not in r:
            raise CountError("ranges[%d] needs earliest and latest keys" % i)
        e = _to_epoch(r["earliest"], "ranges[%d].earliest" % i)
        l = _to_epoch(r["latest"], "ranges[%d].latest" % i)
        if e > l:
            raise CountError("ranges[%d]: earliest %d > latest %d (bucket dirs "
                             "are db_<latest>_<earliest>_<id> - map the fields "
                             "before calling)" % (i, e, l))
        if (e, l) not in seen:
            seen.add((e, l))
            out.append({"earliest": e, "latest": l})
    out.sort(key=lambda r: (r["earliest"], r["latest"]))
    return out


def validate_auth(auth):
    """None | {'session_key'} | {'username','password'} -> urllib headers dict.
    Keys/passwords are never logged, never persisted."""
    if auth is None:
        return {}
    if not isinstance(auth, dict):
        raise CountError("auth must be None or a dict")
    if "session_key" in auth:
        key = auth["session_key"]
        if not isinstance(key, str) or not SESSION_KEY_RE.match(key or ""):
            raise CountError("session_key rejected (empty or invalid charset)")
        return {"Authorization": "Splunk " + key}
    if "username" in auth and "password" in auth:
        user, pw = auth["username"], auth["password"]
        if not isinstance(user, str) or not isinstance(pw, str) \
                or "\r" in user or "\n" in user or ":" in user:
            raise CountError("basic-auth username rejected")
        token = base64.b64encode(("%s:%s" % (user, pw)).encode("utf-8")).decode("ascii")
        return {"Authorization": "Basic " + token}
    raise CountError("auth needs session_key or username+password")


# ---------------------------------------------------------------------------
# Filesystem helpers (pure; no Splunk needed)
# ---------------------------------------------------------------------------
def _bucket_dirs(splunk_home, index):
    """(subdir, name) pairs for db/ and colddb/ bucket dirs of one index."""
    out = []
    for sub in ("db", "colddb"):
        d = os.path.join(splunk_home, "var", "lib", "splunk", index, sub)
        try:
            names = sorted(os.listdir(d))
        except OSError:
            continue
        for name in names:
            if os.path.isdir(os.path.join(d, name)) and BUCKET_DIR_RE.match(name):
                out.append((sub, name))
    return out


def _range_of_dir(name):
    m = BUCKET_DIR_RE.match(name)
    if not m:
        return None
    a, b = int(m.group(2)), int(m.group(3))
    return (min(a, b), max(a, b))   # db_<latest>_<earliest>: order-proof


def legacy_ranges(splunk_home, index):
    """PRE-migration range list from the filesystem - parity with the CLI's
    is_legacy_bucket() ((db|rb|tb)_ prefix, NO GUID tail), db/ + colddb/."""
    validate_index(index)
    seen = set()
    for _sub, name in _bucket_dirs(splunk_home, index):
        if GUID_TAIL_RE.search(name):
            continue
        r = _range_of_dir(name)
        if r:
            seen.add(r)
    return [{"earliest": e, "latest": l} for e, l in sorted(seen)]


def bucket_evidence(splunk_home, index, ranges):
    """Per-range filesystem evidence: which dirs (legacy vs GUID-suffixed)
    carry this time-range in db/ or colddb/. Pure filesystem - the rename
    proof half of cluster_ready()."""
    ranges = normalize_ranges(ranges)
    by_range = { (r["earliest"], r["latest"]): {"earliest": r["earliest"],
                "latest": r["latest"], "legacy_dirs": [], "guid_dirs": []}
                for r in ranges }
    for _sub, name in _bucket_dirs(splunk_home, index):
        r = _range_of_dir(name)
        if r in by_range:
            key = "guid_dirs" if GUID_TAIL_RE.search(name) else "legacy_dirs"
            by_range[r][key].append(name)
    return [by_range[(r["earliest"], r["latest"])] for r in ranges]


# ---------------------------------------------------------------------------
# REST transport (stdlib; the CLI's curl -k / local-no-auth pattern in python)
# ---------------------------------------------------------------------------
def _mgmt_uri_from_home(splunk_home):
    """mgmtHostPort from system/local then system/default web.conf; default
    127.0.0.1:8089. Read-only conf peek - never assumes /opt/splunk."""
    for tier in ("local", "default"):
        conf = os.path.join(splunk_home or "", "etc", "system", tier, "web.conf")
        try:
            with open(conf) as fh:
                text = fh.read()
        except OSError:
            continue
        m = re.search(r"^mgmtHostPort\s*=\s*(\S+)\s*$", text, re.M)
        if m:
            hostport = m.group(1)
            if ":" in hostport:
                return "https://" + hostport
    return DEFAULT_MGMT


# SPL carries its own time governance (earliest=/latest= or a relative-time
# token like -30d/-24h)? Then the export request must NOT add earliest_time
# (SPL governs). Otherwise the -30d default bounds the window.
_SPL_TIME_RE = re.compile(r"(earliest|latest)\s*=|-[0-9]+\s*[smhdw]")


def _json_rows_to_dicts(obj):
    """One json_rows export line -> list of {field: value} dicts.

    Tolerates the observed export shapes (lab-proved shape first):
      * {"fields": [...], "row":  [...]}    - one row per JSON object (common)
      * {"fields": [...], "rows": [[...]]}  - rows array in a single object
      * flat {field: value, ...}            - passed through as one row dict
    Non-dict lines yield nothing (never fabricated rows).
    """
    if isinstance(obj, dict) and isinstance(obj.get("fields"), list):
        fields = obj["fields"]
        out = []
        if isinstance(obj.get("row"), list):
            out.append(dict(zip(fields, obj["row"])))
        if isinstance(obj.get("rows"), list):
            for r in obj["rows"]:
                if isinstance(r, list):
                    out.append(dict(zip(fields, r)))
        return out
    if isinstance(obj, dict):
        return [obj]
    return []


class RestTransport:
    """Duck-typed transport: .search(spl) -> [result rows], .get_json(path,
    params) -> parsed dict. Tests stub these two methods with fixtures.

    search() runs the PROVEN EXPORT path (v3.0.6 read-seam fix): ONE
    POST /services/search/jobs/export with output_mode=json_rows, streamed to
    completion - the lab-proved rows path (the older POST /services/search/
    jobs + poll + GET /results?output_mode=json cycle returned [] on the
    auth-enforcing lab although rows existed). earliest_time=-30d bounds the
    window ONLY when the SPL carries no time governance of its own (tstats
    SPLs embed earliest=/latest=; dbinspect is not time-bound). ONE retry on
    transport failure (Splunk may be mid-restart); 401/403 fail fast - an auth
    wall is a verdict, not a transient. Rows come back as list-of-dicts
    (field-name keys), the shape tstats/dbinspect consumers already read.
    """

    def __init__(self, splunk_home=None, auth=None, mgmt_uri=None,
                 deadline_s=60, request_timeout_s=20):
        try:
            import ssl  # lazy: only the REST path needs it (see module note)
        except ImportError as e:
            raise CountError(
                "python ssl unavailable (%s) - run the REST path via "
                "'splunk cmd python3' (sets Splunk's openssl lib path); the "
                "pure/reconcile/filesystem paths need no ssl" % e)
        self.headers = validate_auth(auth)
        self.mgmt = (mgmt_uri or _mgmt_uri_from_home(splunk_home)).rstrip("/")
        self.deadline_s = deadline_s
        self.request_timeout_s = request_timeout_s
        self._ssl = ssl._create_unverified_context()  # localhost self-signed (curl -k parity)

    def _request(self, method, url, params=None):
        data = None
        if params is not None:
            data = urllib.parse.urlencode(params).encode("utf-8")
        req = urllib.request.Request(url, data=data, headers=self.headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=self.request_timeout_s,
                                        context=self._ssl) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as e:
            body = ""
            try:
                body = e.read().decode("utf-8", "replace")[:200]
            except Exception:
                pass
            if e.code in (401, 403):
                raise CountError("management REST refused auth (HTTP %d): %s"
                                 % (e.code, body or "no body"))
            raise CountError("management REST HTTP %d: %s" % (e.code, body))
        try:
            return json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            raise CountError("management REST returned non-JSON (%d bytes)" % len(raw))

    def get_json(self, path, params=None):
        url = self.mgmt + path
        if params:
            url += "?" + urllib.parse.urlencode(params)
        return self._request("GET", url)

    def _job_cycle(self, spl):
        # v3.0.6 read-seam fix: the EXPORT endpoint is the lab-proved path
        # (jobs+poll+results returned [] there although rows existed). One
        # streamed request; json_rows lines parsed into the list-of-dicts
        # contract search() consumers (tstats/dbinspect counts, br_api index
        # reads) depend on. CountError semantics unchanged: 401/403 = auth
        # verdict (fail fast, no retry); other transport hiccups are retried
        # ONCE by search().
        params = {"search": spl, "output_mode": "json_rows"}
        if not _SPL_TIME_RE.search(spl):
            params["earliest_time"] = "-30d"   # SPL governs when it carries a range
        data = urllib.parse.urlencode(params).encode("utf-8")
        req = urllib.request.Request(self.mgmt + "/services/search/jobs/export",
                                     data=data, headers=self.headers, method="POST")
        try:
            # timeout = the job deadline: export streams until the search is
            # DONE, so the socket must survive a slow tstats (the old polling
            # path bounded total wall time via deadline_s the same way).
            with urllib.request.urlopen(req, timeout=self.deadline_s,
                                        context=self._ssl) as resp:
                raw = resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            body = ""
            try:
                body = e.read().decode("utf-8", "replace")[:200]
            except Exception:
                pass
            if e.code in (401, 403):
                raise CountError("management REST refused auth (HTTP %d): %s"
                                 % (e.code, body or "no body"))
            raise CountError("management REST HTTP %d: %s" % (e.code, body))
        rows = []
        for line in raw.splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                raise CountError("export path returned a non-JSON line "
                                 "(%d bytes)" % len(line))
            rows.extend(_json_rows_to_dicts(obj))
        return rows

    def search(self, spl):
        try:
            return self._job_cycle(spl)
        except CountError:
            raise                      # data/auth verdicts: no retry
        except (urllib.error.URLError, OSError, ValueError) as e:
            # transport hiccup (restart window): ONE retry, then honest failure
            time.sleep(2)
            try:
                return self._job_cycle(spl)
            except (urllib.error.URLError, OSError, ValueError) as e2:
                raise CountError("management REST unreachable after retry: %s" % e2)


def _default_transport(splunk_home, auth, mgmt_uri, deadline_s):
    return RestTransport(splunk_home=splunk_home, auth=auth, mgmt_uri=mgmt_uri,
                         deadline_s=deadline_s)


# ---------------------------------------------------------------------------
# Counting (the contract)
# ---------------------------------------------------------------------------
def _unavailable(index, error, t0, method="unavailable"):
    return {"ok": False, "method": method, "index": index, "total": None,
            "per_bucket": [], "per_dir": [], "error": str(error),
            "elapsed_ms": int((time.time() - t0) * 1000)}


def count_events(splunk_home, index, ranges, auth=None, method="tstats",
                 transport=None, mgmt_uri=None, deadline_s=60):
    """THE contract function. See module docstring for semantics + evidence.

    method="tstats": per-range searchable counts (sum-over-ranges; overlapping
    ranges share events - documented, delta-audit-safe).
    method="dbinspect": one job, physical per-bucket eventCount matched by
    (startEpoch, endEpoch); exact against totalEventCount (live-proved).
    v3.1.2: the result ALSO carries per_dir - exact per-DIR entries
    {dir, earliest, latest, count} keyed by the dir basename (replica dedup =
    max per dir, never sum copies); per_bucket stays the RANGE SUM for the
    reconcile audit. The verification registry joins per_dir on the OLD dir
    basename (per-dir verdict symmetry - a co-range sum pre vs co-range sum
    post misattributed sibling growth as false mismatches, live p1 evidence
    2026-12-15/16). tstats has no dir granularity -> per_dir stays empty.
    Empty range list -> ok=True total=0 (nothing legacy = zero legacy events;
    that is a real count, not an unavailable).
    """
    t0 = time.time()
    try:
        index = validate_index(index)
        ranges = normalize_ranges(ranges)
        if method not in ("tstats", "dbinspect"):
            raise CountError("unknown method %r (tstats|dbinspect)" % (method,))
    except CountError as e:
        return _unavailable(index if isinstance(index, str) else repr(index), e, t0)

    # Empty legacy list = honest 0, decided BEFORE any transport/ssl is needed
    # (so it works under a bare interpreter too - nothing to count, no network).
    if not ranges:
        return {"ok": True, "method": method, "index": index, "total": 0,
                "per_bucket": [], "per_dir": [], "error": None,
                "elapsed_ms": int((time.time() - t0) * 1000)}

    try:
        if transport is None:
            transport = _default_transport(splunk_home, auth, mgmt_uri, deadline_s)
    except CountError as e:
        return _unavailable(index, e, t0)

    per_bucket = [{"earliest": r["earliest"], "latest": r["latest"], "count": None}
                  for r in ranges]
    per_dir_out = []   # v3.1.2: dbinspect fills this (tstats has no dir granularity)
    errors = []
    try:
        if method == "tstats":
            for i, r in enumerate(ranges):
                spl = "| tstats count where index=%s earliest=%d latest=%d" % (
                    index, r["earliest"], r["latest"])
                rows = transport.search(spl)   # transport failure -> unavailable
                label = "bucket[%d,%d]" % (r["earliest"], r["latest"])
                try:
                    if not isinstance(rows, list) or not rows \
                            or not isinstance(rows[0], dict):
                        raise CountError("tstats returned no usable result row")
                    per_bucket[i]["count"] = _to_count(rows[0].get("count"), label)
                except CountError as e:
                    errors.append(str(e))
        else:  # dbinspect - one job for the whole index
            rows = transport.search("| dbinspect index=%s" % index)
            if not isinstance(rows, list):
                raise CountError("dbinspect returned no results list")
            by_range = {}
            # v3.1.2 per-dir capture: per_bucket stays the RANGE SUM (reconcile
            # semantics unchanged), but the PRE record now ALSO carries exact
            # per-dir entries keyed by the dir BASENAME - the verification
            # registry (verify_target_emit) joins on the OLD dir basename, so
            # pre_count is that one dir's count, NEVER a co-range sum (the
            # v3.1.1 range-sum pre vs co-range-sum post asymmetry misattributed
            # sibling growth as false mismatches - live p1 2026-12-15/16).
            # Replica dedup = max per basename (NEVER sum copies - same rule
            # as the v2.2.0 snapshot stanza); rows without a path carry no
            # basename and contribute to by_range only.
            per_dir = {}
            for row in rows:
                if not isinstance(row, dict):
                    continue
                try:
                    key = (_to_epoch(row.get("startEpoch"), "dbinspect.startEpoch"),
                           _to_epoch(row.get("endEpoch"), "dbinspect.endEpoch"))
                    cnt = _to_count(row.get("eventCount"), "dbinspect.eventCount")
                except CountError as e:
                    errors.append(str(e))
                    continue
                by_range.setdefault(key, 0)
                by_range[key] += cnt   # distinct buckets may share a range
                path = str(row.get("path") or "")
                name = path.rsplit("/", 1)[-1] if path else ""
                if name:
                    cur = per_dir.get(name)
                    if cur is None or cnt > cur["count"]:
                        per_dir[name] = {"dir": name, "earliest": key[0],
                                         "latest": key[1], "count": cnt}
            for i, r in enumerate(ranges):
                key = (r["earliest"], r["latest"])
                if key in by_range:
                    per_bucket[i]["count"] = by_range[key]
                else:
                    errors.append("bucket[%d,%d]: no dbinspect row (not registered?)"
                                  % key)
            per_dir_out = sorted(per_dir.values(), key=lambda d: d["dir"])
    except CountError as e:
        return _unavailable(index, e, t0)

    ok = not errors and all(b["count"] is not None for b in per_bucket)
    total = sum(b["count"] for b in per_bucket) if ok else None
    return {"ok": ok, "method": method if ok else "unavailable", "index": index,
            "total": total, "per_bucket": per_bucket, "per_dir": per_dir_out,
            "error": "; ".join(errors[:5]) if errors else None,
            "elapsed_ms": int((time.time() - t0) * 1000)}


_GUID_SUFFIX_RE = re.compile(
    r"_[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")


def bucket_inventory(splunk_home, index, auth=None, transport=None,
                     mgmt_uri=None, deadline_s=60):
    """v3.0.6: per-bucket STATE inventory via ONE `| dbinspect index=X` job.

    Durable-audit-store feed: the CLI delivers the result as events into the
    bucket_roller_snapshot index (run-linked, rename pairs included). Fields
    are the live-probed dbinspect set (bucketId, path, state, eventCount,
    sizeOnDiskMB, startEpoch, endEpoch, guId - same probe as count_events'
    dbinspect method). Honest contract: transport/auth failure => ok=False +
    error + EMPTY buckets (the caller falls back to a filesystem-only scan and
    says so); never a fabricated row. `migrated` = guId present OR the path
    carries the GUID suffix (cluster-compatible naming).
    """
    t0 = time.time()
    try:
        index = validate_index(index)
    except CountError as e:
        return {"ok": False, "method": "dbinspect", "index": repr(index),
                "buckets": [], "error": str(e),
                "elapsed_ms": int((time.time() - t0) * 1000)}
    try:
        if transport is None:
            transport = _default_transport(splunk_home, auth, mgmt_uri, deadline_s)
    except CountError as e:
        return {"ok": False, "method": "dbinspect", "index": index,
                "buckets": [], "error": str(e),
                "elapsed_ms": int((time.time() - t0) * 1000)}

    buckets = []
    try:
        rows = transport.search("| dbinspect index=%s" % index)
        if not isinstance(rows, list):
            raise CountError("dbinspect returned no results list")
        for row in rows:
            if not isinstance(row, dict):
                continue
            path = row.get("path") or ""
            name = os.path.basename(str(path)) or str(row.get("bucketId") or "")
            gu = row.get("guId") or row.get("guid") or ""
            migrated = bool(gu) or bool(_GUID_SUFFIX_RE.search(str(path)))
            buckets.append({
                "name": name,
                "bucket_id": row.get("bucketId"),
                "path": str(path) or None,
                "state": row.get("state"),
                "migrated": migrated,
                "event_count": _coerce_int(row.get("eventCount")),
                "size_on_disk_mb": _coerce_float(row.get("sizeOnDiskMB")),
                "earliest": _coerce_int(row.get("startEpoch")),
                "latest": _coerce_int(row.get("endEpoch")),
                "gu_id": str(gu) or None,
            })
    except CountError as e:
        return {"ok": False, "method": "dbinspect", "index": index,
                "buckets": [], "error": str(e),
                "elapsed_ms": int((time.time() - t0) * 1000)}
    return {"ok": True, "method": "dbinspect", "index": index,
            "buckets": buckets, "error": None,
            "elapsed_ms": int((time.time() - t0) * 1000)}


def _coerce_int(value):
    """dbinspect numbers arrive as strings or ints; None stays None."""
    if value is None or value == "":
        return None
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def _coerce_float(value):
    if value is None or value == "":
        return None
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def index_total_event_count(index, auth=None, transport=None, splunk_home=None,
                            mgmt_uri=None):
    """Index-level sanity cross-check: /services/data/indexes/<idx>
    totalEventCount (live-probed: 344,606,655 on os, matched dbinspect sum).
    Returns int; raises CountError when unavailable (never a guess)."""
    index = validate_index(index)
    if transport is None:
        transport = _default_transport(splunk_home, auth, mgmt_uri, 30)
    doc = transport.get_json("/services/data/indexes/" + urllib.parse.quote(index),
                             {"output_mode": "json"})
    try:
        content = doc["entry"][0]["content"]
    except (KeyError, IndexError, TypeError):
        raise CountError("index endpoint payload malformed for %s" % index)
    return _to_count(content.get("totalEventCount"), "totalEventCount")


def cross_check(index, counts, auth=None, transport=None, splunk_home=None,
                mgmt_uri=None):
    """Informational reconciliation of a count_events() result against the
    index total. A mismatch is NOT automatically an error: hot buckets and
    events outside the requested ranges live in the index total too, and
    overlapping ranges inflate a tstats sum. The note says which case applies.
    """
    out = {"index": index, "total_event_count": None, "count_total": counts.get("total"),
           "matches": None, "note": ""}
    try:
        total = index_total_event_count(index, auth=auth, transport=transport,
                                        splunk_home=splunk_home, mgmt_uri=mgmt_uri)
        out["total_event_count"] = total
    except CountError as e:
        out["note"] = "index total unavailable: %s" % e
        return out
    ct = counts.get("total")
    if ct is None:
        out["note"] = "count result unavailable - nothing to cross-check"
        return out
    out["matches"] = (ct == total)
    if ct == total:
        out["note"] = "exact match (ranges cover the whole index, no hot-bucket delta)"
    elif ct > total:
        out["note"] = ("sum over ranges EXCEEDS index total - overlapping bucket "
                       "ranges double-count shared events (tstats semantics), or "
                       "a stale index total")
    else:
        out["note"] = ("sum over ranges below index total - events outside the "
                       "requested ranges (hot buckets / newer data) are not counted")
    return out


# ---------------------------------------------------------------------------
# Cluster-proof (honest labels; replication-READY, never peer-receipt claims)
# ---------------------------------------------------------------------------
def cluster_ready(splunk_home, index, ranges, after=None, transport=None,
                  auth=None, mgmt_uri=None):
    """POST-migration proof per range:
      guid_present   - filesystem: a GUID-suffixed dir carries the range
                       (the rename this app performs), legacy dirs gone.
      registered     - dbinspect reports a bucket for the range (bucketId).
      guid_registered- the dbinspect row's PATH basename carries the GUID
                       suffix - server-side confirmation the RENAMED dir is
                       the registered bucket. (LIVE-proved: the guId FIELD is
                       the instance GUID even for legacy buckets on 9.2.1, so
                       it is NOT rename proof; the path is.)
      searchable     - the POST count_events() result determined a count
                       (count>0: events answer queries; count==0 + registered:
                       empty but registered bucket).
    verdict per bucket: replication_ready | not_migrated | missing | unverified.
    Peer receipt is ALWAYS labelled "not verifiable from this member" - proving
    it needs cluster-manager API access this member does not have.
    """
    index = validate_index(index)
    ranges = normalize_ranges(ranges)
    evidence = bucket_evidence(splunk_home, index, ranges)
    rows = None
    reg_error = None
    try:
        if transport is None:
            transport = _default_transport(splunk_home, auth, mgmt_uri, 60)
        rows = transport.search("| dbinspect index=%s" % index)
    except CountError as e:
        reg_error = str(e)
    by_range = {}
    if rows is not None:
        for row in rows:
            if not isinstance(row, dict):
                continue
            try:
                key = (_to_epoch(row.get("startEpoch"), "dbinspect.startEpoch"),
                       _to_epoch(row.get("endEpoch"), "dbinspect.endEpoch"))
            except CountError:
                continue
            by_range.setdefault(key, []).append(row)
    after_by_range = {}
    if isinstance(after, dict) and after.get("ok"):
        for b in after.get("per_bucket", []):
            if isinstance(b, dict) and b.get("count") is not None:
                after_by_range[(b.get("earliest"), b.get("latest"))] = b["count"]
    buckets = []
    for ev in evidence:
        key = (ev["earliest"], ev["latest"])
        matches = by_range.get(key, [])
        registered = bool(matches)
        # guId field = instance GUID even for legacy buckets (live-probed);
        # the PATH basename is the honest rename-registered signal.
        guid_reg = any(GUID_TAIL_RE.search(os.path.basename(str(r.get("path") or "")))
                       for r in matches)
        cnt = after_by_range.get(key)
        searchable = cnt is not None
        guid_present = bool(ev["guid_dirs"]) and not ev["legacy_dirs"]
        if guid_present and registered:
            verdict = "replication_ready"
        elif ev["legacy_dirs"] and not ev["guid_dirs"]:
            verdict = "not_migrated"
        elif not ev["guid_dirs"] and not ev["legacy_dirs"]:
            verdict = "missing"
        else:
            verdict = "unverified"
        buckets.append({
            "earliest": ev["earliest"], "latest": ev["latest"],
            "legacy_dirs": ev["legacy_dirs"], "guid_dirs": ev["guid_dirs"],
            "registered": registered if rows is not None else None,
            "guid_registered": guid_reg if rows is not None else None,
            "bucket_ids": [r.get("bucketId") for r in matches],
            "count_after": cnt, "searchable": searchable, "verdict": verdict,
        })
    ready = sum(1 for b in buckets if b["verdict"] == "replication_ready")
    ok = bool(buckets) and ready == len(buckets) and reg_error is None
    label = ("replication-ready: %d/%d ranges GUID-suffixed + registered%s; "
             "peer receipt %s"
             % (ready, len(buckets), " + searchable" if after_by_range else "",
                PEER_RECEIPT_LABEL))
    return {"ok": ok, "index": index, "label": label, "buckets": buckets,
            "peer_receipt": PEER_RECEIPT_LABEL,
            "error": reg_error}


# ---------------------------------------------------------------------------
# Reconciliation (the audit record)
# ---------------------------------------------------------------------------
def reconcile(before, after):
    """PRE/POST audit record per index. The caller MUST pass results produced
    with the SAME ranges (contract); a range-set difference is surfaced, never
    silently reconciled. delta = after - before, ONLY when both sides are ok.
    verdict: pass (delta 0) | mismatch | unavailable | ranges_differ.
    ok=True means the reconciliation was computed (pass OR mismatch); an
    unavailable side is ok=False - unavailable != 0, always.
    """
    out = {"ok": False, "index": None, "events_before": None, "events_after": None,
           "delta": None, "verdict": "unavailable", "method_before": None,
           "method_after": None, "per_bucket": [], "error": None}
    if not isinstance(before, dict) or not isinstance(after, dict):
        out["error"] = "before/after must be count_events() result objects"
        return out
    out["index"] = before.get("index") or after.get("index")
    out["method_before"] = before.get("method")
    out["method_after"] = after.get("method")
    if before.get("index") != after.get("index"):
        out["verdict"] = "ranges_differ"
        out["error"] = "index mismatch: %r vs %r" % (before.get("index"), after.get("index"))
        return out
    if not before.get("ok") or not after.get("ok"):
        errs = [e for e in (before.get("error"), after.get("error")) if e]
        out["error"] = "; ".join(errs) or "a count side is unavailable"
        return out
    try:
        rb = {(b["earliest"], b["latest"]): b for b in before.get("per_bucket", [])}
        ra = {(b["earliest"], b["latest"]): b for b in after.get("per_bucket", [])}
    except (KeyError, TypeError) as e:
        out["error"] = "malformed per_bucket payload: %s" % e
        return out
    if set(rb) != set(ra):
        out["verdict"] = "ranges_differ"
        out["error"] = "PRE/POST range sets differ - the audit contract requires identical ranges"
        return out
    try:
        per = []
        for key in sorted(rb):
            cb = _to_count(rb[key].get("count"), "before count")
            ca = _to_count(ra[key].get("count"), "after count")
            per.append({"earliest": key[0], "latest": key[1],
                        "events_before": cb, "events_after": ca, "delta": ca - cb})
        tb = _to_count(before.get("total"), "before total")
        ta = _to_count(after.get("total"), "after total")
    except (CountError, KeyError, TypeError) as e:
        out["error"] = "malformed count payload: %s" % e
        return out
    out.update({"ok": True, "events_before": tb, "events_after": ta,
                "delta": ta - tb, "verdict": "pass" if ta == tb else "mismatch",
                "per_bucket": per})
    return out


# ---------------------------------------------------------------------------
# CLI (JSON on stdout ALWAYS; diagnostics on stderr; exit 0 ok / 1 not-ok / 2 usage)
# ---------------------------------------------------------------------------
def _auth_from_args(args):
    if getattr(args, "session_key_file", None):
        with open(args.session_key_file) as fh:
            return {"session_key": fh.read().strip()}
    key = getattr(args, "session_key", None) or os.environ.get("BR_SESSION_KEY")
    if key:
        return {"session_key": key}
    if getattr(args, "basic_auth", None):
        user, _, pw = args.basic_auth.partition(":")
        return {"username": user, "password": pw}
    return None   # local no-auth management REST (the CLI's proven pattern)


def _ranges_from_args(args):
    if getattr(args, "legacy_dirs", False):
        return legacy_ranges(args.splunk_home, args.index)
    if getattr(args, "ranges_file", None):
        with open(args.ranges_file) as fh:
            return json.load(fh)
    if getattr(args, "ranges", None):
        return json.loads(args.ranges)
    raise CountError("need --ranges JSON, --ranges-file, or --legacy-dirs")


def main(argv=None):
    p = argparse.ArgumentParser(description="Bucket Roller event-count audit (read-only)")
    sub = p.add_subparsers(dest="cmd")

    def common(sp):
        sp.add_argument("--splunk-home", default=os.environ.get("BUCKET_ROLLER_SPLUNK_HOME", ""))
        sp.add_argument("--index", required=True)
        sp.add_argument("--mgmt-uri", default=None)
        sp.add_argument("--session-key", default=None,
                        help="prefer BR_SESSION_KEY env or --session-key-file (argv is ps-visible)")
        sp.add_argument("--session-key-file", default=None)
        sp.add_argument("--basic-auth", default=None, metavar="USER:PASS")
        sp.add_argument("--deadline-s", type=int, default=60)

    c = sub.add_parser("count", help="count events per bucket time-range (the contract)")
    common(c)
    c.add_argument("--ranges", default=None, help='JSON [{"earliest":E,"latest":L},...]')
    c.add_argument("--ranges-file", default=None)
    c.add_argument("--legacy-dirs", action="store_true",
                   help="build the PRE range list from legacy dirs (db/+colddb/)")
    c.add_argument("--method", choices=("tstats", "dbinspect"), default="tstats")
    c.add_argument("--cross-check", action="store_true",
                   help="append index-totalEventCount cross-check (stderr JSON note)")

    i = sub.add_parser("inventory",
                       help="v3.0.6: per-bucket state inventory (dbinspect rows JSON)")
    common(i)
    i.add_argument("--flat", action="store_true",
                   help="TSV rows (name, state, migrated, event_count, size_on_disk_mb, "
                        "earliest, latest) for bash consumers; rc 1 + stderr on failure")

    r = sub.add_parser("reconcile", help="PRE/POST audit record from two count JSON files")
    r.add_argument("--before", required=True)
    r.add_argument("--after", required=True)

    e = sub.add_parser("evidence", help="cluster-ready proof (filesystem + registration)")
    common(e)
    e.add_argument("--ranges", default=None)
    e.add_argument("--ranges-file", default=None)
    e.add_argument("--legacy-dirs", action="store_true")
    e.add_argument("--after", default=None, help="POST count JSON file (searchability half)")

    x = sub.add_parser("cross-check", help="count JSON vs index totalEventCount")
    common(x)
    x.add_argument("--counts", required=True, help="count_events() result JSON file")

    args = p.parse_args(argv)
    if not args.cmd:
        p.print_help(sys.stderr)
        return 2
    try:
        if args.cmd == "reconcile":
            with open(args.before) as fh:
                before = json.load(fh)
            with open(args.after) as fh:
                after = json.load(fh)
            out = reconcile(before, after)
        elif args.cmd == "count":
            ranges = _ranges_from_args(args)
            out = count_events(args.splunk_home, args.index, ranges,
                               auth=_auth_from_args(args), method=args.method,
                               mgmt_uri=args.mgmt_uri, deadline_s=args.deadline_s)
            if args.cross_check:
                cc = cross_check(args.index, out, auth=_auth_from_args(args),
                                 splunk_home=args.splunk_home, mgmt_uri=args.mgmt_uri)
                print(json.dumps({"cross_check": cc}), file=sys.stderr)
        elif args.cmd == "inventory":
            out = bucket_inventory(args.splunk_home, args.index,
                                   auth=_auth_from_args(args),
                                   mgmt_uri=args.mgmt_uri,
                                   deadline_s=args.deadline_s)
            if args.flat:
                # bash-friendly TSV; failure => stderr note + rc 1 (the CLI
                # degrades to a filesystem-only inventory and says so).
                if not out.get("ok"):
                    print("inventory failed: %s" % out.get("error"), file=sys.stderr)
                    return 1
                for b in out["buckets"]:
                    print("\t".join(str(b.get(k)) if b.get(k) is not None else ""
                                    for k in ("name", "state", "migrated",
                                              "event_count", "size_on_disk_mb",
                                              "earliest", "latest")))
                return 0
        elif args.cmd == "evidence":
            ranges = _ranges_from_args(args)
            after = None
            if args.after:
                with open(args.after) as fh:
                    after = json.load(fh)
            out = cluster_ready(args.splunk_home, args.index, ranges, after=after,
                                auth=_auth_from_args(args), mgmt_uri=args.mgmt_uri)
        else:  # cross-check
            with open(args.counts) as fh:
                counts = json.load(fh)
            out = cross_check(args.index, counts, auth=_auth_from_args(args),
                              splunk_home=args.splunk_home, mgmt_uri=args.mgmt_uri)
            out["ok"] = out["matches"] is not False
    except CountError as e:
        print(json.dumps({"ok": False, "error": str(e)}), file=sys.stdout)
        return 1
    except (OSError, ValueError) as e:
        print(json.dumps({"ok": False, "error": "input failure: %s" % e}), file=sys.stdout)
        return 1
    print(json.dumps(out))
    if args.cmd == "reconcile":
        # audit automation: only a delta-0 PASS is exit 0; mismatch/unavailable
        # are actionable findings (ok=True still means "computed" in the JSON).
        return 0 if out.get("verdict") == "pass" else 1
    return 0 if out.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main())
