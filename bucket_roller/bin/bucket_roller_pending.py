#!/usr/bin/env python3
"""brpendingcount — v1.7.0 AUTO-VERIFY GATE (generating custom search command).

OWNER ORDER (2026-12-22, verbatim): "I WANT ONLY ONE BUTTON, AND IT HAS TO DO
ALL THE THINGS". The one red CTA captures PRE, spawns the detached session
rename and watches; the POST verify runs AUTOMATICALLY after the restart via
the scheduled search bucket_roller_auto_verify (default/savedsearches.conf,
every 5 minutes). This command is that search's cheap gate:

    | makeresults | eval pending=[| brpendingcount | return $pending]
    | where pending>0 | map search="<dbinspect pipeline> | brverify indexes=auto ..."

WHAT IT DOES: scans $SPLUNK_HOME/var/lib/bucket-roller/runs/*.tsv (plain file
reads — NO network, NO credential, NO dbinspect) and emits ONE row:

    pending,run_id,indexes
    <n>,<latest pending run_id or ->,<its indexes or ->

pending = the number of runs marked RENAMED but NOT VERIFIED (the rename
happened, the automatic verify has not completed yet). PRE-only runs (capture
done, rename not yet) are NOT pending — verifying before the rename would
compare against pre-restart buckets. VERIFIED runs are complete (idempotence:
the gate closes, the map search never runs, idle cost stays one file scan).

STALE WARN (honest, once per run): a RENAMED-unverified run whose RENAMED
marker is older than 30 minutes gets ONE audit WARN line (AUTO_VERIFY_STALE)
naming the run + the scheduler to check; a `# auto_verify_warned=` marker in
the run file keeps it once-per-run across ticks. The marker is NOT a phase
marker — discovery (sh + brverify) ignores it.

Output protocol: legacy CSV header + ONE row (the brstart precedent; no
outputheader=true). Stdlib only (csv, datetime, io, os, re, sys, time).
"""

import csv
import datetime
import io
import os
import re
import sys
import time

VERSION = "1.7.0"

# Lockstep with bucket_roller_capture.py / bucket_roller_verify.py /
# bucket_roller.sh's session_run_header_indexes().
RUN_HEADER_RE = re.compile(
    r"^#\s+bucket_roller\s+session\s+run\s+v(\S+)\s+run_id=(\S+)\s+"
    r"phase=(\S+)\s+indexes=(\S+)\s+created=(\S+)")

# `# phase=RENAMED <iso> by=bucket_roller.sh ...` (session_mark_run).
RENAMED_TS_RE = re.compile(r"^# phase=RENAMED (\S+)")

STALE_SECONDS = 1800   # 30 min — owner contract: honest WARN, never silent

_HERE = os.path.dirname(os.path.abspath(__file__))


def _resolve_splunk_home():
    env_home = os.environ.get("SPLUNK_HOME")
    if env_home and os.path.isdir(os.path.join(env_home, "etc")):
        return env_home
    derived = os.path.abspath(os.path.join(_HERE, "..", "..", "..", ".."))
    if derived != "/" and os.path.isdir(
            os.path.join(derived, "etc", "apps", "bucket_roller")):
        return derived
    return "/opt/splunk"


_SPLUNK_HOME = _resolve_splunk_home()
LOG_DIR = (os.environ.get("BUCKET_ROLLER_LOG_DIR")
           or os.path.join(_SPLUNK_HOME, "var", "log", "bucket_roller"))
AUDIT_LOG = (os.environ.get("BUCKET_ROLLER_AUDIT_LOG")
             or os.path.join(LOG_DIR, "bucket_roller_audit.log"))
RUNS_DIR = (os.environ.get("BUCKET_ROLLER_RUNS_DIR")
            or os.path.join(_SPLUNK_HOME, "var", "lib", "bucket-roller", "runs"))


def audit(action, index, detail):
    """One audit line in bin/bucket_roller.sh's exact schema (best effort)."""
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


def phases_of(path):
    """Phase tokens from `# phase=<token> ...` markers (lockstep with
    bucket_roller_verify.py's phases_of)."""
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


def renamed_epoch(path):
    """Epoch of the LAST `# phase=RENAMED <iso>` marker (mtime fallback when
    the timestamp is unparseable/absent). None when the file is unreadable."""
    ts = None
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                m = RENAMED_TS_RE.match(line)
                if m:
                    ts = m.group(1)
    except OSError:
        return None
    if ts:
        try:
            return datetime.datetime.fromisoformat(ts).timestamp()
        except ValueError:
            pass
    try:
        return os.path.getmtime(path)
    except OSError:
        return None


def already_warned(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if line.startswith("# auto_verify_warned="):
                    return True
    except OSError:
        pass
    return False


def mark_warned(path, run_id):
    """Once-per-run WARN marker (NOT a phase marker — discovery ignores it).
    Best effort: a failed append may repeat the WARN next tick (honest, never
    fatal)."""
    try:
        with open(path, "a", encoding="utf-8") as fh:
            fh.write("# auto_verify_warned=%s run_id=%s by=brpendingcount v%s\n"
                     % (datetime.datetime.now().astimezone().isoformat(
                            timespec="seconds"), run_id, VERSION))
        return True
    except OSError:
        return False


def scan_pending():
    """[(run_id, indexes_csv, path, renamed_epoch)] for RENAMED-unverified
    runs, sorted by (run_id, mtime) — the SAME ordering brverify's discovery
    uses, so the gate's named run and brverify indexes=auto's pick agree."""
    out = []
    if not os.path.isdir(RUNS_DIR):
        return out
    try:
        entries = sorted(os.listdir(RUNS_DIR))
    except OSError:
        return out
    for name in entries:
        if not name.endswith(".tsv"):
            continue
        path = os.path.join(RUNS_DIR, name)
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                first = fh.readline().rstrip("\n")
        except OSError:
            continue
        m = RUN_HEADER_RE.match(first)
        if not m:
            continue
        ph = phases_of(path)
        if "RENAMED" not in ph or "VERIFIED" in ph:
            continue
        out.append((m.group(2), m.group(4), path, renamed_epoch(path)))
    out.sort(key=lambda t: (t[0], os.path.getmtime(t[2])
                            if os.path.exists(t[2]) else 0))
    return out


def main():
    pending = scan_pending()
    now = time.time()
    for run_id, indexes, path, ep in pending:
        if ep is None or now - ep <= STALE_SECONDS or already_warned(path):
            continue
        age_min = int((now - ep) // 60)
        audit("AUTO_VERIFY_STALE", indexes.split(",")[0],
              "run_id=%s RENAMED %d min ago but still unverified — the "
              "automatic verify (saved search bucket_roller_auto_verify, "
              "every 5 min) has not completed it; check the scheduler is "
              "enabled and splunkd is up (index=bucket_roller "
              "action=SESSION_VERIFY / AUTO_VERIFY_STALE)" % (run_id, age_min))
        mark_warned(path, run_id)
    if pending:
        rid, idxs = pending[-1][0], pending[-1][1]
    else:
        rid, idxs = "-", "-"
    buf = io.StringIO()
    w = csv.writer(buf, lineterminator="\n")
    w.writerow(["pending", "run_id", "indexes"])
    w.writerow([len(pending), rid, idxs])
    sys.stdout.write(buf.getvalue())
    sys.stdout.flush()
    sys.exit(0)


if __name__ == "__main__":
    main()
