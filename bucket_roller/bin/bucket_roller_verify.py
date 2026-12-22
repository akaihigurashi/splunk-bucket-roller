#!/usr/bin/env python3
"""brverify — v1.7.0 SESSION-MODE POST verify (custom search command).

v1.7.0 (owner orders 2026-12-22: "I WANT ONLY ONE BUTTON, AND IT HAS TO DO ALL
THE THINGS" + "PARITY DATA HAVE TO LIVE IN THE INDEX SO IT DOESNT MATTER IF
THE APP GETS REPLACED"):
  * indexes=auto — the AUTO-VERIFY entry point (saved search
    bucket_roller_auto_verify, every 5 min, zero credentials, survives the
    restart because the scheduler runs it as its owner): discovers the latest
    run marked RENAMED but NOT VERIFIED, verifies it, marks it VERIFIED
    (idempotent — completed runs are never re-verified; the brpendingcount
    gate closes so idle ticks never even dispatch dbinspect). Refuses cheaply
    (before reading stdin) when nothing is pending. One run per invocation;
    staged pending runs converge on subsequent ticks.
  * OUTPUT CONTRACT (additive): the verdict rows keep v1.4.0's exact 8-column
    shape and gain TWO trailing columns — run_id and phase=VERDICT. AFTER the
    verdict rows, brverify re-emits the POST dbinspect rows of the run's
    indexes as phase=POST echo rows (same header; identity in detail as
    `bucketId=... creationTime=... localId=... state=...`). The canonical
    pipeline tail collects BOTH into index=bucket_roller:
        | appendpipe [| where phase="POST"
                      | collect index=bucket_roller sourcetype=bucket_roller:eventcount]
        | where phase="VERDICT"
        | collect index=bucket_roller sourcetype=bucket_roller:parity
    so PRE (brcapture collect, phase=PRE) + POST + per-bucket verdicts are
    INDEX-RESIDENT: the Parity view renders the full proof with zero run-file
    dependence — app replacement/upgrade loses nothing (retention of
    index=bucket_roller is the evidence horizon). Run files stay as the
    discovery cache + CLI full-mode compat.

v1.6.3 (live customer truncation incident 2026-12-22): if the PRE run file's
REQUESTED indexes (header indexes=) include an index with ZERO PRE rows, the
verdict is FAIL with reason partial-capture — never PASS on a captured
subset. The old maxinputs=5000 cap silently truncated the dbinspect pipeline;
the truncated index was still renamed (filesystem-per-index) but had no PRE
rows, so its proofs were absent and PASS covered only the captured subset.
commands.conf now sets maxinputs=0 (unlimited) and brcapture WARNs on
zero-contribution indexes; this guard is the verdict-side backstop.

WHAT IT DOES: consumes the POST dbinspect rows of a search pipeline (the
same shape brcapture consumes), AUTO-DISCOVERS the latest INCOMPLETE
session run for the requested indexes under $SPLUNK_HOME/var/lib/bucket-
roller/runs/ (written by brcapture — no run_id copy-paste by the operator),
compares PRE vs POST per bucket and writes the verdicts:

  * per-bucket PARITY_DETAIL audit lines in v1.4.0's EXACT detail format
    (action=PARITY_DETAIL -> monitored into index=bucket_roller as
    sourcetype bucket_roller:audit -> the existing Movements/Parity views
    render them UNCHANGED — that is the "collected into the bucket_roller
    index" mechanism; no new sourcetype, no view re-work):
        <pre-dir> eventcount=<N> -> <post-dir> eventcount=<M> verdict=MATCH|MISMATCH
        <pre-dir> eventcount=<N> -> (absent at POST) verdict=MISSING
        <pre-dir> eventcount=<N> -> (absent at POST) verdict=NOTE            (hot)
        <pre-dir> eventcount=<N> -> <post-dir> eventcount=<M> verdict=NOTE delta=<d>
  * the per-index aggregate PARITY line + PARITY TOTAL in v1.4.0's exact
    shapes (overview tile parses PRE=/POST= out of them),
  * one SESSION_VERIFY summary line per index (run_id + tallies + verdict),
  * a `# phase=VERIFIED <iso> ...` marker appended to the run file — the run
    is then COMPLETE and the next brverify discovers the next incomplete one
    (or refuses honestly when there is none),
  * the same verdict rows on stdout (CSV protocol) so the UI status line and
    SPL fallback users see them directly.

VERDICT RULES (contract): scope = legacy-at-PRE buckets (pre_legacy=1),
matched POST by (creationTime, localId) — the identity pair that survives
GUID_RENAME — PRE-keys-only, hot/active out of the AGGREGATE (v1.4.0's
compare_eventcount_snapshots scoping, byte for byte):
  * warm/cold legacy buckets: exact eventcount equality REQUIRED ->
    MATCH / MISMATCH / MISSING (a mismatch or a missing bucket FAILS the
    index aggregate — the migration must never drop or alter a bucket).
  * legacy HOT buckets (state hot/active at PRE): verdict NOTE — the count
    may legitimately grow between PRE capture and the splunkd stop (session
    mode NEVER rolls hot: hot buckets reopen on restart). pre/post/delta are
    reported, the verdict is NEVER FAIL.

WHY IT EXISTS: session-mode verification with ZERO credentials — every
search step runs as the logged-in Splunk user's session (`| dbinspect`
executes server-side as that user); this command makes NO network call,
holds NO credential. It reads the PRE side from the run file and the POST
side from stdin — nothing else.

PIPELINE:

    | dbinspect index=<csv>
    | eval local=replace(bucketId,"^[^~]+~([0-9]+)~.*","\\1")
    | eval rec_index=mvindex(split(bucketId,"~"),0)
    | table rec_index,bucketId,startEpoch,local,eventCount,state,path
    | brverify indexes=<csv> [run_id=<id>]

Stdlib only (csv, os, re, sys, time, datetime) — same dependency spirit as
the bash tool (no jq, no pip).
"""

