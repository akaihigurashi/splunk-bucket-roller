#!/usr/bin/env python3
"""brprobe — v1.6.3 INGESTION PROBE (custom search command).

WHAT IT DOES: a zero-credential end-to-end SELF-TEST of the audit-ingestion
path — file -> inputs.conf monitor stanza -> index=bucket_roller -> visible
in search. The customer trap it proves/repairs: on a production peer with
SPLUNK_HOME=/u01/splunk, the shipped default/inputs.conf still monitors the
PACKAGED default /opt/splunk/var/log/bucket_roller/* (a path that does not
exist there), so nothing is ingested. The tool's self-heal (bucket_roller.sh
write_inputs_override) regenerates local/inputs.conf for the resolved dir —
but ONLY when the script RUNS. Before the first run, audit lines would be
written and silently never ingested, and it is not even guaranteed the
bucket_roller INDEX definition reached the peer via the CM bundle. This
probe lets the operator PROVE the whole path works before trusting a run.

PREFLIGHT CHECKS (each surfaced as its own honest result row
check,status,detail — with the exact fix command on FAIL):
  (a) log_dir        resolved LOG_DIR exists + is writable by the splunk
                     user — created if needed.
  (b) inputs_conf    if resolved dir != packaged default (v1.6.3: only a
                     BUCKET_ROLLER_LOG_DIR override — the packaged default is
                     $SPLUNK_HOME-relative and splunkd expands it, lab-proven
                     9.4.16, evidence 142): regenerate local/inputs.conf via
                     the script's SHARED generation path (`bucket_roller.sh
                     --write-inputs-only` — one copy of the logic, no
                     divergent duplicate); v1.6.3 byte-identical content
                     SKIPS the write (mtime preserved); mirror the self-heal
                     removal when resolved dir == default.
  (c) index_defined  index `bucket_roller` is defined on THIS node
                     (`splunk btool indexes list bucket_roller` — btool reads
                     conf files, NO auth); missing -> the CM-bundle hint.
  (d) monitor_stanza the effective monitor config (btool inputs list) points
                     at the resolved dir — v1.6.3: btool shows the LITERAL
                     $SPLUNK_HOME stanza names of the shipped default (splunkd
                     expands them at watch time; proof 142), so both the
                     literal and the expanded form are accepted. A stale
                     packaged path while the resolved dir differs is named,
                     with the RELOAD_TRUTH below (verified on the lab, never
                     assumed).
  (e) monitor_runtime v1.5.5 (customer incident 2026-12-22, bn747t):
                     filesystem-only staleness heuristic, zero credentials —
                     local/inputs.conf mtime vs splunkd's last start time
                     ($SPLUNK_HOME/var/run/splunk/splunkd.pid mtime; fallback:
                     var/run/splunk dir mtime, labelled approximate; neither
                     stat-able -> NOTE with reason). conf NEWER than start ->
                     WARN: the RUNNING splunkd may still hold the stale
                     packaged monitor stanza even though btool (disk truth)
                     is green — restart splunkd and re-run this probe.
                     v1.6.3: before WARNing, compare the conf's sha256 with
                     the content-hash marker written under var/lib/bucket-
                     roller/ at the last successful verification — identical
                     content means the running splunkd already holds THIS
                     config (mtime-only change) -> OK, basis documented in
                     the row detail. Older/equal -> OK (and refresh the
                     marker); conf absent (default-path host) -> OK
                     ("packaged stanza in use"). Non-fatal: never blocks the
                     probe line write.
  (f) script_exec    v1.5.5 (customer incident 2026-12-22, bn747t): the
                     resolved bin/bucket_roller.sh exists AND is executable
                     (os.access X_OK — the exact gate brstart enforces). A
                     zip extracted on Windows flattens unix mode bits to
                     0644, so brstart refuses "migration script not found or
                     not executable" while brprobe itself stays green (it
                     invokes `bash SCRIPT` explicitly). v1.6.2: the gate
                     covers ALL bin/*.py AND *.sh (scripted inputs exec the
                     .py directly via shebang — a flattened poller never
                     runs). Missing/non-exec -> WARN with the
                     `chmod 755 <app>/bin/*` fix; non-fatal, same posture
                     as (e).
  (g) poller_loaded  v1.6.2 (owner incident 2026-12-22: "no automatic poll
                     yet" while a credential was stored): the CM poller's
                     scripted-input stanza must exist in the app's conf
                     (default or local inputs.conf) AND the app inputs.conf
                     (default AND local, max mtime) must not be NEWER than
                     splunkd's last start — same monitor_runtime heuristic
                     as (e). Newer -> WARN "app inputs.conf changed after
                     splunkd started — restart splunkd to load the automatic
                     poller/monitor inputs"; stanza absent -> WARN naming
                     the install/upgrade; unknown start -> NOTE. Non-fatal.
WRITE         one probe line through the EXACT audit() writer path real runs
              use (same bucket_roller_audit.log, same `epoch|ISO|ACTION|
              index|detail` line format, sourcetype bucket_roller:audit),
              action=INGEST_PROBE + a unique marker (epoch+random+node GUID).

WHY IT CAN NEVER BE CONFUSED WITH A RUN LINE: every view's run boundary is
`action=="RUN"` (EXACT match — grep-verified across all 5 views) and the RUN
detail is parsed with `version=... mode=...`. This line's action is
INGEST_PROBE (not "RUN", and it contains no "RUN" substring), so it is never
read as a run boundary and never matches the movements/parity/replication
action filters — it surfaces ONLY via the dedicated INGEST_PROBE search the
UI's self-test panel runs.

WHY IT EXISTS WITHOUT CREDENTIALS: it runs as the logged-in splunk user under
splunkd; every check is a filesystem stat / a local `splunk btool` (offline
conf inspection, no auth) / a write to the tool's own log dir / a subprocess
of the tool's own script. NO network call, NO credential, NO sudo.

SPL usage:  | brprobe            (no arguments — everything resolves from
                                 SPLUNK_HOME / BUCKET_ROLLER_LOG_DIR env)
The UI's "Test Ingestion" button dispatches this, reads the preflight rows,
then verifies in the LOGGED-IN USER'S SESSION that the marker line reached
index=bucket_roller (bounded ~240s auto-rechecks for monitor latency — the
window was 30s until the p1 lab (gate G3/G4, 2026-12-21) showed search
visibility on a sparse/idle index lags the write by a variable amount
(hot-bucket flush cycling; observed up to ~300 s), which made the short
window false-alarm). The confirmation SPL names every field it consumes in a
final `fields` clause — lab-verified truth (p1, gate G3): Splunk's optimizer
materializes an extracted field only where the SPL references it, so a
JS-side match on an unnamed field silently never hits.

Stdlib only (os, re, subprocess, sys, time, datetime, csv, io) — same
dependency spirit as the other CSCs (no jq, no pip, no requests).
"""

