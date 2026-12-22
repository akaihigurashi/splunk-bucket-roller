#!/usr/bin/env python3
"""brcapture — v1.6.3 SESSION-MODE PRE capture (custom search command).

v1.6.3 (live customer truncation incident 2026-12-22): commands.conf
maxinputs is 0 (UNLIMITED) — the old 5000 cap silently truncated the
dbinspect pipeline and dropped a whole index from the proofs. Defense in
depth here: ONE index per run by design (multi-index argv REFUSED — owner
order post-incident), and any requested index that contributed 0 PRE rows
emits a WARN row + a SESSION_CAPTURE_WARN audit line; the run file header
records captured_indexes=<the indexes that actually contributed rows> so a
partial capture is never silent.

WHAT IT DOES: consumes the dbinspect rows of a search pipeline and writes
them to the run file under $SPLUNK_HOME/var/lib/bucket-roller/runs/
(<run_id>.tsv, 0600, splunk-writable), then emits the SAME rows enriched
with run_id/phase so the pipeline's trailing `| collect` indexes them as
sourcetype=bucket_roller:eventcount phase=PRE (v1.7.0 UNIFIED index-resident
parity contract — owner order: "PARITY DATA HAVE TO LIVE IN THE INDEX SO IT
DOESNT MATTER IF THE APP GETS REPLACED"; the pre-1.7.0 session_snapshot
sourcetype is read-only back-compat, the Parity view still renders its rows).
The run file stays as the discovery cache for the rename + verify halves.

WHY IT EXISTS (customer hard constraint): migration verification with ZERO
credentials — no credential files, no password env vars, no password CLI
flags in the UI flow. Every REST/search step runs as the LOGGED-IN Splunk
user's session: `| dbinspect` executes server-side as that user, so this
command only ever sees the rows splunkd hands it — it makes NO network call,
holds NO credential and needs NO sudo. The rename run (bin/bucket_roller.sh
--session) and the verify command (bucket_roller_verify.py / brverify) read
the run file this command writes; nothing else about the run_id has to be
tracked by anyone (brverify auto-discovers the latest incomplete run).

PIPELINE (the exact v1.4.0 dbinspect query as a search pipeline; rec_index
rides along because `collect` renames a result field named `index` on
metadata collision — the census rec_index pattern):

    | dbinspect index=<idx>
    | eval local=replace(bucketId,"^[^~]+~([0-9]+)~.*","\\1")
    | eval rec_index=mvindex(split(bucketId,"~"),0)
    | table rec_index,bucketId,startEpoch,local,eventCount,state,path
    | brcapture indexes=<idx> [run_id=<id>]
    | collect index=bucket_roller sourcetype=bucket_roller:eventcount

RUN FILE FORMAT (tab-delimited; the v1.4.0 eventcount row layout, byte for
byte — index, bucketId, eventCount, creationTime, localId, bucketState,
pre_legacy, dirName — so the verify comparison and every existing shape
stay identical):

    # bucket_roller session run v<version> run_id=<R> phase=PRE indexes=<csv> created=<iso> captured_indexes=<csv>
    # index\tbucketId\teventCount\tcreationTime\tlocalId\tbucketState\tpre_legacy\tdirName
    <index>\t<bucketId>\t<eventCount>\t<creationTime>\t<localId>\t<state>\t<pre_legacy>\t<dirName>
    ...
    # phase=RENAMED <iso> ...        <- appended by bucket_roller.sh --session
    # phase=VERIFIED <iso> ...       <- appended by brverify (run complete)

run_id: optional argument; generated as run_<UTC YYYYMMDDTHHMMSSZ> when
absent (a same-second collision gets a -2/-3/... suffix — the tool's
identifier is deterministic per invocation state, never operator-tracked).
The UI passes its own millisecond run_id so the status poll can name it;
either way brverify discovers runs by scanning the directory, NOT by id.

OUTPUT PROTOCOL (legacy-proven, same as brstart): CSV header line + rows,
NO blank line, commands.conf deliberately does NOT set outputheader=true.
Success emits the enriched data rows; a refusal emits ONE status row
(shape status,detail) and exits 0 — the refusal IS the report.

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

# Must mirror the row contract of bin/bucket_roller.sh's eventcount snapshots
# (transforms.conf br-extract-eventcount-row tolerates these shapes) and the
# discovery regex in bucket_roller_verify.py + bucket_roller.sh.
RUN_HEADER_RE = re.compile(
    r"^#\s+bucket_roller\s+session\s+run\s+v(\S+)\s+run_id=(\S+)\s+"
    r"phase=(\S+)\s+indexes=(\S+)\s+created=(\S+)")

# Mirrors bucket_name_has_guid() in bin/bucket_roller.sh (single source of
# truth lives there; this is the python-side copy — keep in sync).
GUID_RE = re.compile(
    r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-"
    r"[0-9A-Fa-f]{12}")

# bucketId shape: <index>~<localId>[~<guid>] (the guId segment is ABSENT on
# legacy GUID-less dirs — observed shape, same as v1.4.0's bucketId notes).
BUCKET_ID_RE = re.compile(r"^[A-Za-z0-9_.\-]+~[0-9]+(~[^,~\t]*)?$")

# Runtime paths (mirror bin/bucket_roller_start.py / bucket_roller.sh):
# SPLUNK_HOME resolution = sane explicit env wins (must contain etc/), else
# derive from this file's location (bin/ = <home>/etc/apps/bucket_roller/bin,
# four levels up; sanity: absolute, not "/", must contain etc/apps/
# bucket_roller), /opt/splunk the standard-install last resort.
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
# v1.5.0 session runs: splunk-writable dir OUTSIDE the app dir (runtime files
# under etc/apps are wiped on redeploy — house lesson) and outside any
# credential path. Dir 0700, run files 0600 (contract). Override for testing.
RUNS_DIR = (os.environ.get("BUCKET_ROLLER_RUNS_DIR")
            or os.path.join(_SPLUNK_HOME, "var", "lib", "bucket-roller", "runs"))


def emit_csv(header, rows):
    """Legacy CSV protocol: header line + data rows, NO blank line."""
    buf = io.StringIO()
    w = csv.writer(buf, lineterminator="\n")
    w.writerow(header)
    for r in rows:
        w.writerow(r)
    sys.stdout.write(buf.getvalue())
    sys.stdout.flush()


def refuse(detail):
    """One honest refusal row (the refusal IS the report); exit 0 so splunkd
    keeps the results — the brstart precedent."""
    emit_csv(["status", "detail"], [["refused", detail]])
    audit("SESSION_CAPTURE", "-", "REFUSED " + detail)
    sys.exit(0)


def audit(action, index, detail):
    """Append one audit line EXACTLY in bin/bucket_roller.sh's schema:
    epoch|ISO-timestamp|ACTION|index|detail (monitored into
    index=bucket_roller as sourcetype bucket_roller:audit). Best effort: a
    failed append emits nothing fatal (the command's own output is the
    report); the reason surfaces in the emitted rows instead."""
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
    """Collect index names from argv — mirrors bucket_roller_start.py:
    indexes=<csv> / index=<csv> / --indexes=<csv> / --index=<csv> plus the
    bare '-index <name>' pair style. Also picks up run_id=<id>."""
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
    # dedupe, first-seen order (brstart precedent)
    seen = []
    for n in names:
        if n not in seen:
            seen.append(n)
    return seen, run_id


# Mirrors validate_cli_indexes() in bin/bucket_roller.sh.
NAME_RE = re.compile(r"^[A-Za-z0-9_.\-]+$")
ALWAYS_EXCLUDE = ("_internaldb", "audit", "_metrics", "_introspection",
                  "_configtracker", "_telemetry")


def validate(name):
    if not NAME_RE.match(name):
        return ("invalid index name '%s' — allowed characters: letters, digits,"
                " underscore, dot, hyphen" % name)
    if name.startswith("_"):
        return ("invalid index name '%s' — leading underscore is reserved for"
                " Splunk internal indexes" % name)
    if name in ALWAYS_EXCLUDE:
        return ("index '%s' is in the always-exclude set and can never be"
                " migrated" % name)
    return None


def _strip_csc_metadata(lines):
    """Strip splunkd's legacy-CSC metadata block from the head of stdin.

    Lab-observed TRUTH (p1, Splunk 9.4.16, 2026-12-21 — brstdinprobe wire
    dump): splunkd prefixes the rows with `key:value` metadata lines
    (splunkVersion, allowStream, keywords, search, sid, realtime, preview,
    truncated), terminates the block with a BLANK line, and only then sends
    the data rows. The block must NEVER be parsed as data: the URL-encoded
    `search:` value can contain a literal "~" (the dbinspect query's own
    split(bucketId,"~") delimiter), which the no-header shape fallback would
    otherwise mistake for a bucketId column.

    Conservative: strip ONLY when the leading run of non-blank lines ALL look
    like `identifier:` AND a blank line terminates the run. Bare piped input
    (manual CLI tests without the block) is left untouched."""
    i = 0
    n = len(lines)
    while i < n and lines[i].strip() != "":
        if not re.match(r"^[A-Za-z][A-Za-z0-9_-]*:", lines[i]):
            return lines          # not a metadata block — leave everything
        i += 1
    if 0 < i < n and lines[i].strip() == "":
        return lines[i + 1:]      # metadata run + its terminating blank line
    return lines                  # no terminating blank line — leave as-is


def read_input_rows():
    """Parse the pipeline rows splunkd hands this command on stdin.

    Shape-tolerant on purpose: accepts CSV or TAB delimiters, with OR
    without a header line (header detection = a 'bucketId' column), quoted
    fields included. Without a header the bucketId column is located BY SHAPE
    (it contains "~"), so both the documented 7-col pipeline output (rec_index
    first) and a raw 6-col dbinspect (bucketId first, no rec_index) parse; the
    columns after bucketId are startEpoch, local, eventCount, state, path in
    both. Returns (rows, error) where rows are dicts with the raw field names
    mapped when a header exists."""
    try:
        data = sys.stdin.read()
    except OSError as exc:
        return [], "stdin unreadable: %s" % exc
    # splunkd prepends its metadata block (key:value lines + blank terminator)
    # — strip it BEFORE anything else touches the lines (see _strip_csc_metadata).
    lines = [l for l in _strip_csc_metadata(data.splitlines()) if l.strip() != ""]
    if not lines:
        return [], None  # zero rows is a legitimate (if useless) answer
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
            # Positional fallback (no header line). Locate the bucketId column
            # BY SHAPE (it contains "~" — "<index>~<local>[~guid]"): that makes
            # the parser robust to BOTH the documented 7-col pipeline output
            # (rec_index first) AND a raw 6-col dbinspect (bucketId first, no
            # rec_index) — the columns AFTER bucketId are identical in both
            # shapes: startEpoch, local, eventCount, state, path.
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
    """One input row -> the run-file/verdict record. Returns None for rows
    without a numeric eventCount (honest skip — never fabricate a count).
    Field derivations mirror take_eventcount_snapshot()'s awk in
    bin/bucket_roller.sh EXACTLY (localId from the `local` field or
    bucketId's 2nd segment; pre_legacy from the dbinspect path basename —
    empty path -> legacy=1, the conservative direction)."""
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
    pre_legacy = 1 if (not dir_name or not GUID_RE.search(dir_name)) else 0
    return {
        "rec_index": rec,
        "bucketId": bid,
        "eventCount": int(ec),
        "creationTime": (row.get("startEpoch") or "").strip(),
        "localId": local,
        "bucketState": (row.get("state") or "").strip(),
        "pre_legacy": pre_legacy,
        "dirName": dir_name,
    }


def ensure_runs_dir():
    """Dir 0700, splunk-writable by construction (this command runs as the
    splunk user under splunkd). Best effort; failures surface as refusals."""
    try:
        os.makedirs(RUNS_DIR, mode=0o700, exist_ok=True)
        os.chmod(RUNS_DIR, 0o700)
        return None
    except OSError as exc:
        return ("runs dir %s not usable by user %s (%s) — the session-mode "
                "run file cannot be written" % (RUNS_DIR, os.getuid(),
                                                exc.strerror))


def make_run_id(run_id):
    """Explicit run_id wins (validated for filename safety); otherwise
    run_<UTC ts> with a -2/-3/... collision suffix."""
    if run_id:
        if not NAME_RE.match(run_id):
            return None, ("invalid run_id '%s' — allowed characters: letters,"
                          " digits, underscore, dot, hyphen" % run_id)
        return run_id, None
    base = "run_" + time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
    cand = base
    n = 2
    while os.path.exists(os.path.join(RUNS_DIR, cand + ".tsv")):
        cand = "%s-%d" % (base, n)
        n += 1
    return cand, None


def is_verified(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if line.startswith("# phase=VERIFIED"):
                    return True
    except OSError:
        pass
    return False


def write_run_file(path, run_id, indexes, rows, captured):
    """(re)write the run file: header + column comment + 8-column TSV rows.
    Mode 0600 (contract: splunk-writable, never group/world). An existing
    UNVERIFIED file is REPLACED (re-capture of the same run_id refreshes the
    PRE rows); a VERIFIED one is never touched (the caller refuses first).
    v1.6.3: the header carries captured_indexes=<csv of indexes that actually
    contributed rows> — the truncation-incident marker (requested vs captured
    is auditable from the file alone)."""
    header = ("# bucket_roller session run v%s run_id=%s phase=PRE "
              "indexes=%s created=%s captured_indexes=%s" % (
                  VERSION, run_id, ",".join(indexes),
                  datetime.datetime.now().astimezone().isoformat(
                      timespec="seconds"),
                  ",".join(captured) if captured else "-"))
    cols = ("# index\tbucketId\teventCount\tcreationTime\tlocalId"
            "\tbucketState\tpre_legacy\tdirName")
    buf = io.StringIO()
    buf.write(header + "\n")
    buf.write(cols + "\n")
    for r in rows:
        buf.write("\t".join([
            r["rec_index"], r["bucketId"], str(r["eventCount"]),
            r["creationTime"], r["localId"], r["bucketState"],
            str(r["pre_legacy"]), r["dirName"]]) + "\n")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(buf.getvalue())
    os.chmod(path, 0o600)


def main():
    argv = sys.argv[1:]
    names, run_id = parse_indexes(argv)
    if not names:
        refuse("no indexes selected — usage: | brcapture indexes=<index>"
               " [run_id=<id>] (the dbinspect rows must arrive on stdin: pipe"
               " the v1.4.0 dbinspect query into this command)")
    # v1.6.3 SINGLE-INDEX ENFORCEMENT (owner order post-truncation-incident:
    # "only allow the migration of ONE index at a time"). Server-side guard —
    # the UI is single-select, but SPL can still pipe a csv: refuse it here.
    if len(names) > 1:
        refuse("one index per run by design since v1.6.3 — run indexes"
               " sequentially (capture, rename, verify one index at a time);"
               " got indexes=%s" % ",".join(names))
    for n in names:
        reason = validate(n)
        if reason:
            refuse(reason)

    err = ensure_runs_dir()
    if err:
        refuse(err)

    raw_rows, err = read_input_rows()
    if err:
        refuse(err)
    single = names[0] if len(names) == 1 else None
    rows = [r for r in (normalize(x, single) for x in raw_rows) if r]
    if not rows:
        refuse("dbinspect returned no usable bucket rows (need bucketId + "
               "numeric eventCount per row) — nothing captured; check the "
               "pipeline shape (| dbinspect index=... | table ... | brcapture)")

    # v1.6.3 zero-contribution guard (truncation incident): a requested index
    # that contributed NO rows is a WARN, never a silent pass — the run file
    # header records captured_indexes and brverify FAILs such runs
    # (partial-capture). With maxinputs=0 this should only fire on an empty
    # index or a pipeline/index mismatch — both deserve the loud row.
    contributed = sorted({r["rec_index"] for r in rows})
    zero = [n for n in names if n not in contributed]

    run_id, err = make_run_id(run_id)
    if err:
        refuse(err)
    path = os.path.join(RUNS_DIR, run_id + ".tsv")
    if os.path.exists(path) and is_verified(path):
        refuse("run file %s already carries phase=VERIFIED — a verified run "
               "is never overwritten; capture again with a new run_id" % path)

    try:
        write_run_file(path, run_id, names, rows, contributed)
    except OSError as exc:
        refuse("run file %s not writable (%s)" % (path, exc.strerror))

    # Audit trail (schema identical to bin/bucket_roller.sh's audit()):
    # one SESSION_CAPTURE line per index. A failed append is NOT fatal — the
    # emitted rows are the command's report; name the failure in them.
    audit_ok = all(audit("SESSION_CAPTURE", r["rec_index"],
                         "run_id=%s phase=PRE rows=%d path=%s"
                         % (run_id, len(rows), path))
                   for r in {(r["rec_index"]): r for r in rows}.values())
    # (the dict comprehension de-dupes by index; audit() call order is
    # deterministic — one line per distinct index)

    header = ["run_id", "phase", "rec_index", "bucketId", "creationTime",
              "localId", "eventCount", "bucketState", "pre_legacy", "dirName"]
    out = [[run_id, "PRE", r["rec_index"], r["bucketId"], r["creationTime"],
            r["localId"], str(r["eventCount"]), r["bucketState"],
            str(r["pre_legacy"]), r["dirName"]] for r in rows]
    # v1.6.3: one WARN row + one SESSION_CAPTURE_WARN audit line per requested
    # index that contributed 0 PRE rows. The WARN row rides the SAME column
    # contract (phase=WARN, message in dirName) so `collect` indexes it and
    # the UI results table shows it — never a silent pass.
    for n in zero:
        msg = ("index %s contributed 0 PRE rows (empty index or input "
               "truncation)" % n)
        audit("SESSION_CAPTURE_WARN", n, "run_id=%s phase=PRE %s path=%s"
              % (run_id, msg, path))
        out.append([run_id, "WARN", n, "", "", "", "0", "", "", msg])
        sys.stderr.write("brcapture: WARN %s\n" % msg)
    emit_csv(header, out)
    if not audit_ok:
        # honest disclosure on the success shape is impossible (columns are
        # fixed) — the refusal-shaped note goes to stderr for the job log.
        sys.stderr.write("brcapture: audit append to %s failed — SESSION_"
                         "CAPTURE lines may be missing from the audit index\n"
                         % AUDIT_LOG)
    sys.exit(0)


if __name__ == "__main__":
    main()