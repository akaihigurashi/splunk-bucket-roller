#!/usr/bin/env python3
"""Bucket Roller SPA data layer - PURE parsers (no splunk imports).

Source of truth per the shipped design: <app>/log/bucket_roller.log (the CLI
local log; ingested events mirror it but may lag during a stopped Splunk) plus
the filesystem scan of the index var dirs (same authority the CLI uses for
legacy detection: (db|rb|tb)_<times>_<localid>_[guid] directories).

Everything here is importable and unit-testable WITHOUT Splunk (harness test
51 runs these functions against fixture logs / fixture dir trees). The REST
handler (br_api.py) is a thin shell over these functions.

Log line format (written by the CLI log() helper, live-verified 9.2.1):
    [YYYY-MM-DD HH:MM:SS] [LEVEL] message
NOTE: the ACTION token is not part of the file line (it rides the ingested
events); runs are therefore grouped on the message tokens run_start carries
("starting; run id: <id>") and run_end carries (outcome/renamed/skipped).
"""
import os
import re
from datetime import datetime, timedelta

LINE_RE = re.compile(r"^\[([^\]]+)\] \[([A-Z]+)\] (.*)$")
RUN_START_RE = re.compile(r"starting; run id: (\S+?);")
RUN_END_RE = re.compile(r"run finished with exit status (\d+)|migration complete|rehearsal complete|dry-run mode|DRY RUN preview complete|DRY RUN aborted")
INDEXES_RE = re.compile(r"(?<![A-Za-z0-9_])indexes=([^;]+);")
RENAMED_RE = re.compile(r"renamed=(\d+)")
TOTAL_LEGACY_RE = re.compile(r"total_legacy_buckets=(\d+)")
SKIPPED_RE = re.compile(r"skipped_indexes=([^;]+)")
OUTCOME_RE = re.compile(r"outcome=(\w+)")
# v3.0.4 UX-honesty fix: dry runs must be UNMISTAKABLE. The run_start token
# dry_run=1 is the primary mode signal; the dry run_end wording is the
# authoritative fallback (older logs / aborted runs).
DRY_RUN_FLAG_RE = re.compile(r"dry_run=(\d)")
# v3.1.1 #1: test-mode runs label themselves in the run_start FILE line too
# (the CLI's conditional token, job_id idiom): run history shows TEST, never
# a guessed REAL. Absent token = pre-v3.1.0 log = mode falls back to dry/real.
TEST_MODE_TOK_RE = re.compile(r"(?<![A-Za-z0-9_])test_mode=(\w+)")
DRY_PREVIEW_RE = re.compile(r"outcome=dry_run_preview|DRY RUN preview complete")
# v3.0.4 event-count audit: the CLI's per-index PRE/POST line + the run_end
# aggregate token. Numbers arrive as strings (or "null"); coercion lives in
# event_audit_tail (unavailable != 0 - never a fabricated zero).
EVENT_COUNT_RE = re.compile(r"index=(\S+) events_before=(\S+) events_after=(\S+) delta=(\S+) verdict=(\w+)(?:; run_id=(\S+))?")
EVENT_AUDIT_RE = re.compile(r"event_audit=(\w+)")
# v3.1.0 §6.2/§6A: the Management Record reads per-run provenance + delivery
# accounting straight from the run records (ADDITIVE keys - existing consumers
# ignore them). delivery = the run_end §1.3 tokens (index_delivered= is the
# CONFIRMED-landings-only count); provenance = the run_start v2.2.0 additive
# event keys (user / requested_via / job_id). None = token absent (a pre-
# v3.1.0 run) - NEVER a fabricated zero.
DELIVERED_RE = re.compile(r"index_delivered=(\d+)")
SPOOLED_RE = re.compile(r"index_spooled=(\d+)")
DRAINED_RE = re.compile(r"index_drained=(\d+)")
UNCONFIRMED_RE = re.compile(r"index_unconfirmed=(\d+)")
USER_RE = re.compile(r"(?<![A-Za-z0-9_])user=([^;]+)")
VIA_RE = re.compile(r"requested_via=([^;]+)")
JOB_ID_TOK_RE = re.compile(r"job_id=(\S+)")
LEGACY_PREFIX_RE = re.compile(r"^(db|rb|tb)_")
GUID_DIR_RE = re.compile(r"_[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")


