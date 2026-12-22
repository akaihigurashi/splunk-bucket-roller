#!/usr/bin/env python3
# brstart — custom search command (CSC) launcher for v1.7.0.
#
# WHAT IT DOES: validates the requested indexes, refuses if another run is in
# progress or the script is not runnable, then spawns
#   setsid nohup /opt/splunk/etc/apps/bucket_roller/bin/bucket_roller.sh \
#       --yes --indexes <csv> [--session]
# DETACHED (new session, stdin </dev/null, stdout+stderr appended to the
# launcher log under Splunk's own var tree ($SPLUNK_HOME/var/log/
# bucket_roller/bucket_roller_launcher.log by default) — OUTSIDE the app dir:
# runtime files under etc/apps are wiped on redeploy; splunk-user writable by
# construction on hardened hosts) and prints ONE honest status line:
#   launched:<details>  or  refused:<reason>
# It never migrates anything itself and holds no mock data.
#
# v1.5.0 — SESSION MODE (zero credentials): `| brstart indexes=<csv>
# mode=session` spawns the script with --session — the rename-only half of
# the UI flow: NO REST, NO credential resolution, NO hot roll (the script
# audits ROLL_HOT_SKIPPED_SESSION; hot buckets reopen on restart and new
# buckets get the peer GUID natively), usual audited renames + splunkd
# stop/restart. The PRE capture (| brcapture, as the logged-in user's
# session) and the POST verify (| brverify) bracket this run; the script
# discovers/marks the session run files itself — no run_id is ever tracked by
# the operator. mode=full (the default, and the spelling v1.4.0 accepted)
# keeps EXACTLY the v1.4.0 behaviour.
#
# v1.4.0 — ROOT-OPTIONAL: the spawn runs the script DIRECTLY as the current
# user (splunk under splunkd) — no sudo, no sudoers entry required (customer
# constraint: the operator cannot authenticate as root on customer indexers).
# The script auto-detects the mode: as splunk it downgrades root-posture
# steps with CHOWN_WARN audit lines (see README 'Running without root
# (customer mode)'). A sudoers NOPASSWD line remains OPTIONAL — only for
# installs that deliberately want the full root posture from the UI.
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
#             | brstart indexes=web mode=session   (v1.5.0 zero-credential
#               rename-only half; mode=full is the default = v1.4.0 behaviour)
#
# Stdlib only (csv, io, os, pwd, re, subprocess, sys) — same dependency spirit as the
# bash tool (bash/coreutils/curl/flock; no jq, no pip).

import csv
import datetime
import io
import os
import pwd
import re
import subprocess
import sys

VERSION = "1.7.0"

# v1.7.0 FULL-MODE PARITY GUARD (owner safety demand, verbatim: "ITS NOT TINY
# COSMETIC IF WHEN I USE THE BIG RED BUTTON I LOSE THE DATA I NEED = THE
# PARITY"). Full mode produces parity ONLY via management-credential REST
# snapshots; in zero-credential posture it would migrate (and roll hot)
# WITHOUT parity proofs — silent loss of the deliverable. So mode=full is
# REFUSED before any spawn unless LOCAL management credentials are available:
# env SPLUNK_MGMT_USER + SPLUNK_MGMT_PASS, or an explicitly stored LOCAL
# credential file (BUCKET_ROLLER_CONF / /etc/bucket-roller.conf /
# $SPLUNK_HOME/var/lib/bucket-roller/credentials.conf — the script's own
# resolution precedence, mirrored here). The app-stored CM credential does
# NOT count for local parity. mode=session is unchanged; the credentialed
# v1.4.0 CLI path is unchanged (additive-only). Since v1.7.0 the UI's ONE
# button is the session flow — full mode stays CLI-only.
FULL_MODE_REFUSAL = (
    "full mode parity requires management credentials; in zero-credential "
    "posture use the session flow (Capture PRE + Verify) for parity proofs — "
    "full mode would migrate without parity")


def _cred_file_value(path, key):
    """Mirror of bin/bucket_roller.sh's cred_file_value(): KEY=VALUE lines,
    last match wins, surrounding whitespace/CR stripped, # comments never
    match. The VALUE is returned but NEVER logged."""
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            lines = fh.readlines()
    except OSError:
        return ""
    pat = re.compile(r"^[ \t]*%s[ \t]*=(.*)$" % re.escape(key))
    val = ""
    for line in lines:
        m = pat.match(line.rstrip("\n"))
        if m:
            val = m.group(1).rstrip("\r").strip()
    return val