import csv
import datetime
import io
import os
import re
import sys
import time

VERSION = "1.7.0"

# Discovery regex for the run-file header — must stay in lockstep with
# bucket_roller_capture.py's write_run_file() and bucket_roller.sh's
# session_run_discover().
RUN_HEADER_RE = re.compile(
    r"^#\s+bucket_roller\s+session\s+run\s+v(\S+)\s+run_id=(\S+)\s+"
    r"phase=(\S+)\s+indexes=(\S+)\s+created=(\S+)")

GUID_RE = re.compile(
    r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-"
    r"[0-9A-Fa-f]{12}")

BUCKET_ID_RE = re.compile(r"^[A-Za-z0-9_.\-]+~[0-9]+(~[^,~\t]*)?$")

_HERE = os.path.dirname(os.path.abspath(__file__))


def _resolve_splunk_home():
    env_home = os.environ.get("SPLUNK_HOME")
    if env_home and os.path.isdir(os.path.join(env_home, "etc")):
        return env_home
    derived = os.path.abspath(os.path.join(_HERE, "..", "..", "..", ".."))
    if derived != "/" and os.path.isdir(
            os.path.join(derived, "etc", "apps", "bucket_roller")):
        return derived
    return "/opt/splunk"  # standard-install last resort (documented default)


_SPLUNK_HOME = _resolve_splunk_home()
LOG_DIR = (os.environ.get("BUCKET_ROLLER_LOG_DIR")
           or os.path.join(_SPLUNK_HOME, "var", "log", "bucket_roller"))
AUDIT_LOG = (os.environ.get("BUCKET_ROLLER_AUDIT_LOG")
             or os.path.join(LOG_DIR, "bucket_roller_audit.log"))
RUNS_DIR = (os.environ.get("BUCKET_ROLLER_RUNS_DIR")
            or os.path.join(_SPLUNK_HOME, "var", "lib", "bucket-roller", "runs"))


def emit_csv(header, rows):
    buf = io.StringIO()
    w = csv.writer(buf, lineterminator="\n")
    w.writerow(header)
    for r in rows:
        w.writerow(r)
    sys.stdout.write(buf.getvalue())
    sys.stdout.flush()


def audit(action, index, detail):
    """Append one audit line EXACTLY in bin/bucket_roller.sh's schema:
    epoch|ISO-timestamp|ACTION|index|detail. Best effort — a failed append
    never kills the verdict computation (the emitted rows are the report);
    the failure is disclosed on stderr + in the SESSION_VERIFY summary."""
    try:
        os.makedirs(os.path.dirname(AUDIT_LOG), exist_ok=True)
        line = "%d|%s|%s|%s|%s\n" % (
            int(time.time()),
            datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
            action, index, detail)
        with open(AUDIT_LOG, "a", encoding="utf-8") as fh:
            fh.write(line)
        return True
    except OSError:
        return False