def is_legacy_name(name):
    """Parity with the CLI's is_legacy_bucket(): (db|rb|tb)_ prefix and NO
    GUID suffix (the CLI is the authority for what a run would rename)."""
    return bool(LEGACY_PREFIX_RE.match(name)) and not GUID_DIR_RE.search(name)


# Candidate-index policy - THE single source of truth for what the SPA
# offers as migration candidates (audit M1, v2.9.3): live lab showed service/
# app stores (osk3s, siw, ame_default, defaultdb, fishbucket, hashDb, kvstore,
# modinputs, persistentstorage, summarydb) and the audit index leaking into
# the candidate table as zero-row junk / phantom totals, while the queue
# allowlist (bucket-roller-enqueue SYSTEM_INDEXES + the "_" prefix rule)
# disagreed. This set EXTENDS the queue's SYSTEM_INDEXES semantics with the
# service stores; harness test 52 enforces that every member of the queue's
# SYSTEM_INDEXES appears here (drift guard).
SERVICE_INDEXES = frozenset([
    # queue allowlist (bucket-roller-enqueue SYSTEM_INDEXES), verbatim:
    "_internaldb", "audit", "_metrics", "_introspection", "_configtracker",
    "_telemetry",
    # Splunk service/app stores (live-lab leak list, v2.9.3 audit):
    "osk3s", "osk3sdep", "siw", "ame_default", "defaultdb", "fishbucket",
    "hashDb", "kvstore", "modinputs", "persistentstorage", "summarydb",
    # v2.9.5: user-confirmed service-internal store - never a candidate even
    # though it carries db/ + colddb/ dirs on the lab (would have passed the
    # dir-requirement gate).
    "historydb",
])


def is_candidate_index(name):
    """Real user-data index? "_" prefix and SERVICE_INDEXES are never
    candidates; everything else with a db/ or colddb/ dir is (scan_indexes
    enforces the dir requirement)."""
    if name.startswith("_"):
        return False
    return name not in SERVICE_INDEXES


def parse_lines(text):
    """Log text -> [{ts: datetime|None, level, msg}] in file order."""
    out = []
    for line in text.splitlines():
        m = LINE_RE.match(line.strip())
        if not m:
            continue
        ts = None
        try:
            ts = datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S")
        except ValueError:
            pass
        out.append({"ts": ts, "level": m.group(2), "msg": m.group(3)})
    return out


def _dur_s(a, b):
    if not a or not b:
        return None
    return max(0, int((b - a).total_seconds()))