import csv
import datetime
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import time

VERSION = "1.6.3"

# Verified truth about whether splunkd picks up a regenerated local/inputs.conf
# WITHOUT a manual restart — established on the p1 lab (Splunk 9.4.16, gate
# G4, 2026-12-21): it does NOT. Observed: after the probe regenerated
# local/inputs.conf for a non-default log dir, the running splunkd left the
# new path un-ingested for 8+ minutes (TailingProcessor only re-parses the
# conf at startup). After a restart, ingestion works — but on a sparse/idle
# index the probe line can take a variable amount to become search-visible
# (hot-bucket flush cycling; observed up to ~300 s on the idle p1 node). The
# probe states the VERIFIED fact, never a guess (contract).
RELOAD_TRUTH = (
    "Verified on the p1 lab (Splunk 9.4.16, gate G4, 2026-12-21): a running "
    "splunkd does NOT pick up regenerated monitor stanzas — the new path "
    "went un-ingested for 8+ minutes while splunkd kept running (the input "
    "manager re-parses inputs.conf only at startup). RESTART splunkd to force "
    "the reload. After the restart, ingestion works — but on a sparse/idle "
    "index the probe line's search visibility lags the write by a variable "
    "amount (hot-bucket flush cycling; observed up to ~300 s on the idle p1 "
    "node); the confirmation window is ~240 s: if the self-test times out "
    "with all checks OK, wait another ~60 s and re-run Test ingestion before "
    "suspecting anything else."
)

_HERE = os.path.dirname(os.path.abspath(__file__))


def _resolve_splunk_home():
    """Mirror bin/bucket_roller.sh's resolution: sane explicit SPLUNK_HOME env
    wins (must contain etc/), else derive from this file's location (bin/ =
    <home>/etc/apps/bucket_roller/bin, four levels up; sanity: absolute, not
    "/", must contain etc/apps/bucket_roller), /opt/splunk the last resort."""
    env_home = os.environ.get("SPLUNK_HOME")
    if env_home and os.path.isdir(os.path.join(env_home, "etc")):
        return env_home
    derived = os.path.abspath(os.path.join(_HERE, "..", "..", "..", ".."))
    if (derived != "/"
            and os.path.isdir(os.path.join(derived, "etc", "apps",
                                           "bucket_roller"))):
        return derived
    return "/opt/splunk"


_SPLUNK_HOME = _resolve_splunk_home()
# Resolved log dir (check a) — BUCKET_ROLLER_LOG_DIR override wins, exactly as
# bucket_roller.sh line 119. The probe and the script resolve identically.
LOG_DIR = (os.environ.get("BUCKET_ROLLER_LOG_DIR")
           or os.path.join(_SPLUNK_HOME, "var", "log", "bucket_roller"))