def parse_indexes(argv):
    """indexes=<csv> / index=<csv> / --indexes= / --index= (+ bare pair
    style), plus optional run_id=<id> (explicit discovery override)."""
    names = []
    run_id = None
    i = 0
    while i < len(argv):
        tok = argv[i]
        val = None
        for prefix in ("indexes=", "index=", "--indexes=", "--index="):
            if tok.startswith(prefix):
                val = tok[len(prefix):]
                break
        if val is None and tok in ("-index", "--index", "-indexes", "--indexes"):
            if i + 1 < len(argv):
                val = argv[i + 1]
                i += 1
        if val is not None:
            for part in val.split(","):
                part = part.strip()
                if part:
                    names.append(part)
        elif tok.startswith("run_id="):
            run_id = tok[len("run_id="):].strip()
        i += 1
    seen = []
    for n in names:
        if n not in seen:
            seen.append(n)
    return seen, run_id


NAME_RE = re.compile(r"^[A-Za-z0-9_.\-]+$")


# ---------------------------------------------------------------------------
# input rows (shared shape with bucket_roller_capture.py — keep in sync)
# ---------------------------------------------------------------------------

def _strip_csc_metadata(lines):
    """Mirror of bucket_roller_capture.py's _strip_csc_metadata — keep in sync.

    splunkd prepends a `key:value` metadata block (splunkVersion, allowStream,
    keywords, search, sid, realtime, preview, truncated — lab-observed on p1
    Splunk 9.4.16, 2026-12-21) terminated by a BLANK line before the data
    rows. The URL-encoded search: value can carry a literal "~" (the
    dbinspect query's own delimiter) — never let it reach the shape fallback.
    Strip ONLY when the leading non-blank run is ALL `identifier:` lines AND
    a blank line terminates it; bare piped input passes through untouched."""
    i = 0
    n = len(lines)
    while i < n and lines[i].strip() != "":
        if not re.match(r"^[A-Za-z][A-Za-z0-9_-]*:", lines[i]):
            return lines
        i += 1
    if 0 < i < n and lines[i].strip() == "":
        return lines[i + 1:]
    return lines


def read_input_rows():
    """POST dbinspect rows from stdin — same shape-tolerant parser as
    brcapture (CSV or TAB; header with bucketId, or no header where the
    bucketId column is located BY SHAPE — it contains "~" — so both the
    documented 7-col pipeline output and a raw 6-col dbinspect parse).
    Returns (rows, error); rows are raw dicts."""
    try:
        data = sys.stdin.read()
    except OSError as exc:
        return [], "stdin unreadable: %s" % exc
    # splunkd prepends its metadata block (key:value lines + blank terminator)
    # — strip it BEFORE anything else touches the lines (mirror of
    # bucket_roller_capture.py's _strip_csc_metadata; keep in sync).
    lines = [l for l in _strip_csc_metadata(data.splitlines()) if l.strip() != ""]
    if not lines:
        return [], None
    delim = "\t" if "\t" in lines[0] else ","

    def split_line(line):
        if delim == ",":
            return next(csv.reader([line]))
        return line.split("\t")

    first = [f.strip().strip('"') for f in split_line(lines[0])]
    header = None
    if "bucketId" in first:
        header = first
        lines = lines[1:]
    rows = []
    for line in lines:
        fields = [f.strip().strip('"') for f in split_line(line)]
        if header:
            if len(fields) < len(header):
                fields += [""] * (len(header) - len(fields))
            rows.append(dict(zip(header, fields)))
        else:
            # Positional fallback (no header): locate the bucketId column BY
            # SHAPE (contains "~"). Robust to the documented 7-col pipeline
            # output (rec_index first) AND a raw 6-col dbinspect (bucketId
            # first). Columns after bucketId are identical in both shapes.
            bid_i = None
            for fi in range(min(3, len(fields))):
                if "~" in fields[fi]:
                    bid_i = fi
                    break
            if bid_i is None:
                return [], ("input line has %d columns but none of the first 3 "
                            "looks like a bucketId (expected the '<index>~"
                            "<local>' shape) — is this really a dbinspect "
                            "pipeline?" % len(fields))
            rec = fields[0] if bid_i == 1 else ""
            row = {"rec_index": rec}
            for k, nm in enumerate(("bucketId", "startEpoch", "local",
                                    "eventCount", "state", "path")):
                j = bid_i + k
                row[nm] = fields[j] if j < len(fields) else ""
            rows.append(row)
    return rows, None