def group_runs(lines, now=None, window_days=30):
    """Group log lines into runs: run_start opens, run_end closes.

    Sequential runs only (the CLI holds a lock; one instance at a time).
    Returns newest-first list of dicts with display-ready fields.
    """
    now = now or datetime.now()
    cutoff = now - timedelta(days=window_days)
    runs = []
    open_run = None
    window = []
    for ev in lines:
        ts, msg = ev["ts"], ev["msg"]
        if ts and ts < cutoff:
            continue
        window.append(ev)
        m = RUN_START_RE.search(msg)
        if m:
            if open_run:
                runs.append(_close(open_run))
            md = DRY_RUN_FLAG_RE.search(msg)   # v3.0.4: mode from run_start
            mt = TEST_MODE_TOK_RE.search(msg)  # v3.1.1 #1: test-mode token
            # v3.1.0 §6.2: provenance tokens (additive; None when absent).
            mu = USER_RE.search(msg)
            mv = VIA_RE.search(msg)
            mj = JOB_ID_TOK_RE.search(msg)
            open_run = {"run_id": m.group(1), "start": ts, "end": None,
                        "exit": None, "indexes": [], "buckets": 0,
                        "skipped": "none", "status": "ok", "warned": False,
                        "errored": False, "event_verdict": None,
                        # v3.1.1 #1: TEST is the most specific signal (a dry
                        # rehearsal is still a rehearsal); then dry; else real.
                        "mode": "test" if (mt and mt.group(1) in ("1", "true"))
                                else "dry" if (md and md.group(1) == "1") else "real",
                        "renamed": None,
                        "user": mu.group(1).strip() if mu else None,
                        "via": mv.group(1).strip() if mv else None,
                        "job_id": mj.group(1).strip() if mj else None,
                        "delivery": None}
            continue
        if open_run:
            if ev["level"] == "WARN":
                open_run["warned"] = True
            elif ev["level"] == "ERROR":
                open_run["errored"] = True
            me = RUN_END_RE.search(msg)
            if me:
                open_run["end"] = ts
                ex = me.group(1)
                if ex is not None and ex != "0":
                    open_run["exit"] = int(ex)
                mi = INDEXES_RE.search(msg)
                if mi:
                    open_run["indexes"] = [i for i in mi.group(1).split() if i]
                mr = RENAMED_RE.search(msg)
                mt = TOTAL_LEGACY_RE.search(msg)
                if mr:
                    open_run["buckets"] = int(mr.group(1))
                    open_run["renamed"] = int(mr.group(1))   # explicit REAL outcome
                elif mt:
                    open_run["buckets"] = int(mt.group(1))
                ms = SKIPPED_RE.search(msg)
                if ms:
                    open_run["skipped"] = ms.group(1)
                mo = OUTCOME_RE.search(msg)
                # v3.0.4: outcome=dry_run_preview is NOT a warning - it is the
                # honest "nothing changed" preview verdict (mode badge carries
                # it); any other non-success outcome still warns.
                if mo and mo.group(1) not in ("success", "dry_run_preview"):
                    open_run["status"] = "warn"
                if DRY_PREVIEW_RE.search(msg) and open_run.get("mode") != "test":
                    # authoritative dry token at run_end; a TEST run keeps its
                    # label (v3.1.1 #1 - test mode is the more specific signal)
                    open_run["mode"] = "dry"
                ma = EVENT_AUDIT_RE.search(msg)   # v3.0.4 trailing aggregate token
                if ma:
                    open_run["event_verdict"] = ma.group(1)
                # v3.1.0 §1.3/§6.2: delivery accounting (run_end tokens). The
                # record exists as soon as index_delivered= appears; every other
                # token stays None when absent (honest, never 0-invented).
                mdv = DELIVERED_RE.search(msg)
                if mdv:
                    def _tok(rx):
                        mt2 = rx.search(msg)
                        return int(mt2.group(1)) if mt2 else None
                    open_run["delivery"] = {
                        "delivered": int(mdv.group(1)),
                        "spooled": _tok(SPOOLED_RE),
                        "drained": _tok(DRAINED_RE),
                        "unconfirmed": _tok(UNCONFIRMED_RE),
                    }
                runs.append(_close(open_run))
                open_run = None
    if open_run:
        runs.append(_close(open_run, unfinished=True))
    # Sort newest-first on the start timestamp WITHOUT leaking the datetime
    # into the payload (json.dumps chokes on datetimes - live-proved on 9.2.1).
    # v3.0.9 browser-E2E F1b: a run whose start never parsed used to share the
    # SAME `now` key; Python's stable sort then preserved INPUT order = log
    # order = OLDEST-FIRST under a "NEWEST FIRST" header. Degrade instead to
    # REVERSE input order (log lines are oldest-first, so reversed input IS
    # newest-first): key = (start or now-sentinel, input index), sorted
    # descending - None-start runs keep relative recency, never input order.
    keyed = [(r.pop("start") or now, i, r) for i, r in enumerate(runs)]
    keyed.sort(key=lambda kv: (kv[0], kv[1]), reverse=True)
    return [r for _k, _i, r in keyed]