# The packaged default the shipped default/inputs.conf monitors. v1.6.3:
# $SPLUNK_HOME-relative — default/inputs.conf uses $SPLUNK_HOME monitor paths,
# which splunkd expands per node (lab-proven p1 9.4.16 at /u01/splunk,
# evidence 142-path-expansion-proof.txt). Mirrors BR_DEFAULT_LOG_DIR in
# bin/bucket_roller.sh (single source of truth there — keep in sync).
# Regeneration now only fires for BUCKET_ROLLER_LOG_DIR overrides.
BR_DEFAULT_LOG_DIR = os.path.join(_SPLUNK_HOME, "var", "log", "bucket_roller")
# Audit log the WRITE step targets (mirror bucket_roller.sh line 121).
AUDIT_LOG = (os.environ.get("BUCKET_ROLLER_AUDIT_LOG")
             or os.path.join(LOG_DIR, "bucket_roller_audit.log"))
SPLUNK_BIN = os.path.join(_SPLUNK_HOME, "bin", "splunk")
SCRIPT = os.path.join(_SPLUNK_HOME, "etc", "apps", "bucket_roller", "bin",
                      "bucket_roller.sh")
LOCAL_INPUTS = os.path.join(_SPLUNK_HOME, "etc", "apps", "bucket_roller",
                            "local", "inputs.conf")
INSTANCE_CFG = os.path.join(_SPLUNK_HOME, "etc", "instance.cfg")

# The 8 monitor stanzas the generation logic writes (file|sourcetype) — mirror
# of write_inputs_override()'s loop, used ONLY to verify the regenerated conf
# points at the resolved dir (check b). Keep in sync with the script.
# v1.6.0: + the CM poller's two report files (cm_replication/cm_counter).
MONITORED_FILES = (
    ("bucket_roller.log", "bucket_roller:log"),
    ("bucket_roller_audit.log", "bucket_roller:audit"),
    ("bucket_roller_eventcount_pre.tsv", "bucket_roller:eventcount"),
    ("bucket_roller_eventcount_post.tsv", "bucket_roller:eventcount"),
    ("bucket_roller_replication.tsv", "bucket_roller:replication"),
    ("bucket_roller_cm_replication.tsv", "bucket_roller:replication"),
    ("bucket_roller_cm_counter.tsv", "bucket_roller:cm_counter"),
    ("bucket_roller_cm_counter_all.tsv", "bucket_roller:cm_counter_all"),
)


def emit_csv(header, rows):
    """Legacy CSV protocol: header line + data rows, NO blank line."""
    buf = io.StringIO()
    w = csv.writer(buf, lineterminator="\n")
    w.writerow(header)
    for r in rows:
        w.writerow(r)
    sys.stdout.write(buf.getvalue())
    sys.stdout.flush()


def node_guid():
    """The Splunk server GUID from etc/instance.cfg (`guid = ...`) — mirror of
    bucket_roller.sh get_guid(). Empty string when unreadable (the marker then
    just carries epoch+random; uniqueness holds)."""
    try:
        with open(INSTANCE_CFG, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                m = re.match(r"^\s*guid\s*=\s*(\S+)", line)
                if m:
                    return m.group(1).strip()
    except OSError:
        pass
    return ""


def run_cmd(argv, timeout=30):
    """Run a command, return (rc, stdout, stderr). Never raises — a missing
    binary / timeout / spawn error comes back as rc!=0 with the reason in
    stderr so every check can report honestly instead of crashing the probe."""
    try:
        p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, env=dict(os.environ))
        return (p.returncode,
                p.stdout.decode("utf-8", "replace"),
                p.stderr.decode("utf-8", "replace"))
    except FileNotFoundError:
        return (127, "", "command not found: %s" % argv[0])
    except subprocess.TimeoutExpired:
        return (124, "", "timed out after %ss" % timeout)
    except OSError as exc:
        return (126, "", "spawn failed: %s" % exc)


# ---------------------------------------------------------------------------
# check (a): resolved LOG_DIR exists + writable by the splunk user
# ---------------------------------------------------------------------------