def normalize(row, single_index):
    """One POST input row -> the record shape. None when the row carries no
    numeric eventCount (honest skip). Derivations mirror the PRE side."""
    bid = (row.get("bucketId") or "").strip()
    ec = (row.get("eventCount") or "").strip()
    if not BUCKET_ID_RE.match(bid) or not ec.isdigit():
        return None
    parts = bid.split("~")
    rec = (row.get("rec_index") or "").strip()
    if not rec:
        rec = single_index if single_index else parts[0]
    local = (row.get("local") or "").strip()
    if not local.isdigit() and len(parts) > 1:
        local = parts[1]
    path = (row.get("path") or "").strip()
    dir_name = path.split("/")[-1] if path else ""
    return {
        "rec_index": rec,
        "bucketId": bid,
        "eventCount": int(ec),
        "creationTime": (row.get("startEpoch") or "").strip(),
        "localId": local,
        "bucketState": (row.get("state") or "").strip(),
        "dirName": dir_name,
    }


# ---------------------------------------------------------------------------
# run-file discovery + parsing
# ---------------------------------------------------------------------------

def discover_run(indexes, run_id=None):
    """(path, header_dict) of the run to verify, or (None, reason).

    With an explicit run_id: that file (must exist + be PRE). Otherwise:
    scan RUNS_DIR/*.tsv, keep files whose header indexes intersect the
    requested set AND that carry NO `# phase=VERIFIED` marker (incomplete),
    pick the LATEST by (run-id timestamp, mtime) — the operator never
    copies a run id around."""
    if not os.path.isdir(RUNS_DIR):
        return None, ("runs dir %s does not exist — no session-mode PRE "
                      "capture has ever run here (use | brcapture / the app "
                      "UI's session-mode flow first)" % RUNS_DIR)
    if run_id:
        if not NAME_RE.match(run_id):
            return None, ("invalid run_id '%s'" % run_id)
        path = os.path.join(RUNS_DIR, run_id + ".tsv")
        if not os.path.isfile(path):
            return None, "run file %s does not exist" % path
        hdr = read_run_header(path)
        if hdr is None:
            return None, "run file %s has no session-run header line" % path
        if "VERIFIED" in [m for m in phases_of(path)]:
            return None, ("run %s already carries phase=VERIFIED — pick the "
                          "next incomplete run or capture a new PRE" % run_id)
        return path, hdr
    cands = []
    try:
        entries = sorted(os.listdir(RUNS_DIR))
    except OSError as exc:
        return None, "runs dir %s unreadable (%s)" % (RUNS_DIR, exc.strerror)
    want = set(indexes)
    for name in entries:
        if not name.endswith(".tsv"):
            continue
        path = os.path.join(RUNS_DIR, name)
        hdr = read_run_header(path)
        if hdr is None:
            continue  # not a session run file — never guessed at
        if not want & set(hdr["indexes"].split(",")):
            continue
        if "VERIFIED" in phases_of(path):
            continue  # complete — auto-discovery skips it
        cands.append((hdr, path))
    if not cands:
        return None, ("no incomplete session run for indexes=%s in %s — run "
                      "| brcapture first (Start Migration view, session "
                      "mode) and the session rename before verifying"
                      % (",".join(indexes), RUNS_DIR))

    def sort_key(item):
        hdr, path = item
        # run ids sort lexicographically for the run_<UTCts>[_N] shape; the
        # mtime breaks ties for foreign id shapes.
        return (hdr["run_id"], os.path.getmtime(path) if os.path.exists(path) else 0)

    cands.sort(key=sort_key)
    return cands[-1][1], cands[-1][0]