def _close(r, unfinished=False):
    dur = _dur_s(r["start"], r["end"]) if not unfinished else None
    if r["errored"] or (r["exit"] not in (None, 0)):
        status = "err"
    elif r["warned"]:
        status = "warn"
    else:
        status = "ok"
    if r["start"]:
        t = r["start"].strftime("%H:%M")
        d = r["start"].strftime("%Y-%m-%d")
    else:
        t, d = "--:--", ""
    return {
        "run_id": r["run_id"], "start": r["start"], "time": t, "date": d,
        # v3.1.0 §6.3 additive: epoch of the run start (server-local naive ->
        # .timestamp() resolves it on THIS host). The SPA overview's "last REAL
        # N h ago" stamp needs an absolute instant; date+time strings alone
        # would be re-read in the BROWSER's timezone (a fabrication across
        # zones). "start" itself stays popped by the sort key (test 51/71).
        "start_ts": int(r["start"].timestamp()) if r["start"] else None,
        "duration_s": dur,
        "duration_str": _hms(dur), "indexes": r["indexes"], "buckets": r["buckets"],
        "skipped": r["skipped"], "status": status,
        "event_verdict": r.get("event_verdict"),   # v3.0.4 (None when uncounted)
        # v3.0.4 UX-honesty: mode badge (dry vs REAL) + the REAL run's actual
        # outcome (renamed=N; None for dry previews / unfinished runs).
        "mode": r.get("mode", "real"),
        "renamed": r.get("renamed"),
        # v3.1.0 §6.2 additive: provenance + delivery accounting (None when the
        # tokens are absent - a pre-v3.1.0 run never invented numbers).
        "user": r.get("user"),
        "via": r.get("via"),
        "job_id": r.get("job_id"),
        "delivery": r.get("delivery"),
        # §8 anomalies: the per-run WARN/ERROR flags (tracked across the whole
        # run window, not just the bounded audit tail).
        "warned": bool(r.get("warned")),
        "errored": bool(r.get("errored")),
    }