def check_log_dir():
    existed = os.path.isdir(LOG_DIR)
    created = False
    if not existed:
        try:
            os.makedirs(LOG_DIR, mode=0o755, exist_ok=True)
            created = True
        except OSError as exc:
            return ("FAIL",
                    "resolved log dir %s does not exist and could not be "
                    "created (%s). Admin fix: sudo mkdir -p %s && sudo chown "
                    "%s:%s %s && sudo chmod 0755 %s"
                    % (LOG_DIR, exc.strerror, LOG_DIR,
                       os.environ.get("SPLUNK_USER", "splunk"),
                       os.environ.get("SPLUNK_GROUP", "splunk"), LOG_DIR,
                       LOG_DIR))
    # writability: a real write probe (os.access can lie on some mounts/ACLs)
    probe_file = os.path.join(LOG_DIR, ".brprobe_write_test")
    writable = False
    try:
        with open(probe_file, "w") as fh:
            fh.write("x")
        os.remove(probe_file)
        writable = True
    except OSError:
        writable = False
    if not writable:
        return ("FAIL",
                "resolved log dir %s is NOT writable by user %s (uid=%d) — the "
                "app's monitor stanzas cannot index from it and audit lines "
                "would never be ingested. Admin fix: sudo chown %s:%s %s && "
                "sudo chmod 0755 %s"
                % (LOG_DIR, os.environ.get("SPLUNK_USER", "splunk"),
                   os.getuid(),
                   os.environ.get("SPLUNK_USER", "splunk"),
                   os.environ.get("SPLUNK_GROUP", "splunk"), LOG_DIR, LOG_DIR))
    state = "created by this probe" if created else "already present"
    return ("OK",
            "resolved log dir %s is %s and writable by uid=%d (%s)"
            % (LOG_DIR, state, os.getuid(),
               "BUCKET_ROLLER_LOG_DIR override" if
               os.environ.get("BUCKET_ROLLER_LOG_DIR") else
               "default $SPLUNK_HOME/var/log/bucket_roller"))


# ---------------------------------------------------------------------------
# check (b): regenerate local/inputs.conf via the script's SHARED path
# ---------------------------------------------------------------------------

def check_inputs_conf():
    """Delegate to `bucket_roller.sh --write-inputs-only` — the EXACT shared
    generation path a real run uses (write_inputs_override; one copy, no
    divergent duplicate). Then verify the outcome honestly: rc!=0 -> write
    failure; conf present -> every stanza must point at the resolved dir;
    conf absent -> resolved dir == packaged default (self-heal removal / no-op
    is the correct outcome)."""
    if not os.path.isfile(SCRIPT):
        return ("FAIL",
                "tool script %s not found — cannot regenerate local/inputs.conf "
                "through the shared path. Is the app installed at %s?"
                % (SCRIPT, _SPLUNK_HOME))
    env = dict(os.environ)
    env["SPLUNK_HOME"] = _SPLUNK_HOME
    env["BUCKET_ROLLER_LOG_DIR"] = LOG_DIR   # script resolves the SAME dir
    env.setdefault("SPLUNK_USER", "splunk")
    env.setdefault("SPLUNK_GROUP", "splunk")
    rc, out, err = run_cmd(["bash", SCRIPT, "--write-inputs-only"], timeout=60)
    if rc != 0:
        tail = (err or out).strip().splitlines()
        tail = tail[-1] if tail else "(no output)"
        return ("FAIL",
                "local/inputs.conf regeneration FAILED (bucket_roller.sh "
                "--write-inputs-only rc=%d): %s" % (rc, tail))
    if os.path.isfile(LOCAL_INPUTS):
        # regenerated (resolved dir != packaged default): verify the stanzas.
        try:
            with open(LOCAL_INPUTS, "r", encoding="utf-8",
                      errors="replace") as fh:
                conf = fh.read()
        except OSError as exc:
            return ("FAIL", "local/inputs.conf %s unreadable (%s)"
                    % (LOCAL_INPUTS, exc.strerror))
        bad = []
        for fname, _st in MONITORED_FILES:
            want = "[monitor://%s/%s]" % (LOG_DIR, fname)
            if want not in conf:
                bad.append(fname)
        if bad:
            return ("FAIL",
                    "regenerated local/inputs.conf is missing stanza(s) for the "
                    "resolved dir %s: %s — this should not happen (shared "
                    "generation path); report it." % (LOG_DIR, ", ".join(bad)))
        return ("OK",
                "regenerated %s: all %d monitor stanzas point at the resolved "
                "dir %s (resolved dir != packaged default %s — the "
                "BUCKET_ROLLER_LOG_DIR override case; byte-identical writes "
                "are skipped, mtime preserved — v1.6.3)"
                % (LOCAL_INPUTS, len(MONITORED_FILES), LOG_DIR,
                   BR_DEFAULT_LOG_DIR))
    # no conf: resolved dir == packaged default -> self-heal removal/no-op
    return ("OK",
            "resolved log dir %s == packaged default %s — no override needed "
            "(the shipped default/inputs.conf monitors $SPLUNK_HOME paths, "
            "which splunkd expands per node — lab-proven 9.4.16, evidence "
            "142-path-expansion-proof.txt; a stale tool-generated override, "
            "if any, was removed)"
            % (LOG_DIR, BR_DEFAULT_LOG_DIR))


# ---------------------------------------------------------------------------
# check (c): index `bucket_roller` defined on THIS node (btool, no auth)
# ---------------------------------------------------------------------------