def parity_creds_available():
    """True when LOCAL management user+pass are resolvable exactly the way
    bin/bucket_roller.sh resolves them: env > /etc-style credential file
    (BUCKET_ROLLER_CONF override) > var-lib credential file. Both keys must
    be non-empty in ONE precedence chain per key (the script folds per key).
    CM credentials (env CM_* / app-stored) never count for local parity."""
    user = os.environ.get("SPLUNK_MGMT_USER") or ""
    pw = os.environ.get("SPLUNK_MGMT_PASS") or ""
    etc_path = os.environ.get("BUCKET_ROLLER_CONF") or "/etc/bucket-roller.conf"
    var_path = os.path.join(_SPLUNK_HOME, "var", "lib", "bucket-roller",
                            "credentials.conf")
    if not user:
        user = (_cred_file_value(etc_path, "SPLUNK_MGMT_USER")
                or _cred_file_value(var_path, "SPLUNK_MGMT_USER"))
    if not pw:
        pw = (_cred_file_value(etc_path, "SPLUNK_MGMT_PASS")
              or _cred_file_value(var_path, "SPLUNK_MGMT_PASS"))
    return bool(user and pw)

# Runtime paths (v1.3.2/v1.4.0): all runtime files live under Splunk's own var
# tree ($SPLUNK_HOME/var/log/bucket_roller by default) — splunk-user accessible
# by construction on hardened hosts. Mirrors bin/bucket_roller.sh: the
# BUCKET_ROLLER_LOG_DIR / BUCKET_ROLLER_LOCK env overrides keep working exactly
# as before. SPLUNK_HOME resolution mirrors the script's v1.4.0 m2 precedence:
# a sane explicit env value WINS (must contain etc/ — v1.3.2 precedence);
# otherwise DERIVE from this file's own location (bin/ is always
# <SPLUNK_HOME>/etc/apps/bucket_roller/bin — four levels up), with the stricter
# derivation sanity (absolute, not "/", must contain etc/apps/bucket_roller);
# /opt/splunk stays the standard-install last resort.
_HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(_HERE, "bucket_roller.sh")


def _resolve_splunk_home():
    """Resolve SPLUNK_HOME with the v1.3.2 precedence (v1.4.0 m2): a sane
    explicit env value wins (must contain etc/); otherwise derive from this
    file's location — derivation sanity requires etc/apps/bucket_roller and
    rejects a '/' clamp; /opt/splunk is the standard-install last resort."""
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