def _hms(secs):
    if secs is None:
        return "-"
    return "%d m %02d s" % (secs // 60, secs % 60)


def audit_tail(lines, n=40):
    """Newest-first tail of the log for the audit console.

    Level mapping for the console chips: ERROR->err, WARN->warn, INFO->ok when
    the message reads as a completion/verification, else info. Run id is
    lifted from the message when present (additive provenance keys).
    """
    out = []
    for ev in reversed(lines):
        lvl = ev["level"]
        # v3.0.4: an explicit verdict=mismatch is an ERROR-grade signal even on
        # an INFO/WARN line (the console must colour it err, not green-by-default)
        mvc = re.search(r"verdict=(\w+)", ev["msg"])
        if mvc and mvc.group(1) == "mismatch":
            chip = "err"
        elif lvl == "ERROR":
            chip = "err"
        elif lvl == "WARN":
            chip = "warn"
        elif re.search(r"complete|verified|accepted|passed", ev["msg"]):
            chip = "ok"
        else:
            chip = "info"
        rid = "-"
        # run ids as the CLI writes them: "run id: <id>" on run_start lines,
        # "run_id=<id>" on the exit-status trap line (uuidgen or the
        # epoch-pid-rand-hex fallback; br_... kept for compatibility).
        m = re.search(r"(?:run id: |run_id=)(\S+?)(?:;|$)", ev["msg"])
        if m:
            rid = m.group(1)
        out.append({"t": ev["ts"].strftime("%H:%M:%S") if ev["ts"] else "--:--:--",
                    "level": chip, "runid": rid, "msg": ev["msg"]})
        if len(out) >= n:
            break
    return out


def event_audit_tail(lines, n=40):
    """Newest-first per-index event-count audit records (v3.0.4).

    Parses the CLI's `event_count` lines ("index=X events_before=A events_after=B
    delta=D verdict=V"). Number tokens coerce via int() with try/except -> None;
    "null"/missing stays None - NEVER a fabricated 0 (the standing
    string-payload rule: unavailable != 0).
    """
    def _num(tok):
        if tok in ("null", "None", ""):
            return None
        try:
            return int(tok)
        except ValueError:
            return None

    out = []
    for ev in reversed(lines):
        m = EVENT_COUNT_RE.search(ev["msg"])
        if not m:
            continue
        out.append({"index": m.group(1),
                    "events_before": _num(m.group(2)),
                    "events_after": _num(m.group(3)),
                    "delta": _num(m.group(4)),
                    "verdict": m.group(5),
                    "run_id": m.group(6)})
        if len(out) >= n:
            break
    return out


def audit_stats(lines, now=None, window_days=7):
    now = now or datetime.now()
    cutoff = now - timedelta(days=window_days)
    recent = [e for e in lines if not e["ts"] or e["ts"] >= cutoff]
    actions = {"run_start": 0, "run_end": 0, "rolled": 0}
    for e in recent:
        if RUN_START_RE.search(e["msg"]):
            actions["run_start"] += 1
        elif RUN_END_RE.search(e["msg"]):
            actions["run_end"] += 1
        msg = e["msg"]
        if ("colddb" in msg or msg.startswith("rolling hot buckets")
                or "roll-hot-buckets" in msg):
            actions["rolled"] += 1
    last = recent[-1] if recent else None
    return {
        "lines": len(recent),
        "warn": sum(1 for e in recent if e["level"] == "WARN"),
        "error": sum(1 for e in recent if e["level"] == "ERROR"),
        "actions": actions,
        "last_flush": last["ts"].strftime("%H:%M:%S") if last and last["ts"] else "-",
    }


# perf pass v3.0.0: per-bucket-dir byte memo (path -> (mtime_ns, bytes)).
_SIZE_CACHE = {}
_SIZE_CACHE_MAX = 60000


def _dir_bytes(path):
    """Bytes under a bucket dir, memoized on the dir mtime (perf pass v3.0.0):
    an UNCHANGED bucket costs ONE stat instead of a walk over every file; the
    30 s scan cache in br_api sits on top, so the 3 s audit polling never
    re-walks. Bucket dirs are flat in practice (Thotsis.idx etc. are direct
    children); a nested change updates the top dir mtime one level down and
    is picked up on the next cold walk."""
    try:
        st = os.stat(path)
    except OSError:
        return 0
    ent = _SIZE_CACHE.get(path)
    if ent is not None and ent[0] == st.st_mtime_ns:
        return ent[1]
    total = _walk_bytes(path)
    if len(_SIZE_CACHE) >= _SIZE_CACHE_MAX:
        _SIZE_CACHE.clear()
    _SIZE_CACHE[path] = (st.st_mtime_ns, total)
    return total


def _walk_bytes(path):
    total = 0
    stack = [path]
    while stack:
        d = stack.pop()
        try:
            it = os.scandir(d)
        except OSError:
            continue
        with it:
            for e in it:
                try:
                    if e.is_symlink():
                        continue
                    if e.is_dir(follow_symlinks=False):
                        stack.append(e.path)
                    else:
                        total += e.stat(follow_symlinks=False).st_size
                except OSError:
                    pass
    return total


def scan_indexes(splunk_db_dir):
    """Filesystem scan (the CLI's authority): per index, legacy dirs in db/ and
    colddb/ + GUID-suffixed (migrated) dirs, with byte sizes. System indexes
    (^_*) are included raw; callers filter."""
    out = []
    try:
        idx_dirs = sorted(os.listdir(splunk_db_dir))
    except OSError:
        return out
    for idx in idx_dirs:
        base = os.path.join(splunk_db_dir, idx)
        if not os.path.isdir(base):
            continue
        # M1 (v2.9.3): server-side candidate policy - only indexes with a real
        # db/ or colddb/ dir, minus "_" prefix and SERVICE_INDEXES (the queue
        # allowlist's semantics, extended). Service stores used to leak in as
        # zero-row junk / phantom totals.
        if not is_candidate_index(idx):
            continue
        rec = {"index": idx, "legacy_db": 0, "legacy_colddb": 0, "migrated": 0,
               "pending_bytes": 0, "migrated_bytes": 0}
        found = False
        for sub, key in (("db", "legacy_db"), ("colddb", "legacy_colddb")):
            d = os.path.join(base, sub)
            try:
                entries = os.listdir(d)
            except OSError:
                continue
            found = True
            for name in entries:
                p = os.path.join(d, name)
                if not os.path.isdir(p):
                    continue
                if is_legacy_name(name):
                    rec[key] += 1
                    rec["pending_bytes"] += _dir_bytes(p)
                elif GUID_DIR_RE.search(name):
                    rec["migrated"] += 1
                    rec["migrated_bytes"] += _dir_bytes(p)
        if found:
            out.append(rec)
    return out


def disk_free(splunk_home):
    try:
        st = os.statvfs(splunk_home or "/")
        free = st.f_bavail * st.f_frsize
        total = st.f_blocks * st.f_frsize
        pct = int(free * 100.0 / total) if total else 0
        return {"pct": pct, "tb": round(free / 1e12, 2), "gb": round(free / 1e9, 1)}
    except OSError:
        return {"pct": 0, "tb": 0.0, "gb": 0.0}