def discover_pending_run():
    """v1.7.0 indexes=auto: (path, header_dict) of the LATEST run marked
    RENAMED but NOT VERIFIED, or (None, reason). PRE-only runs (rename not
    yet happened) are NEVER auto-verified — the comparison needs post-restart
    buckets. Same (run_id, mtime) ordering as discover_run / brpendingcount,
    so the gate's named run and this pick agree."""
    if not os.path.isdir(RUNS_DIR):
        return None, ("no pending renamed session run — runs dir %s does not "
                      "exist (nothing to auto-verify)" % RUNS_DIR)
    cands = []
    try:
        entries = sorted(os.listdir(RUNS_DIR))
    except OSError as exc:
        return None, "runs dir %s unreadable (%s)" % (RUNS_DIR, exc.strerror)
    for name in entries:
        if not name.endswith(".tsv"):
            continue
        path = os.path.join(RUNS_DIR, name)
        hdr = read_run_header(path)
        if hdr is None:
            continue
        ph = phases_of(path)
        if "RENAMED" not in ph or "VERIFIED" in ph:
            continue
        cands.append((hdr, path))
    if not cands:
        return None, ("no pending renamed session run in %s — nothing to "
                      "auto-verify (idle tick; runs are pending only between "
                      "the RENAMED marker and the VERIFIED marker)" % RUNS_DIR)
    cands.sort(key=lambda hp: (hp[0]["run_id"],
                               os.path.getmtime(hp[1])
                               if os.path.exists(hp[1]) else 0))
    return cands[-1][1], cands[-1][0]