def parse_mode(argv):
    """v1.5.0: mode=<full|session> / --mode=<...> token (default full = the
    v1.4.0 behaviour). Returns (mode, reason_if_invalid)."""
    mode = "full"
    i = 0
    while i < len(argv):
        tok = argv[i]
        val = None
        for prefix in ("mode=", "--mode="):
            if tok.startswith(prefix):
                val = tok[len(prefix):].strip().lower()
                break
        if val is not None:
            if val not in ("full", "session"):
                return None, ("invalid mode '%s' — allowed: full (default, "
                              "v1.4.0 behaviour) or session (v1.5.0 zero-"
                              "credential rename-only half)" % val)
            mode = val
        i += 1
    return mode, None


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

    # v1.5.0: session vs full mode (default full = v1.4.0 behaviour).
    mode, mode_reason = parse_mode(argv)
    if mode_reason:
        refuse(mode_reason)

    # v1.6.3 SINGLE-INDEX ENFORCEMENT (owner order post-truncation-incident:
    # "only allow the migration of ONE index at a time"). SERVER-side guard —
    # do not trust the UI: mode=session with a multi-index csv is refused.
    # mode=full (the v1.4.0 CLI path) keeps EXACTLY its old behaviour.
    if mode == "session" and len(names) > 1:
        refuse("one index per run by design since v1.6.3 — run indexes"
               " sequentially (capture, rename, verify one index at a time);"
               " got indexes=%s" % ",".join(names))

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

    # v1.7.0 FULL-MODE PARITY GUARD (owner safety demand): refuse BEFORE any
    # spawn/log/probe when local management credentials are absent — full
    # mode would migrate + roll hot WITHOUT parity proofs. mode=session and
    # the credentialed CLI path are untouched (additive-only).
    if mode == "full" and not parity_creds_available():
        refuse(FULL_MODE_REFUSAL)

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
               " creates/fixes it on every run; see README 'Start migration"
               " from the UI' and 'Running without root (customer mode)')"
               % (LAUNCHER_LOG, exc.strerror, LOG_DIR))

    # v1.4.0: mode note in the launcher log — ONE line per launch naming the
    # user/mode the run will execute in (root posture vs unprivileged
    # customer mode). The spawn itself no longer involves sudo at all.
    try:
        _run_user = pwd.getpwuid(os.getuid()).pw_name
    except (KeyError, ImportError):
        _run_user = "uid=%d" % os.getuid()
    if os.getuid() == 0:
        _mode_note = "running as root (root posture)"
    else:
        _mode_note = ("running unprivileged as %s (customer mode — no sudo;"
                      " root-posture steps downgrade with CHOWN_WARN audit"
                      " lines)" % _run_user)
    # v1.5.0: session mode spawns the script with --session (rename-only,
    # zero credentials); full mode keeps the exact v1.4.0 argv.
    _spawn_argv = ["setsid", "nohup", SCRIPT,
                   "--yes", "--indexes", ",".join(names)]
    if mode == "session":
        _spawn_argv.append("--session")
    _mode_label = ("session mode (zero credentials — rename-only half; PRE "
                   "capture via | brcapture, verify via | brverify)"
                   if mode == "session" else "full mode (v1.4.0 behaviour)")
    try:
        os.write(log_fd, ("[%s] launcher v%s: %s — %s — spawning %s directly\n"
                          % (datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
                             VERSION, _mode_note, _mode_label, SCRIPT)).encode())
    except OSError:
        pass  # the note is best-effort; never fails the launch

    # Direct --version pre-probe (v1.4.0: NO sudo — the script runs as the
    # current user). --version is side-effect-free: it exits before any
    # log/lock/mutation. A failure here means the script is not runnable by
    # this user — refuse loudly instead of spawning something that will die
    # in the launcher log.
    try:
        probe = subprocess.run([SCRIPT, "--version"],
                               capture_output=True, text=True, timeout=15)
    except FileNotFoundError:
        os.close(log_fd)
        refuse("migration script not executable for user %s (%s)"
               % (_run_user, SCRIPT))
    except subprocess.TimeoutExpired:
        os.close(log_fd)
        refuse("script pre-probe timed out (%s --version)" % SCRIPT)
    if probe.returncode != 0:
        os.close(log_fd)
        err = (probe.stderr or "").strip() or "non-zero exit"
        refuse("migration script pre-probe failed (%s) — is %s present and"
               " executable? (%s --version: %s)" % (err, SCRIPT, SCRIPT, err))
    tool_version = (probe.stdout or "").strip() or "version unknown"

    # Spawn detached: setsid + nohup + the script DIRECTLY (v1.4.0: no sudo —
    # root is optional; the script auto-detects its mode), stdin
    # </dev/null, stdout+stderr >> launcher log. start_new_session=True is
    # setsid(2) for the intermediate process; the setsid(1)/nohup binaries in
    # the argv keep the literal proven shape and add SIGHUP immunity on top.
    # The script's own flock is the authority on overlapping starts — a race
    # lost here surfaces as a refusal in the launcher log, never two
    # concurrent runs.
    # v1.4.0 (p1 clicktest 2026-12-21): splunkd's environ carries LD_LIBRARY_PATH
    # pointing at /opt/splunk/lib (bundled old OpenLDAP libs) — inherited through
    # this chain, every system curl in the script died at the dynamic linker
    # ("liblber.so.2: version `OPENLDAP_2.200' not found" -> curl rc=1; parity/
    # roll-hot/CM-check degraded). Sanitize ALL LD_* dynamic-linker vars out.
    # (SSH/CLI-dispatched runs have a clean env and were unaffected.)
    _spawn_env = {k: v for k, v in os.environ.items()
                  if not k.startswith("LD_")}
    try:
        proc = subprocess.Popen(
            _spawn_argv,
            env=_spawn_env,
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
         "indexes=%s · %s · tool %s · %s · detached run started;"
         " console output: %s · watch the status panel below (audit log)"
         % (",".join(names), _mode_label, tool_version, _mode_note, LAUNCHER_LOG))
    sys.exit(0)


if __name__ == "__main__":
    main()