def check_index_defined():
    if not os.path.isfile(SPLUNK_BIN):
        return ("WARN",
                "splunk binary %s not found — cannot run btool to confirm the "
                "index definition. Skipping this check (verify manually: %s "
                "btool indexes list bucket_roller)" % (SPLUNK_BIN, SPLUNK_BIN))
    rc, out, err = run_cmd([SPLUNK_BIN, "btool", "indexes", "list",
                            "bucket_roller"], timeout=60)
    if "[bucket_roller]" in out:
        return ("OK",
                "index 'bucket_roller' is defined on this node (btool sees the "
                "stanza — the CM bundle / local config propagated)")
    if rc != 0:
        tail = (err or out).strip().splitlines()
        tail = tail[-1] if tail else "(no output)"
        return ("FAIL",
                "`splunk btool indexes list bucket_roller` failed (rc=%d): %s"
                % (rc, tail))
    return ("FAIL",
            "index 'bucket_roller' is NOT defined on this peer — did the CM "
            "bundle propagate? On an indexer cluster the index config is owned "
            "by the cluster manager. Fix: confirm `[bucket_roller]` exists in "
            "the CM's indexes app and that it is deployed to this peer (run "
            "`%s btool indexes list bucket_roller` from the CM side to compare)"
            % SPLUNK_BIN)


# ---------------------------------------------------------------------------
# check (d): effective monitor config points at the resolved dir
# ---------------------------------------------------------------------------

def check_monitor_stanza():
    """btool inputs list shows the EFFECTIVE merged monitor stanzas (default +
    local + apps). Confirm a stanza monitors the audit file under the RESOLVED
    dir. When resolved dir == default that is the shipped $SPLUNK_HOME-relative
    stanza (btool shows it literally; splunkd expands it — proof 142); when it
    differs it is the regenerated local stanza. A stale packaged path while
    the resolved dir differs is named, with RELOAD_TRUTH."""
    if not os.path.isfile(SPLUNK_BIN):
        return ("WARN",
                "splunk binary %s not found — cannot run btool to confirm the "
                "effective monitor stanza. Skipping (verify manually: %s btool "
                "inputs list)" % (SPLUNK_BIN, SPLUNK_BIN))
    rc, out, err = run_cmd([SPLUNK_BIN, "btool", "inputs", "list"], timeout=60)
    if rc != 0 and "[monitor://" not in out:
        tail = (err or out).strip().splitlines()
        tail = tail[-1] if tail else "(no output)"
        return ("FAIL", "`splunk btool inputs list` failed (rc=%d): %s"
                % (rc, tail))
    audit_file = "bucket_roller_audit.log"
    if LOG_DIR == BR_DEFAULT_LOG_DIR:
        # v1.6.3: the shipped default monitors $SPLUNK_HOME paths; btool
        # shows the LITERAL stanza name while splunkd expands it at watch
        # time (proof 142). Accept the literal form OR an expanded absolute
        # form (e.g. a leftover tool-generated override at the same dir).
        want_literal = ("[monitor://$SPLUNK_HOME/var/log/bucket_roller/%s]"
                        % audit_file)
        want = "[monitor://%s/%s]" % (BR_DEFAULT_LOG_DIR, audit_file)
        if want_literal in out or want in out:
            return ("OK",
                    "effective monitor config watches the packaged default "
                    "($SPLUNK_HOME-relative, expanded per node by splunkd — "
                    "proof 142): %s" % (want_literal if want_literal in out
                                        else want))
        return ("FAIL",
                "no effective monitor stanza for the default audit path "
                "(%s or %s) — ingestion of the audit log is not configured. "
                "Fix: ensure the app's default/inputs.conf is loaded (%s "
                "btool inputs list)" % (want_literal, want, SPLUNK_BIN))
    # resolved dir != default: the regenerated local stanza must be effective
    want = "[monitor://%s/%s]" % (LOG_DIR, audit_file)
    if want in out:
        return ("OK",
                "effective monitor config watches the resolved dir %s (the "
                "regenerated local/inputs.conf stanza is in place). %s"
                % (want, RELOAD_TRUTH))
    stale = "[monitor://%s/%s]" % (BR_DEFAULT_LOG_DIR, audit_file)
    if stale in out:
        return ("FAIL",
                "effective monitor config still watches the PACKAGED DEFAULT "
                "%s but the resolved log dir is %s — splunkd has not picked up "
                "the regenerated local/inputs.conf. %s" % (stale, LOG_DIR,
                                                           RELOAD_TRUTH))
    return ("FAIL",
            "no effective monitor stanza for the resolved audit path %s (and "
            "no stale default stanza either) — ingestion of the audit log is "
            "not configured for this dir. %s" % (want, RELOAD_TRUTH))


# ---------------------------------------------------------------------------
# check (e): monitor_runtime — local/inputs.conf mtime vs splunkd start time
# ---------------------------------------------------------------------------

SPLUNKD_PID = os.path.join(_SPLUNK_HOME, "var", "run", "splunk", "splunkd.pid")
RUN_DIR = os.path.join(_SPLUNK_HOME, "var", "run", "splunk")
# v1.6.3 content-hash marker: written when monitor_runtime VERIFIES the conf
# as loaded (conf predates splunkd start). A later mtime-only change with
# identical sha256 is then OK, not WARN — the running splunkd holds this
# exact content. Basis documented in the row detail.
INPUTS_VERIFIED_MARKER = os.path.join(_SPLUNK_HOME, "var", "lib",
                                      "bucket-roller", "inputs_verified.json")