def read_run_header(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            first = fh.readline()
    except OSError:
        return None
    m = RUN_HEADER_RE.match(first.rstrip("\n"))
    if not m:
        return None
    return {"version": m.group(1), "run_id": m.group(2), "phase": m.group(3),
            "indexes": m.group(4), "created": m.group(5)}


def phases_of(path):
    """The phase tokens carried by `# phase=<token> ...` marker lines (e.g.
    RENAMED, VERIFIED). Extracts the token AFTER `phase=` — NOT split()[1],
    which would keep the `phase=` prefix and never match a bare token."""
    out = []
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if line.startswith("# phase="):
                    rest = line[len("# phase="):].split()
                    if rest:
                        out.append(rest[0])
    except OSError:
        pass
    return out


def read_pre_rows(path):
    """PRE rows from the run file (8-column TSV; comment lines skipped).
    Rows without a numeric eventCount are honest skips."""
    rows = []
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.rstrip("\n")
                if not line or line.startswith("#"):
                    continue
                f = line.split("\t")
                if len(f) < 6 or not f[2].isdigit():
                    continue
                rows.append({
                    "rec_index": f[0], "bucketId": f[1],
                    "eventCount": int(f[2]), "creationTime": f[3],
                    "localId": f[4], "bucketState": f[5],
                    "pre_legacy": (f[6] if len(f) > 6 else "1"),
                    "dirName": (f[7] if len(f) > 7 else ""),
                })
    except OSError:
        return None
    return rows


def label_of(r):
    """v1.4.0's PARITY_DETAIL label rule: the dirName column when present;
    else the fallback identity <bucketId> (creationTime=<C>, localId=<L>)."""
    if r.get("dirName"):
        return r["dirName"]
    return "%s (creationTime=%s, localId=%s)" % (
        r["bucketId"], r["creationTime"], r["localId"])


def mark_verified(path, verdict, tallies):
    """Append the completion marker (the run is then COMPLETE; auto-
    discovery skips it). Best effort — a failed append is disclosed, the
    verdicts themselves are already written."""
    try:
        line = ("# phase=VERIFIED %s verdict=%s scoped=%d matched=%d "
                "mismatched=%d missing=%d note=%d by=brverify v%s pid=%d\n"
                % (datetime.datetime.now().astimezone().isoformat(
                    timespec="seconds"),
                   verdict, tallies["scoped"], tallies["matched"],
                   tallies["mismatched"], tallies["missing"],
                   tallies["note"], VERSION, os.getpid()))
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(line)
        return True
    except OSError:
        return False


def main():
    argv = sys.argv[1:]
    names, run_id = parse_indexes(argv)
    if not names:
        emit_csv(["status", "detail"],
                 [["refused", "no indexes selected — usage: | brverify "
                   "indexes=<index>[,<index>...] [run_id=<id>] (pipe the "
                   "POST dbinspect rows into this command) — or indexes=auto "
                   "(v1.7.0 automatic verify: latest RENAMED-unverified run)"]])
        sys.exit(0)
    # v1.7.0 indexes=auto — the saved-search auto-verify entry point.
    auto = names == ["auto"]
    if not auto and "auto" in names:
        emit_csv(["status", "detail"],
                 [["refused", "indexes=auto cannot combine with explicit index "
                   "names — use either auto (latest pending renamed run) or "
                   "the index csv"]])
        sys.exit(0)
    if auto and run_id:
        emit_csv(["status", "detail"],
                 [["refused", "indexes=auto discovers the pending run itself — "
                   "run_id= cannot combine with auto (use indexes=<csv> "
                   "run_id=<id> for an explicit run)"]])
        sys.exit(0)
    if not auto:
        for n in names:
            if not NAME_RE.match(n):
                emit_csv(["status", "detail"],
                         [["refused", "invalid index name '%s'" % n]])
                sys.exit(0)

    if auto:
        path, hdr = discover_pending_run()
    else:
        path, hdr = discover_run(names, run_id)
    if path is None:
        emit_csv(["status", "detail"], [["refused", hdr]])
        sys.exit(0)
    run_id = hdr["run_id"]
    if auto:
        names = [i for i in hdr["indexes"].split(",") if i]

    pre_rows = read_pre_rows(path)
    if pre_rows is None:
        emit_csv(["status", "detail"],
                 [["refused", "run file %s unreadable" % path]])
        sys.exit(0)
    if not pre_rows:
        emit_csv(["status", "detail"],
                 [["refused", "run file %s carries no PRE rows — nothing to "
                   "compare" % path]])
        sys.exit(0)

    raw_post, err = read_input_rows()
    if err:
        emit_csv(["status", "detail"], [["refused", err]])
        sys.exit(0)
    single = names[0] if len(names) == 1 else None
    post_rows = [r for r in (normalize(x, single) for x in raw_post) if r]
    if not post_rows:
        emit_csv(["status", "detail"],
                 [["refused", "POST dbinspect returned no usable bucket rows "
                   "(need bucketId + numeric eventCount per row) — the "
                   "comparison needs the POST side; check the pipeline shape"]])
        sys.exit(0)

    # ---- comparison (v1.4.0 compare_eventcount_snapshots scoping) ---------
    # PRE scope: pre_legacy=1; hot/active OUT of the aggregate scope (they
    # keep ingesting until the splunkd stop — session mode never rolls hot);
    # hot legacy buckets get the NOTE verdict instead (never FAIL). POST
    # side keyed by (rec_index, creationTime, localId); PRE-keys-only
    # iteration (new POST buckets never enter — live ingestion lands in
    # fresh buckets between the two snapshots).
    want = set(names)
    pre_scope = {}   # key -> {rows, count, label, state}
    post_map = {}    # key -> {count, label}
    for r in pre_rows:
        if r["rec_index"] not in want:
            continue
        if r["pre_legacy"] != "1":
            continue  # already GUIDed at PRE — never renamed, out of scope
        key = (r["rec_index"], r["creationTime"], r["localId"])
        e = pre_scope.setdefault(key, {"count": 0, "label": label_of(r),
                                       "row": r})
        e["count"] += r["eventCount"]
    for r in post_rows:
        key = (r["rec_index"], r["creationTime"], r["localId"])
        e = post_map.setdefault(key, {"count": 0, "label": label_of(r)})
        e["count"] += r["eventCount"]

    # per-index verdict rows, sorted by localId numeric then creationTime
    # numeric (v1.4.0's PARITY_DETAIL comparator)
    by_index = {}
    for key, e in pre_scope.items():
        idx = key[0]
        lst = by_index.setdefault(idx, [])
        lst.append((key, e))
    tallies = {"scoped": 0, "matched": 0, "mismatched": 0, "missing": 0,
               "note": 0}
    out_rows = []
    audit_ok = True
    per_index_verdicts = {}
    for idx in sorted(by_index):
        entries = by_index[idx]
        entries.sort(key=lambda ke: (int(ke[0][2]) if ke[0][2].isdigit() else 0,
                                     int(float(ke[0][1])) if _is_num(ke[0][1]) else 0))
        scoped_n = matched_n = mismatched_n = missing_n = note_n = 0
        sc_pre = sc_post = 0
        miss_details = []
        detail_lines = []   # (localId, creationTime, detail-string) pre-aggregate
        for key, e in entries:
            _idx, ct, lc = key
            row = e["row"]
            is_hot = row["bucketState"] in ("hot", "active")
            post = post_map.get(key)
            if is_hot:
                # NOTE verdict — never FAIL (contract): the count may
                # legitimately grow between PRE capture and the splunkd stop.
                note_n += 1
                if post:
                    delta = post["count"] - e["count"]
                    detail = ("%s eventcount=%d -> %s eventcount=%d "
                              "verdict=NOTE delta=%+d"
                              % (e["label"], e["count"], post["label"],
                                 post["count"], delta))
                else:
                    detail = ("%s eventcount=%d -> (absent at POST) "
                              "verdict=NOTE" % (e["label"], e["count"]))
            else:
                scoped_n += 1
                sc_pre += e["count"]
                if post is None:
                    missing_n += 1
                    detail = "%s eventcount=%d -> (absent at POST) verdict=MISSING" % (
                        e["label"], e["count"])
                    if len(miss_details) < 5:
                        miss_details.append("%s/%s" % (ct, lc))
                else:
                    sc_post += post["count"]
                    if post["count"] == e["count"]:
                        matched_n += 1
                        verdict = "MATCH"
                    else:
                        mismatched_n += 1
                        verdict = "MISMATCH"
                    detail = "%s eventcount=%d -> %s eventcount=%d verdict=%s" % (
                        e["label"], e["count"], post["label"], post["count"],
                        verdict)
            detail_lines.append((lc, ct, detail))
            if post is None:
                delta_str = "—"
            elif post["count"] == e["count"]:
                delta_str = "0"
            else:
                delta_str = "%+d" % (post["count"] - e["count"])
            out_rows.append([idx, e["label"], str(e["count"]),
                             (post["label"] if post else "(absent at POST)"),
                             (str(post["count"]) if post else "—"),
                             ("NOTE" if is_hot else
                              ("MISSING" if post is None else verdict)),
                             delta_str,
                             detail, run_id, "VERDICT"])
        if missing_n > 5:
            miss_details = miss_details[:5] + ["...+%d more" % (missing_n - 5)]

        # audit: PARITY_DETAIL lines FIRST (detail then summary — v1.4.0's
        # order), sorted by localId/creationTime (entries already sorted)
        for _lc, _ct, dline in detail_lines:
            if not audit("PARITY_DETAIL", idx, dline):
                audit_ok = False
        # aggregate verdict (v1.4.0's exact shapes)
        if missing_n > 0:
            agg = "PRE=%d POST=%d FAIL missing=%d detail=%s" % (
                sc_pre, sc_post, missing_n, ", ".join(miss_details))
            per_index_verdicts[idx] = "FAIL"
        elif sc_pre == sc_post:
            agg = "PRE=%d POST=%d PASS buckets=%d" % (sc_pre, sc_post, scoped_n)
            per_index_verdicts[idx] = "PASS"
        else:
            agg = "PRE=%d POST=%d FAIL delta=%d" % (sc_pre, sc_post,
                                                    sc_post - sc_pre)
            per_index_verdicts[idx] = "FAIL"
        if not audit("PARITY", idx, agg):
            audit_ok = False
        tallies["scoped"] += scoped_n
        tallies["matched"] += matched_n
        tallies["mismatched"] += mismatched_n
        tallies["missing"] += missing_n
        tallies["note"] += note_n

    # ---- v1.6.3 partial-capture guard (truncation incident backstop) ------
    # The run file's REQUESTED indexes (header indexes=) with ZERO PRE rows
    # mean the capture was partial (empty index or — pre-v1.6.3 — silent
    # maxinputs truncation). The rename half is filesystem-per-index, so such
    # an index may STILL have been renamed without any parity proof. Verdict:
    # FAIL with reason partial-capture, surfaced in the rows the UI renders.
    pre_idx_counts = {}
    for r in pre_rows:
        pre_idx_counts[r["rec_index"]] = pre_idx_counts.get(r["rec_index"], 0) + 1
    partial = [i for i in hdr["indexes"].split(",")
               if i and pre_idx_counts.get(i, 0) == 0]
    for idx in partial:
        post_n = sum(r["eventCount"] for r in post_rows if r["rec_index"] == idx)
        per_index_verdicts[idx] = "FAIL"
        agg = ("PRE=0 POST=%d FAIL partial-capture (index contributed 0 PRE "
               "rows — empty index or input truncation)" % post_n)
        if not audit("PARITY", idx, agg):
            audit_ok = False
        detail = ("partial-capture: index %s contributed 0 PRE rows (empty "
                  "index or input truncation) — the rename may still have "
                  "touched it; verdict FAIL, never PASS on a captured subset"
                  % idx)
        out_rows.append([idx, "(no PRE rows)", "0", "-", "-", "FAIL", "—",
                         detail, run_id, "VERDICT"])

    overall = "FAIL" if any(v == "FAIL" for v in per_index_verdicts.values()) \
        else "PASS"
    # PARITY TOTAL (v1.4.0 shape; scoped totals only). v1.4.0's scope filter is
    # `pre_legacy=1 AND state != hot AND state != active` (compare_eventcount_
    # snapshots' awk) — hot/active buckets are OUT of the aggregate AND out of
    # the grand total (their NOTE detail lines are emitted separately, never
    # folded into these sums). So this loop skips hot/active PRE keys, sums the
    # scoped PRE counts, and adds the POST count only for keys present at POST
    # (a MISSING bucket contributes its PRE count, never a POST one) — exactly
    # the per-index sc_pre/sc_post semantics, grand-totaled.
    tot_pre = tot_post = 0
    for key, e in pre_scope.items():
        if e["row"]["bucketState"] in ("hot", "active"):
            continue  # v1.4.0 scope: hot/active out of the aggregate
        post = post_map.get(key)
        tot_pre += e["count"]
        if post is not None:
            tot_post += post["count"]
    if not audit("PARITY TOTAL", "TOTAL", "PRE=%d POST=%d %s"
                 % (tot_pre, tot_post, overall)):
        audit_ok = False

    # completion marker + summary line
    if not mark_verified(path, overall, tallies):
        audit_ok = False
        sys.stderr.write("brverify: run file %s not appendable — VERIFIED "
                         "marker missing; the next brverify will re-discover "
                         "this run\n" % path)
    summary = ("run_id=%s indexes=%s scoped=%d matched=%d mismatched=%d "
               "missing=%d note=%d verdict=%s path=%s"
               % (run_id, ",".join(sorted(per_index_verdicts)),
                  tallies["scoped"], tallies["matched"], tallies["mismatched"],
                  tallies["missing"], tallies["note"], overall, path))
    if partial:
        summary += " partial_capture=%s" % ",".join(partial)
    if not audit("SESSION_VERIFY", "-", summary):
        audit_ok = False

    # v1.7.0 INDEX-RESIDENT PARITY: after the verdict rows, re-emit the POST
    # dbinspect rows of THIS run's indexes as phase=POST echo rows (same
    # header; the identity pair travels in detail — the canonical pipeline
    # tail collects them as bucket_roller:eventcount phase=POST, so the
    # Parity view's pairwise panel needs NO run file). Order: verdicts first
    # (the v1.4.0 row contract stays the leading shape), echoes after.
    run_indexes = set(i for i in hdr["indexes"].split(",") if i)
    for r in post_rows:
        if r["rec_index"] not in run_indexes:
            continue
        label = r["dirName"] or r["bucketId"]
        ident = ("bucketId=%s creationTime=%s localId=%s state=%s"
                 % (r["bucketId"], r["creationTime"], r["localId"],
                    r["bucketState"]))
        out_rows.append([r["rec_index"], label, "", label,
                         str(r["eventCount"]), "", "", ident, run_id, "POST"])

    emit_csv(["rec_index", "bucket", "pre_count", "post_bucket", "post_count",
              "verdict", "delta", "detail", "run_id", "phase"], out_rows)
    if not audit_ok:
        sys.stderr.write("brverify: one or more audit appends to %s failed — "
                         "verdict rows may be missing from the audit index\n"
                         % AUDIT_LOG)
    sys.exit(0)


def _is_num(s):
    try:
        float(s)
        return True
    except (TypeError, ValueError):
        return False


if __name__ == "__main__":
    main()