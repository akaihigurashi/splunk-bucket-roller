#!/usr/bin/env python3
# brstart — custom search command (CSC) launcher for v1.3.2.
#
# WHAT IT DOES: validates the requested indexes, refuses if another run is in
# progress or the sudo prerequisite is missing, then spawns
#   sudo -n /opt/splunk/etc/apps/bucket_roller/bin/bucket_roller.sh \
#       --yes --indexes <csv>
# DETACHED (new session, stdin </dev/null, stdout+stderr appended to the
# launcher log under Splunk's own var tree ($SPLUNK_HOME/var/log/
# bucket_roller/bucket_roller_launcher.log by default) — OUTSIDE the app dir:
# runtime files under etc/apps are wiped on redeploy; splunk-user writable by
# construction on hardened hosts) and prints ONE honest status line:
#   launched:<details>  or  refused:<reason>
# It never migrates anything itself and holds no mock data.
#
# WHY A PYTHON FILE (live-verified on the legacy app line, Splunk 9.2.1):
# splunkd will NOT exec an extension-less bash custom search command from an
# app's bin/ (even a `#!/bin/sh; exit 0` probe leaves zero side effects,
# "error code 1"). It DOES exec a `type = python` stanza with a `.py`
# filename. commands.conf mirrors the legacy-proven stanza shape.
#
# ARGV CONTRACT (live-verified on the legacy app line): splunkd executes app
# bin/ scripts as the `splunk` user WITH THE COMMAND'S ARGUMENTS AS argv, so
# `| brstart indexes=a,b` arrives as sys.argv[1:] == ["indexes=a,b"].
#
# OUTPUT PROTOCOL (legacy-proven, Splunk 9.2.1): the legacy custom search
# command protocol is CSV; the command emits a header line + data rows (no
# blank line) and commands.conf deliberately does NOT set outputheader=true
# (that documented form swallows single-row output on that build). splunkd
# uses the first line as column names.
#
# SPL usage:  | brstart indexes=web,os
#             | brstart index=web --index os   (both spellings)
#
# Stdlib only (csv, io, os, re, subprocess, sys) — same dependency spirit as the
# bash tool (bash/coreutils/curl/flock; no jq, no pip).

import csv
import io
import os
import re
import subprocess
import sys

VERSION = "1.3.2"

# Runtime paths (v1.3.2): all runtime files live under Splunk's own var tree
# ($SPLUNK_HOME/var/log/bucket_roller by default) — splunk-user accessible by
# construction on hardened hosts. Mirrors bin/bucket_roller.sh: the
# SPLUNK_HOME / BUCKET_ROLLER_LOG_DIR / BUCKET_ROLLER_LOCK env overrides keep
# working exactly as before. The app ships to /opt/splunk/etc/apps on every
# instance; the CSC resolves its own location so a non-standard SPLUNK_HOME
# still works for the script path, with the standard path as the documented
# fallback.
_HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(_HERE, "bucket_roller.sh")
_SPLUNK_HOME = os.environ.get("SPLUNK_HOME") or "/opt/splunk"
LOG_DIR = (os.environ.get("BUCKET_ROLLER_LOG_DIR")
           or os.path.join(_SPLUNK_HOME, "var", "log", "bucket_roller"))
LAUNCHER_LOG = os.path.join(LOG_DIR, "bucket_roller_launcher.log")
# Must mirror the script's LOCK_FILE default ($LOG_DIR/bucket_roller.lock) —
# the launcher tests the SAME lock the script holds.
LOCK_FILE = (os.environ.get("BUCKET_ROLLER_LOCK")
             or os.path.join(LOG_DIR, "bucket_roller.lock"))

# Must mirror ALWAYS_EXCLUDE in bin/bucket_roller.sh (single source of truth
# lives in the script; this list is the launcher-side copy — keep in sync).
ALWAYS_EXCLUDE = ("_internaldb", "audit", "_metrics", "_introspection",
                  "_configtracker", "_telemetry")

# Index-name rule: mirrors validate_cli_indexes() in bin/bucket_roller.sh.
NAME_RE = re.compile(r"^[A-Za-z0-9_.-]+$")
GUID_SUFFIX_RE = re.compile(
    r"_[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")


def emit(status, detail):
    """One honest status line in the legacy CSV protocol (header + row)."""
    buf = io.StringIO()
    w = csv.writer(buf, lineterminator="\n")
    w.writerow(["status", "detail"])
    w.writerow([status, detail])
    sys.stdout.write(buf.getvalue())
    sys.stdout.flush()


def refuse(reason):
    emit("refused", reason)
    sys.exit(0)  # the refusal IS the report; exit 0 so splunkd keeps results


def parse_indexes(argv):
    """Collect index names from argv: indexes=<csv> / index=<csv> /
    --indexes=<csv> / --index=<csv>, plus bare '-index <name>' style pairs."""
    names = []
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
        i += 1
    return names


def validate(name):
    """Mirror of the script's validate_cli_indexes rules. Returns None if OK,
    else the refusal reason."""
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