def _inputs_sha256():
    try:
        with open(LOCAL_INPUTS, "rb") as fh:
            return hashlib.sha256(fh.read()).hexdigest()
    except OSError:
        return None


def _read_inputs_marker():
    try:
        with open(INPUTS_VERIFIED_MARKER, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return None


def _write_inputs_marker(conf_mtime, start_mtime, basis):
    h = _inputs_sha256()
    if not h:
        return
    try:
        os.makedirs(os.path.dirname(INPUTS_VERIFIED_MARKER), exist_ok=True)
        tmp = INPUTS_VERIFIED_MARKER + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump({"sha256": h, "verified_at": time.time(),
                       "conf_mtime": conf_mtime, "start_mtime": start_mtime,
                       "basis": basis}, fh)
        os.replace(tmp, INPUTS_VERIFIED_MARKER)
    except OSError:
        pass  # best effort — the heuristic degrades to mtime-only, never fatal


def check_monitor_runtime():
    """v1.5.5 (customer incident 2026-12-22, bn747t): the self-heal fixes
    local/inputs.conf ON DISK, but the RUNNING splunkd keeps the stale
    packaged monitor stanza until restart (RELOAD_TRUTH) — the probe showed
    green btool rows over an empty index. Filesystem-only heuristic, zero
    credentials: compare the conf's mtime against splunkd's last start.
    splunkd.pid is written at splunkd startup, so its mtime approximates the
    start; if absent, fall back to the var/run/splunk dir mtime (labelled
    approximate — it also changes at shutdown); if neither can be statted,
    report NOTE honestly instead of guessing. WARN is non-fatal: the probe
    line write is unconditional (same posture as the btool WARN skips)."""
    if not os.path.isfile(LOCAL_INPUTS):
        return ("OK", "packaged stanza in use (no local/inputs.conf on this "
                      "host — resolved dir == packaged default)")
    try:
        conf_mtime = os.stat(LOCAL_INPUTS).st_mtime
    except OSError as exc:
        return ("NOTE", "local/inputs.conf present but not stat-able (%s) — "
                        "cannot compare against splunkd's start time"
                % exc.strerror)
    start_mtime = None
    basis = ""
    try:
        start_mtime = os.stat(SPLUNKD_PID).st_mtime
        basis = "splunkd.pid mtime"
    except OSError:
        try:
            start_mtime = os.stat(RUN_DIR).st_mtime
            basis = ("var/run/splunk dir mtime (approximate — no splunkd.pid)")
        except OSError:
            pass
    if start_mtime is None:
        return ("NOTE",
                "local/inputs.conf exists but splunkd's last start time is "
                "not determinable (no splunkd.pid at %s, no %s dir) — if the "
                "monitor config was regenerated while splunkd runs, restart "
                "splunkd and re-run this probe" % (SPLUNKD_PID, RUN_DIR))
    if conf_mtime > start_mtime:
        # v1.6.3: mtime alone is not staleness — compare the CONTENT with the
        # hash marker written at the last successful verification. Identical
        # sha256 = the running splunkd already holds this exact config (an
        # mtime-only touch, e.g. a pre-v1.6.3 rewrite or a backup restore).
        marker = _read_inputs_marker()
        cur = _inputs_sha256()
        if marker and cur and marker.get("sha256") == cur:
            return ("OK",
                    "local/inputs.conf mtime is newer than splunkd's start, "
                    "but its content is byte-identical (sha256) to what a "
                    "post-start probe verified at %s (marker %s) — the "
                    "running splunkd holds this exact monitor config; no "
                    "restart needed (basis: %s + content-hash marker)"
                    % (datetime.datetime.fromtimestamp(
                           marker.get("verified_at", 0)).isoformat(
                               timespec="seconds"),
                       INPUTS_VERIFIED_MARKER, basis))
        return ("WARN",
                "local/inputs.conf changed after splunkd started — the "
                "running monitor config may be stale; restart splunkd and "
                "re-run this probe (conf mtime > splunkd start; basis: %s)"
                % basis)
    _write_inputs_marker(conf_mtime, start_mtime, basis)
    return ("OK",
            "local/inputs.conf predates splunkd's last start (basis: %s) — "
            "the running splunkd loaded this monitor config (content sha256 "
            "recorded in %s for mtime-only-change tolerance)"
            % (basis, INPUTS_VERIFIED_MARKER))


# ---------------------------------------------------------------------------
# check (f): script_exec — bin/bucket_roller.sh present AND executable
# ---------------------------------------------------------------------------

def check_script_exec():
    """v1.5.5 (customer incident 2026-12-22, bn747t): a zip extracted on
    Windows flattens unix mode bits — bin/bucket_roller.sh lands 0644 and
    brstart refuses ("migration script not found or not executable", the
    os.access X_OK gate in bucket_roller_start.py). brprobe itself stays
    green because it invokes `bash SCRIPT` explicitly. Mirror brstart's
    exact gate here so the self-test names the problem BEFORE a run hits
    it. v1.6.2 (customer root cause, scheduled-poller silence): the gate
    covers ALL bin/*.py AND *.sh — scripted inputs exec the .py directly
    via shebang, so a flattened cm_replication_poll.py never runs at all.
    WARN (non-fatal) — the probe line write is unconditional."""
    bindir = os.path.join(_SPLUNK_HOME, "etc", "apps", "bucket_roller", "bin")
    try:
        names = sorted(os.listdir(bindir))
    except OSError:
        names = []
    targets = [n for n in names if n.endswith((".py", ".sh"))]
    if not os.path.isfile(SCRIPT):
        return ("WARN",
                "bin/bucket_roller.sh is missing — the app install is "
                "incomplete; re-install the app, then: chmod 755 <app>/bin/* ; "
                "migration launcher will refuse until fixed")
    if not targets:
        return ("WARN",
                "no bin/*.py or bin/*.sh found under %s — the app install is "
                "incomplete; re-install the app, then: chmod 755 <app>/bin/*"
                % bindir)
    missing = [n for n in targets
               if not os.access(os.path.join(bindir, n), os.X_OK)]
    if missing:
        return ("WARN",
                "bin scripts missing +x (zip extracted on Windows flattens "
                "mode bits; scripted inputs exec the .py directly via "
                "shebang): %s — run: chmod 755 <app>/bin/* ; migration "
                "launcher will refuse until fixed (and the automatic poller "
                "never runs)" % ", ".join(missing))
    return ("OK", "all %d bin scripts (*.py + *.sh) are present and "
                  "executable (brstart's X_OK gate + scripted-input shebang "
                  "exec)" % len(targets))


# ---------------------------------------------------------------------------
# check (g): poller_loaded — CM scripted-input stanza present + loaded
# ---------------------------------------------------------------------------

DEFAULT_INPUTS = os.path.join(_SPLUNK_HOME, "etc", "apps", "bucket_roller",
                              "default", "inputs.conf")
CM_SCRIPT_STANZA = "[script://$SPLUNK_HOME/etc/apps/bucket_roller/bin/cm_replication_poll.py]"
CM_SCRIPT_STANZA_EXPANDED = "[script://%s/etc/apps/bucket_roller/bin/cm_replication_poll.py]" % _SPLUNK_HOME


def check_poller_loaded():
    """v1.6.2 (owner incident 2026-12-22): a credential was stored but CM
    Proof said 'no automatic poll yet' — the scripted-input stanza was
    installed AFTER the last splunkd start, so splunkd never scheduled the
    poller, and the v1.6.1 quiet exit wrote no state. Same filesystem-only
    heuristic as check_monitor_runtime (zero credentials): stanza presence
    in the app's default/local inputs.conf + max(conf mtimes) vs splunkd's
    last start. WARN is non-fatal, same posture as (e)/(f)."""
    stanza_found = False
    mtimes = []
    for conf in (LOCAL_INPUTS, DEFAULT_INPUTS):
        try:
            with open(conf) as fh:
                text = fh.read()
            mtimes.append(os.stat(conf).st_mtime)
            if CM_SCRIPT_STANZA in text or CM_SCRIPT_STANZA_EXPANDED in text:
                stanza_found = True
        except OSError:
            continue
    if not stanza_found:
        return ("WARN",
                "the CM poller scripted-input stanza is missing from the app's "
                "inputs.conf (default and local) — install/upgrade the app, then "
                "restart splunkd; automatic replication checks cannot run")
    start_mtime = None
    basis = ""
    try:
        start_mtime = os.stat(SPLUNKD_PID).st_mtime
        basis = "splunkd.pid mtime"
    except OSError:
        try:
            start_mtime = os.stat(RUN_DIR).st_mtime
            basis = "var/run/splunk dir mtime (approximate — no splunkd.pid)"
        except OSError:
            pass
    if start_mtime is None:
        return ("NOTE",
                "CM poller stanza present but splunkd's last start time is not "
                "determinable (no splunkd.pid at %s, no %s dir) — if the app was "
                "installed/upgraded while splunkd runs, restart splunkd to load "
                "the automatic poller" % (SPLUNKD_PID, RUN_DIR))
    if max(mtimes) > start_mtime:
        return ("WARN",
                "app inputs.conf changed after splunkd started — restart splunkd "
                "to load the automatic poller/monitor inputs (conf mtime > "
                "splunkd start; basis: %s)" % basis)
    return ("OK",
            "CM poller stanza present and app inputs.conf predates splunkd's "
            "last start (basis: %s) — the automatic poller is loaded" % basis)


# ---------------------------------------------------------------------------
# WRITE: one INGEST_PROBE line through the EXACT audit() writer path
# ---------------------------------------------------------------------------

def audit_write(action, index, detail):
    """Append ONE line EXACTLY in bin/bucket_roller.sh's audit() schema:
    `epoch|ISO-timestamp|ACTION|index|detail` to AUDIT_LOG (monitored into
    index=bucket_roller as sourcetype bucket_roller:audit). Same writer shape
    as brcapture/brverify's audit() — which mirror the bash audit() byte for
    byte. Best effort: returns (ok, reason)."""
    try:
        os.makedirs(os.path.dirname(AUDIT_LOG), exist_ok=True)
        line = "%d|%s|%s|%s|%s\n" % (
            int(time.time()),
            datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
            action, index, detail)
        with open(AUDIT_LOG, "a", encoding="utf-8") as fh:
            fh.write(line)
        return (True, AUDIT_LOG)
    except OSError as exc:
        return (False, "%s not writable (%s)" % (AUDIT_LOG, exc.strerror))


def write_probe_line():
    """Write the INGEST_PROBE line + return (status, detail, marker). The
    marker is unique (epoch + random + node GUID) so the UI's session search
    can confirm THIS probe's line landed. action=INGEST_PROBE can never be
    read as a RUN line (see module docstring)."""
    epoch = int(time.time())
    rand = os.urandom(4).hex()          # 8 hex chars — unique per invocation
    guid = node_guid()
    marker = "%d-%s-%s" % (epoch, rand, guid) if guid else "%d-%s" % (epoch, rand)
    detail = ("marker=%s node_guid=%s log_dir=%s note=ingestion-self-test "
              "by=brprobe v%s" % (marker, guid or "(unknown)", LOG_DIR, VERSION))
    ok, reason = audit_write("INGEST_PROBE", "-", detail)
    if not ok:
        return ("FAIL", "could not write the INGEST_PROBE audit line: %s — the "
                        "ingestion self-test cannot confirm a write that never "
                        "happened" % reason, marker)
    return ("OK", "wrote INGEST_PROBE marker=%s to %s (sourcetype "
                  "bucket_roller:audit -> index=bucket_roller). The UI's "
                  "session search now confirms it end-to-end."
                  % (marker, AUDIT_LOG), marker)


def main():
    rows = []
    # (a) log_dir
    try:
        st, detail = check_log_dir()
    except Exception as exc:   # never crash without reporting
        st, detail = "FAIL", "log_dir check raised: %s" % exc
    rows.append(["log_dir", st, detail])

    # (b) inputs_conf regeneration (shared path)
    try:
        st, detail = check_inputs_conf()
    except Exception as exc:
        st, detail = "FAIL", "inputs_conf check raised: %s" % exc
    rows.append(["inputs_conf", st, detail])

    # (c) index defined on this node
    try:
        st, detail = check_index_defined()
    except Exception as exc:
        st, detail = "FAIL", "index_defined check raised: %s" % exc
    rows.append(["index_defined", st, detail])

    # (d) effective monitor stanza
    try:
        st, detail = check_monitor_stanza()
    except Exception as exc:
        st, detail = "FAIL", "monitor_stanza check raised: %s" % exc
    rows.append(["monitor_stanza", st, detail])

    # (e) monitor_runtime staleness heuristic (v1.5.5 — non-fatal WARN/NOTE)
    try:
        st, detail = check_monitor_runtime()
    except Exception as exc:
        st, detail = "FAIL", "monitor_runtime check raised: %s" % exc
    rows.append(["monitor_runtime", st, detail])

    # (f) script_exec — brstart's X_OK gate, mirrored (v1.5.5 — non-fatal WARN)
    try:
        st, detail = check_script_exec()
    except Exception as exc:
        st, detail = "FAIL", "script_exec check raised: %s" % exc
    rows.append(["script_exec", st, detail])

    # (g) poller_loaded — CM scripted-input stanza present + loaded (v1.6.2)
    try:
        st, detail = check_poller_loaded()
    except Exception as exc:
        st, detail = "FAIL", "poller_loaded check raised: %s" % exc
    rows.append(["poller_loaded", st, detail])

    # WRITE the probe line (always attempted; result is the last row)
    try:
        st, detail, marker = write_probe_line()
    except Exception as exc:
        st, detail, marker = "FAIL", "probe_write raised: %s" % exc, ""
    rows.append(["probe_write", st, detail])

    emit_csv(["check", "status", "detail"], rows)
    # An honest overall verdict on stderr for the job log (the CSV rows are the
    # report); exit 0 always so splunkd keeps the results (brstart precedent).
    fails = [r[0] for r in rows if r[1] == "FAIL"]
    if fails:
        sys.stderr.write("brprobe: preflight FAIL on %s — see the result rows "
                         "for the exact fix commands\n" % ", ".join(fails))
    sys.exit(0)


if __name__ == "__main__":
    main()