def lock_busy():
    """True if the script's whole-run lock is held. The lock file only exists
    once the script has run at least once (it creates it 0666); a missing
    file means no run is in progress. Returns (busy, reason_if_test_failed)."""
    if not os.path.exists(LOCK_FILE):
        return False, None
    try:
        # flock(1) from util-linux: same tool the script itself uses. The file
        # is mode 0666 (script-created) so the splunk user can open it.
        rc = subprocess.call(["flock", "-n", LOCK_FILE, "true"],
                             stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, timeout=10)
    except FileNotFoundError:
        return False, ("flock (util-linux) not available — cannot test the run"
                       " lock at %s" % LOCK_FILE)
    except subprocess.TimeoutExpired:
        return False, "lock test timed out (%s)" % LOCK_FILE
    if rc != 0:
        return True, None
    return False, None


def main():
    argv = sys.argv[1:]

    names = parse_indexes(argv)
    if not names:
        refuse("no indexes selected — usage: | brstart"
               " indexes=<index>[,<index>...]")

    # Dedupe, first-seen order.
    seen = []
    for n in names:
        if n not in seen:
            seen.append(n)
    names = seen

    for n in names:
        reason = validate(n)
        if reason:
            refuse(reason)

    # Refuse if another run is in progress (test the script's lock).
    busy, test_fail = lock_busy()
    if test_fail:
        refuse(test_fail)
    if busy:
        refuse("another bucket_roller run is in progress (lock %s held) —"
               " one run at a time" % LOCK_FILE)

    # The script must exist and be executable at the resolved path.
    if not (os.path.isfile(SCRIPT) and os.access(SCRIPT, os.X_OK)):
        refuse("migration script not found or not executable: %s" % SCRIPT)

    # Launcher log: OUTSIDE the app dir (house lesson: runtime files under
    # etc/apps are wiped on redeploy) and under Splunk's own var tree
    # (v1.3.2: splunk-user writable by construction). The splunk user must be
    # able to append to it; a missing/unwritable dir or file is a loud refusal,
    # never a silent drop of the run's console output.
    try:
        # v1.3.2: create the runtime dir when missing so a FIRST-EVER UI
        # launch works before any root run happened (the script's own startup
        # fixes ownership to splunk:splunk 0755 on every run anyway).
        os.makedirs(LOG_DIR, exist_ok=True)
        log_fd = os.open(LAUNCHER_LOG,
                         os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o666)
    except OSError as exc:
        refuse("launcher log %s not writable by user splunk (%s) — the runtime"
               " dir %s must exist and be splunk-writable (the migration script"
               " creates it 0755 splunk:splunk on its first root run; see README"
               " 'Start migration from the UI')" % (LAUNCHER_LOG, exc.strerror,
                                                    LOG_DIR))

    # sudo prerequisite, probed with the EXACT command shape the spawn uses
    # (--version is side-effect-free: it exits before any log/lock/mutation).
    # A non-NOPASSWD or missing sudoers entry fails this probe loudly.
    try:
        probe = subprocess.run(["sudo", "-n", SCRIPT, "--version"],
                               capture_output=True, text=True, timeout=15)
    except FileNotFoundError:
        os.close(log_fd)
        refuse("sudo not available for user splunk — required to run the"
               " migration script as root")
    except subprocess.TimeoutExpired:
        os.close(log_fd)
        refuse("sudo probe timed out (sudo -n %s --version)" % SCRIPT)
    if probe.returncode != 0:
        os.close(log_fd)
        err = (probe.stderr or "").strip() or "no passwordless sudo for splunk"
        refuse("sudo prerequisite missing (%s) — add this exact line via"
               " visudo (README 'Start migration from the UI'):"
               " splunk ALL=(root) NOPASSWD: %s" % (err, SCRIPT))
    tool_version = (probe.stdout or "").strip() or "version unknown"

    # Spawn detached: setsid + nohup + sudo -n, stdin </dev/null,
    # stdout+stderr >> launcher log. start_new_session=True is setsid(2) for
    # the intermediate process; the setsid(1)/nohup binaries in the argv keep
    # the literal proven shape and add SIGHUP immunity on top. The script's
    # own flock is the authority on overlapping starts — a race lost here
    # surfaces as a refusal in the launcher log, never two concurrent runs.
    try:
        proc = subprocess.Popen(
            ["setsid", "nohup", "sudo", "-n", SCRIPT,
             "--yes", "--indexes", ",".join(names)],
            stdin=subprocess.DEVNULL,
            stdout=log_fd,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            close_fds=True)
    except OSError as exc:
        os.close(log_fd)
        # v1.3.1 (review MINOR): a refusal IS the report — emit the honest CSV
        # row and exit 0 like every other refusal path, so splunkd keeps the
        # results and the UI shows the reason instead of "did not finish".
        refuse("spawn failed: %s" % exc)
    os.close(log_fd)  # the child inherited the fd; the run keeps appending

    emit("launched",
         "indexes=%s · tool %s via sudo -n probe · detached run started;"
         " console output: %s · watch the status panel below (audit log)"
         % (",".join(names), tool_version, LAUNCHER_LOG))
    sys.exit(0)


if __name__ == "__main__":
    main()