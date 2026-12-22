#!/usr/bin/env python3
"""cm_replication_poll — v1.7.0 opt-in CM replication poller (scripted input).

v1.6.4 AUDIT-EVIDENCED PROOF SCOPE + PROVENANCE MARKERS (owner requirement,
live customer still seeing pre-1.6.3 all-cluster floods AND a false
no-migration-scope state after older-version migrations — "YOU GOTTE GET
THE INFOS FROM THE BUCKET_ROLLER INDEX"):
  * PRIMARY scope = the audit-derived migrated-index set on THIS node:
    action GUID_RENAME / SESSION_RUN / SESSION_CAPTURE / SESSION_VERIFY,
    target_index field (GUID_RENAME_ERROR / *_WARN are NOT evidence).
    Two agreeing sources: the UI panels derive it via SPL over
    index=bucket_roller sourcetype=bucket_roller:audit; the poller (no
    session) reads the on-disk audit log that feeds that index
    ($SPLUNK_HOME/var/log/bucket-roller/bucket_roller_audit.log, resolved
    home). Durable for older-version / full-mode runs that left audit
    events but NO session run files. Empty audit set -> named state
    "no-migration-evidence" — NO CM fetch, no whole-cluster dump.
  * Session run files are OPTIONAL ENRICHMENT: when present, per-bucket
    identities are the frozen PRE set intersected with the audit set
    (scope=frozen). When absent (or nothing intersects), per-bucket proof
    = census buckets of audit-evidenced indexes whose CM title GUID equals
    THIS node's instance GUID (etc/instance.cfg — renamed here), deduped
    by (index, localId); new buckets without the node GUID are excluded,
    internals only when audit-evidenced (scope=audit).
  * EVERY line the poller writes now carries a scope provenance token —
    data rows a trailing TAB column (rp_scope / cc_scope = frozen|audit,
    live census = live), comment lines a trailing " scope=<s>" (headers,
    summary, PENDING, WARN, STATE). Pre-1.6.4 rows carry NO scope field, so
    the proof panels (which filter on it) can NEVER render them, regardless
    of poll timing. --resolve-migrated-indexes prints the audit-derived set
    (one index per line) for shell consumers — same helper the poller uses.

v1.6.3 FROZEN-SET PROOF SCOPING (owner live reports 2026-12-22: the Replication
view flooded with ALL cluster indexes (_audit etc.), and the CM Proof counter
chased NEW buckets from ongoing ingestion so "done=100%" never settled):
  * The migration proof scope is the EXACT per-bucket PRE set of the session
    run files on this node (var/lib/bucket-roller/runs/*.tsv, completed +
    incomplete), FROZEN at capture time, deduped by bucket identity
    (index, creationTime, localId — the pair that survives GUID_RENAME).
    CM census titles are matched to that set via the run rows' dirName
    generation (db_<latest>_<earliest>_<local>), a (creationTime, localId)
    fallback, or the bare-localId title shape (index~localId~GUID — the LIVE
    Splunk 9.4.16 lab truth, p1 /u01 2026-12-22). Per-bucket verdict rows + counter
    totals/replicated/pct are computed ONLY over that set — new buckets are
    excluded BY CONSTRUCTION, internal indexes unless present in the set.
  * Empty set (no migration yet on this node): named state
    "no-migration-scope" (status + counter marker + PENDING replication file)
    instead of dumping the whole cluster.
  * br_scope = migrated|all on the poller's inputs stanza (default migrated).
    "all" ADDITIONALLY writes a clearly-labelled LIVE full-cluster counter
    (bucket_roller_cm_counter_all.tsv, sourcetype bucket_roller:cm_counter_all)
    rendered in CM Proof under "Live cluster census (not a migration proof)".
    The proof panels never mix it in; the paste queries stay full-cluster.

Runs every 300 s (default/inputs.conf [script://...]). OPT-IN: when no CM
credential is stored it exits 0 QUIETLY — no stdout, no network, no
replication report. v1.6.2: the quiet exit DOES write the non-secret state
(status file stored=false/not-configured + a '# STATE: not-configured'
counter marker + one CM_POLL audit line) so "no automatic poll yet" is
never ambiguous. The zero-credential session mode of the app is untouched.

v1.6.2 additions (owner complaints 2026-12-22):
  * cm_poll_status.json ($SPLUNK_HOME/var/lib/bucket-roller/) written on
    EVERY run: {ts, stored, ok, reason, counts?} — the CM Setup handler
    reads it for the four-state status (not-configured / pending / ok /
    warn-reason; input-not-loaded is detected by the handler's mtime
    heuristic, since a poller that never runs cannot report itself).
  * One CM_POLL audit line per run (ok/fail/not-configured + counts or
    reason code — never the secret): explicit poller provenance.
  * Ciphertext resolution: app-local passwords.conf FIRST, then
    system/local/passwords.conf (shared order with the handler — splunkd
    may place the storage/passwords entry in either).
  * Robust SPLUNK_HOME derivation (root cause of the live "/u01 node,
    no automatic poll yet" incident): sane env wins, ELSE derive from this
    file's own location, ELSE /opt/splunk — a wrong/absent env is noted
    (home_note in the status file + main log, state wrong-home), never
    silently trusted.
  * --resolve-for-shell: the bucket_roller.sh unification helper — prints
    host/port/user/pass (4 lines) of the STORED credential for the CLI
    replication-proof path; plaintext only on the stdout pipe into shell
    variables (never env/argv/logs), ciphertext decrypted in memory.

With stored credentials (CM Setup view -> storage/passwords, encrypted by
Splunk itself, $7$ AES-GCM ciphertext at rest in passwords.conf):
  1. reads the $7$ blob from the resolved passwords.conf (file truth, as
     the splunk user) and decrypts IN MEMORY via Splunk's own
     splunk.clilib.cli_common.decrypt(setEnv=True) — ciphertext passed via
     the ENCRYPTED_PASSWORD environment, never argv. Lab-proved on p1
     9.4.16 in this exact scripted-input context (cred-proof/17 log).
  2. GETs {cm_url}/services/cluster/master/buckets?count=-1 (output_mode=json)
     with HTTP basic auth built in memory. TLS verification ON by default;
     the inputs stanza key br_tls_verify=false disables it (self-signed CM
     certs), read via clilib getConfKeyValue.
  3. computes per-bucket peers_total — the census/SPL foreach idiom: count
     peers.*.server_name keys REGARDLESS of status (a replica copy exists
     there; streaming replicas count; a peer without server_name is not
     countable) — then per-index total_buckets / replicated (>=2) / pct and
     the lagging list.
  4. writes the report files into the tool's log dir (atomic tmp+rename),
     ingested by the app's monitor stanzas:
       bucket_roller_cm_replication.tsv — sourcetype bucket_roller:replication,
         the EXISTING v1.4.0 row contract (header/columns/rows/summary), so
         the existing Replication view fills unchanged. v1.6.3: rows cover
         ONLY the frozen PRE proof set.
       bucket_roller_cm_counter.tsv — sourcetype bucket_roller:cm_counter,
         per-index counter rows for the CM Proof view's native panel
         (v1.6.3: frozen proof denominators + a '# runs:' provenance line).
       bucket_roller_cm_counter_all.tsv — sourcetype bucket_roller:cm_counter_all,
         ONLY when br_scope=all: the live full-cluster meter, rendered under
         its own heading in CM Proof, never mixed into the proof panels.
  5. CM unreachable / auth refused / decrypt failure -> ONE honest WARN line
     in the main log + a '# WARN: <reason>' counter file (plus '# STATE:
     failed') + status ok=false with a reason CODE (http-<code>/timeout/
     dns/tls/conn-refused/decrypt-failed/write-error/unexpected-error).
     Never a crash loop (always exit 0), never the secret (or the
     password-bearing URL) in any error surface.

Row contract mirrors bin/bucket_roller.sh write_replication_report (v1.4.0):
  # bucket_roller replication proof v<version> <iso>
  # index<TAB>guid<TAB>bucketId<TAB>hosts<TAB>host_list<TAB>verdict
  <index><TAB><guid><TAB><bucketId><TAB><cnt><TAB><hosts><TAB>PASS|FAIL>
  # summary<TAB>checked=<n><TAB>pass=<n><TAB>fail=<n>
CM bucket titles are index~<middle>~GUID — the middle token is the dirName
generation on some builds and the bare localId on Splunk 9.4.16 (lab truth);
the matcher accepts both. The title travels in the bucketId column; guid is
uppercased like the CLI's.
"""

import base64
import json
import os
import re
import socket
import ssl
import sys
import time
import urllib.request
import urllib.error

VERSION = "1.7.0"

APP = "bucket_roller"
REALM = "bucket_roller_cm"
CRED_NAME = "cm_credentials"
STANZA = "credential:%s:%s:" % (REALM, CRED_NAME)


def _resolve_splunk_home():
    """v1.6.2 ROOT-CAUSE FIX (owner live incident: on a /u01/splunk node the
    scripted-input child can lack SPLUNK_HOME in env -> the naive env
    default resolved /opt/splunk -> passwords.conf 'not found' -> silent
    quiet-exit 'not configured' forever while the handler showed stored ok).
    Same contract as the handler: sane env (with etc/apps/<app>) wins,
    ELSE derive from this file's own location (four levels up), ELSE a
    structurally-valid env, ELSE /opt/splunk. Returns (home, note); the
    note names an env-vs-derived mismatch (paths only, never a secret)."""
    here = os.path.dirname(os.path.abspath(__file__))
    derived = os.path.abspath(os.path.join(here, "..", "..", "..", ".."))
    derived_ok = (derived != "/"
                  and os.path.isdir(os.path.join(derived, "etc", "apps", APP)))
    env = os.environ.get("SPLUNK_HOME")
    if env and os.path.isdir(os.path.join(env, "etc", "apps", APP)):
        return env, ""
    if derived_ok:
        note = ""
        if env:
            note = ("SPLUNK_HOME env (%s) does not contain etc/apps/%s — "
                    "resolved the app's own location (%s) instead; check the "
                    "service environment / restart splunkd" % (env, APP, derived))
        return derived, note
    if env and os.path.isdir(os.path.join(env, "etc", "apps")):
        return env, ""
    return "/opt/splunk", ""  # standard-install last resort (documented default)


SPLUNK_HOME, HOME_NOTE = _resolve_splunk_home()
APP_DIR = os.path.join(SPLUNK_HOME, "etc", "apps", APP)
META_CONF = os.path.join(APP_DIR, "local", "cm_credentials.conf")
PW_CONF = os.path.join(APP_DIR, "local", "passwords.conf")
# v1.6.2 shared resolution order with cm_credentials_handler: app-local
# first (lab-proved 9.4.16 location), then system-local.
SYS_PW_CONF = os.path.join(SPLUNK_HOME, "etc", "system", "local", "passwords.conf")
# Non-secret poll status (read by the CM Setup handler; written EVERY run).
STATUS_DIR = os.path.join(SPLUNK_HOME, "var", "lib", "bucket-roller")
STATUS_JSON = os.path.join(STATUS_DIR, "cm_poll_status.json")
# v1.6.3 frozen proof scope: the session PRE run files on this node.
RUNS_DIR = os.path.join(STATUS_DIR, "runs")


def _resolve_log_dir(anchor_file):
    """Write where ingestion actually watches: the app's effective monitor
    stanza for anchor_file (local/inputs.conf overrides default — the
    script's self-heal regenerates it for non-default log dirs). Fallback:
    BUCKET_ROLLER_LOG_DIR env / the packaged default under $SPLUNK_HOME."""
    for conf in (os.path.join(APP_DIR, "local", "inputs.conf"),
                 os.path.join(APP_DIR, "default", "inputs.conf")):
        try:
            with open(conf) as f:
                for line in f:
                    line = line.strip()
                    if line.startswith("[monitor://") and line.endswith(anchor_file + "]"):
                        d = os.path.dirname(line[len("[monitor://"):-1])
                        # v1.6.3: the packaged stanzas carry $SPLUNK_HOME
                        # literally (splunkd expands them at watch time —
                        # proof 142); python must expand too, or the reports
                        # land in a stray literal '$SPLUNK_HOME' dir.
                        return d.replace("$SPLUNK_HOME", SPLUNK_HOME)
        except OSError:
            continue
    return os.environ.get("BUCKET_ROLLER_LOG_DIR",
                          os.path.join(SPLUNK_HOME, "var", "log", "bucket_roller"))


LOG_DIR = _resolve_log_dir("bucket_roller_cm_counter.tsv")
MAIN_LOG = os.path.join(LOG_DIR, "bucket_roller.log")
AUDIT_LOG = os.path.join(LOG_DIR, "bucket_roller_audit.log")
REPL_TSV = os.path.join(LOG_DIR, "bucket_roller_cm_replication.tsv")
COUNTER_TSV = os.path.join(LOG_DIR, "bucket_roller_cm_counter.tsv")
# v1.6.3 br_scope=all: the SEPARATE live full-cluster meter (never proof).
COUNTER_ALL_TSV = os.path.join(LOG_DIR, "bucket_roller_cm_counter_all.tsv")

SCRIPT_STANZA_EXPANDED = "script://%s/etc/apps/%s/bin/cm_replication_poll.py" % (SPLUNK_HOME, APP)
SCRIPT_STANZA_LITERAL = "script://$SPLUNK_HOME/etc/apps/%s/bin/cm_replication_poll.py" % APP

PEER_KEY_RE = re.compile(r"^peers\.[^.]+\.server_name$")
URL_RE = re.compile(r"^https://([A-Za-z0-9._-]+):(\d{1,5})/?$")
LAG_SAMPLE_CAP = 20  # lagging_sample keeps at most 20 titles; count is exact

# v1.6.3 frozen proof scope — lockstep with bucket_roller_capture.py's
# write_run_file() header and bucket_roller_verify.py's RUN_HEADER_RE.
RUN_HEADER_RE = re.compile(
    r"^#\s+bucket_roller\s+session\s+run\s+v(\S+)\s+run_id=(\S+)\s+"
    r"phase=(\S+)\s+indexes=(\S+)\s+created=(\S+)")
# bucket dir name -> CM title generation (<latest>_<earliest>_<localId>).
DIR_GEN_RE = re.compile(r"^(?:db|rb|tb)_(\d+_\d+_\d+)$")

# v1.6.4 audit-evidenced migration scope: the audit actions that PROVE a
# migration touched an index on THIS node (GUID_RENAME per renamed bucket,
# SESSION_CAPTURE per captured index, SESSION_RUN per marked run,
# SESSION_VERIFY per verified run — older-version/full-mode runs leave
# GUID_RENAME even without session run files). The target_index field
# (audit schema position 4) names the index; "-" (node-level lines like
# CM_POLL) never enters the set. WARN/ERROR variants (SESSION_CAPTURE_WARN,
# GUID_RENAME_ERROR) are NOT evidence of a completed migration step and are
# excluded by exact action match. The UI panels derive the SAME set via SPL
# over index=bucket_roller sourcetype=bucket_roller:audit — index and file
# agree (the file is what the monitor ingests).
MIGRATION_ACTIONS = ("GUID_RENAME", "SESSION_RUN", "SESSION_CAPTURE", "SESSION_VERIFY")


def _migrated_indexes():
    """The audit-derived migrated-index set on this node — file truth of the
    audit log that feeds index=bucket_roller (sourcetype bucket_roller:audit,
    epoch|ISO|ACTION|index|detail). Durable even when run files are deleted.
    Shared by the poller's scope resolution and --resolve-migrated-indexes."""
    idxs = set()
    try:
        with open(AUDIT_LOG, encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.rstrip("\n").split("|", 4)
                if len(parts) >= 4 and parts[2] in MIGRATION_ACTIONS:
                    ti = parts[3].strip()
                    if ti and ti != "-":
                        idxs.add(ti)
    except OSError:
        pass
    return sorted(idxs)


GUID_CFG_RE = re.compile(r"^\s*guid\s*=\s*([0-9A-Fa-f-]{36})\s*$")


def _instance_guid():
    """This node's instance GUID ($SPLUNK_HOME/etc/instance.cfg) — the
    identity the rename appends to bucket dirs. v1.6.4 audit-scope fallback:
    with no (matching) session run files, a census bucket was renamed HERE
    iff its CM title GUID equals this GUID. Uppercased like the CLI's."""
    try:
        with open(os.path.join(SPLUNK_HOME, "etc", "instance.cfg")) as f:
            for line in f:
                m = GUID_CFG_RE.match(line)
                if m:
                    return m.group(1).upper()
    except OSError:
        pass
    return ""


def _title_localid(gen):
    """CM title middle token -> localId: the bare localId (9.4.16 lab shape)
    or the third component of a dirName generation triple."""
    parts = gen.split("_")
    return parts[2] if len(parts) == 3 else gen


def _conf_value(path, stanza, key):
    """Minimal single-stanza conf reader (file truth)."""
    cur = None
    try:
        with open(path) as f:
            for line in f:
                line = line.strip()
                if line.startswith("[") and line.endswith("]"):
                    cur = line[1:-1]
                elif cur == stanza and "=" in line and not line.startswith("#"):
                    k, v = line.split("=", 1)
                    if k.strip() == key:
                        return v.strip()
    except OSError:
        pass
    return ""


def _read_meta():
    meta = {}
    try:
        with open(META_CONF) as f:
            for line in f:
                line = line.strip()
                if "=" in line and not line.startswith(("#", "[")):
                    k, v = line.split("=", 1)
                    meta[k.strip()] = v.strip()
    except OSError:
        pass
    return meta


def _ensure_splunk_path():
    """v1.6.2 ROOT-CAUSE FIXES (live-proven on p1):
      1. orchestrator repro: manual poll with env -u SPLUNK_HOME ->
         'splunk.clilib.cli_common unavailable' — the import depends on
         splunkd's env/sys.path setup. Insert the RUNNING python version's
         <home>/lib/python3*/site-packages into sys.path BEFORE any
         splunk.clilib import (a Splunk install can carry SEVERAL python3.X
         site-packages dirs — p1: 3.7 AND 3.9; the wrong one shadows the
         interpreter's packages — pick the running version, else highest).
      2. orchestrator hard proof: cli_common reads os.environ["SPLUNK_DB"]
         AT IMPORT TIME -> KeyError: 'SPLUNK_DB' in bare/manual children.
         setdefault SPLUNK_HOME / SPLUNK_DB / LD_LIBRARY_PATH before the
         import (a detected env mismatch overrides SPLUNK_HOME with the
         derived home). Harmless under splunkd (all present)."""
    import glob
    os.environ.setdefault("SPLUNK_HOME", SPLUNK_HOME)
    os.environ.setdefault("SPLUNK_DB", os.path.join(SPLUNK_HOME, "var", "lib", "splunk"))
    os.environ.setdefault("LD_LIBRARY_PATH", os.path.join(SPLUNK_HOME, "lib"))
    if HOME_NOTE:  # env was wrong/absent — the derived home is the truth
        os.environ["SPLUNK_HOME"] = SPLUNK_HOME
    pref = os.path.join(SPLUNK_HOME, "lib",
                        "python%d.%d" % sys.version_info[:2], "site-packages")
    cands = [pref] if os.path.isdir(pref) else []
    cands += sorted(glob.glob(os.path.join(SPLUNK_HOME, "lib", "python3*", "site-packages")),
                    reverse=True)
    for sp in cands:
        if os.path.isdir(sp):
            if sp not in sys.path:
                sys.path.insert(0, sp)
            break  # the best-matching dir wins — never fall through to older


_ensure_splunk_path()


def _resolve_pw_conf():
    """Where did splunkd actually write the ciphertext stanza? App-local
    passwords.conf first, then system/local — same order as the handler.
    Live-proven 9.4.16 stanza name carries the TRAILING COLON
    ([credential:bucket_roller_cm:cm_credentials:]); the colon-less
    variant is tolerated, never normalized away. Returns path or None."""
    names = ("[%s]" % STANZA, "[%s]" % STANZA.rstrip(":"))
    for path in (PW_CONF, SYS_PW_CONF):
        try:
            with open(path) as f:
                text = f.read()
            if any(n in text for n in names):
                return path
        except OSError:
            continue
    return None


def _read_raw(pw_path):
    """Ciphertext from the resolved conf — trailing-colon stanza first
    (live-proven 9.4.16 shape), colon-less variant tolerated."""
    for stanza in (STANZA, STANZA.rstrip(":")):
        v = _conf_value(pw_path, stanza, "password")
        if v:
            return v
    return ""


def _write_status(stored, ok, reason, counts=None, extra=None):
    """cm_poll_status.json — non-secret, written on EVERY run (incl. the
    quiet exit) so the UI can always distinguish the states. home_note
    surfaces an env-vs-derived SPLUNK_HOME mismatch (paths only). v1.6.3:
    extra carries scope/run_ids (frozen proof provenance) + live_counts."""
    try:
        os.makedirs(STATUS_DIR, exist_ok=True)
        payload = {"ts": time.time(), "stored": stored, "ok": ok, "reason": reason}
        if counts:
            payload["counts"] = counts
        if extra:
            payload.update(extra)
        if HOME_NOTE:
            payload["home_note"] = HOME_NOTE
        _atomic_write(STATUS_JSON, json.dumps(payload) + "\n")
    except OSError:
        pass


def _log_home_note():
    """One main-log line when the env SPLUNK_HOME was wrong/absent and the
    app's own location was used instead (no secret — paths only)."""
    if not HOME_NOTE:
        return
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        with open(MAIN_LOG, "a") as f:
            f.write("[%s] [WARN] CM replication poll: %s\n"
                    % (time.strftime("%Y-%m-%d %H:%M:%S"), HOME_NOTE))
        os.chmod(MAIN_LOG, 0o644)
    except OSError:
        pass


def _audit(action, detail):
    """One audit line in the app's exact epoch|ISO|ACTION|index|detail
    schema (same normalization as the handler). Never carries a secret."""
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        now = time.time()
        iso = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(now))
        if iso and iso[-5] in "+-" and ":" not in iso[-5:]:
            iso = iso[:-2] + ":" + iso[-2:]
        with open(AUDIT_LOG, "a") as f:
            f.write("%d|%s|%s|-|%s\n" % (int(now), iso, action, detail))
        os.chmod(AUDIT_LOG, 0o644)
    except OSError:
        pass


def _counter_header():
    return "# bucket_roller CM counter v%s %s scope=frozen\n" % (
        VERSION, time.strftime("%Y-%m-%dT%H:%M:%S%z"))


def _warn(reason, hostport, code):
    """Honest WARN: one main-log line + a WARN counter file (+ STATE failed)
    + status ok=false with the reason CODE + one CM_POLL audit line.
    No secret anywhere."""
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        ts = time.strftime("%Y-%m-%d %H:%M:%S")
        with open(MAIN_LOG, "a") as f:
            f.write("[%s] [WARN] CM replication poll: %s — %s\n" % (ts, hostport, reason))
        os.chmod(MAIN_LOG, 0o644)
    except OSError:
        pass
    _atomic_write(COUNTER_TSV,
                  _counter_header() + "# WARN: %s scope=frozen\n# STATE: failed scope=frozen\n" % reason)
    _write_status(True, False, code)
    _audit("CM_POLL", "fail %s — %s" % (code, hostport))


def _atomic_write(path, text):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def _tls_verify():
    try:
        import splunk.clilib.cli_common as cc
        for stanza in (SCRIPT_STANZA_EXPANDED, SCRIPT_STANZA_LITERAL):
            v = cc.getConfKeyValue("inputs", stanza, "br_tls_verify")
            if v:
                return str(v).strip().lower() not in ("false", "0", "no")
    except Exception:
        pass
    return True  # default: verify


def _br_scope():
    """v1.6.3 inputs stanza key br_scope = migrated|all (default migrated).
    migrated: proof panels cover the FROZEN PRE set only. all: ADDITIONALLY
    write the live full-cluster counter (separate sourcetype/file) — a
    labelled live meter, never mixed into the proof panels. Same resolution
    pattern as _tls_verify: clilib first, then file truth (local, default)."""
    v = ""
    try:
        import splunk.clilib.cli_common as cc
        for stanza in (SCRIPT_STANZA_EXPANDED, SCRIPT_STANZA_LITERAL):
            v = cc.getConfKeyValue("inputs", stanza, "br_scope")
            if v:
                break
    except Exception:
        pass
    if not v:
        for conf in (os.path.join(APP_DIR, "local", "inputs.conf"),
                     os.path.join(APP_DIR, "default", "inputs.conf")):
            for stanza in (SCRIPT_STANZA_EXPANDED, SCRIPT_STANZA_LITERAL):
                v = _conf_value(conf, stanza, "br_scope")
                if v:
                    break
            if v:
                break
    return "all" if str(v).strip().lower() == "all" else "migrated"


def _frozen_proof_set():
    """The FROZEN migration-proof scope: union of the exact per-bucket PRE
    sets of ALL session run files on this node (completed + incomplete),
    deduped by bucket identity (index, creationTime, localId) — the pair that
    survives GUID_RENAME. Buckets arriving from ongoing ingestion are in NO
    PRE set, so they are excluded by construction: a migration proof settles
    at 100%, it never chases a live denominator. Returns (buckets, run_ids);
    each bucket = {idx, ct, lc, bucketId, gens} where gens are the CM-title
    generations observed in the run rows' dirName column (db_<gen>)."""
    buckets = {}
    run_ids = []
    try:
        entries = sorted(os.listdir(RUNS_DIR))
    except OSError:
        return [], []
    for name in entries:
        if not name.endswith(".tsv"):
            continue
        path = os.path.join(RUNS_DIR, name)
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                lines = f.read().splitlines()
        except OSError:
            continue
        if not lines:
            continue
        m = RUN_HEADER_RE.match(lines[0])
        if not m:
            continue  # not a session run file — never guessed at
        run_ids.append(m.group(2))
        for line in lines[1:]:
            if not line or line.startswith("#"):
                continue
            f = line.split("\t")
            if len(f) < 6 or not f[2].isdigit():
                continue
            idx, bid, ct, lc = f[0], f[1], f[3], f[4]
            key = (idx, ct, lc)
            b = buckets.get(key)
            if b is None:
                b = buckets[key] = {"idx": idx, "ct": ct, "lc": lc,
                                    "bucketId": bid, "gens": set()}
            g = DIR_GEN_RE.match(f[7] if len(f) > 7 else "")
            if g:
                b["gens"].add(g.group(1))
    return list(buckets.values()), run_ids


def _proof_maps(buckets):
    by_gen = {}
    by_identity = {}
    by_localid = {}
    for b in buckets:
        for g in b["gens"]:
            by_gen.setdefault((b["idx"], g), b)
        by_identity.setdefault((b["idx"], b["ct"], b["lc"]), b)
        by_localid.setdefault((b["idx"], b["lc"]), b)
    return by_gen, by_identity, by_localid


def _match_proof(idx, gen, by_gen, by_identity, by_localid):
    """CM title middle token -> frozen PRE bucket. Three observed shapes:
    1. the dirName generation recorded at PRE (db_<latest>_<earliest>_<local>);
    2. (creationTime, localId) parsed from a generation triple (survives a
       hot->warm roll between PRE and census);
    3. the middle token IS the bare localId — the LIVE Splunk 9.4.16 lab
       truth (p1 /u01, 2026-12-22: every cluster/master/buckets title is
       index~localId~GUID, e.g. br_fixtures~901001~<guid>, _internal~100~).
    localId is unique per index, so (idx, localId) is a sound identity."""
    b = by_gen.get((idx, gen))
    if b is not None:
        return b
    parts = gen.split("_")
    if len(parts) == 3:
        b = by_identity.get((idx, parts[1], parts[2]))
        if b is not None:
            return b
    return by_localid.get((idx, gen))


def _counter_text(per_index, run_ids=None, scope="frozen", audit_indexes=None):
    """Counter file text (header + columns + per-index rows + summary) — the
    v1.6.4 row contract: EVERY line carries the scope provenance token
    (header/summary trailing ' scope=<s>' / '\\tscope=<s>', data rows a
    trailing TAB scope column -> cc_scope) AND a run-provenance column
    (cc_run: the single covered run_id, 'multi' for a multi-run union, '-'
    when no session run files back the scope). Pre-1.6.4 rows have neither
    field and can never pass the proof panels' filter. run_ids (frozen proof
    only) names the covered runs; audit_indexes names the audit evidence."""
    iso = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    runv = run_ids[0] if run_ids and len(run_ids) == 1 else ("multi" if run_ids else "-")
    lines = [
        "# bucket_roller CM counter v%s %s scope=%s" % (VERSION, iso, scope),
        "# idx\ttotal_buckets\treplicated\tpct\tlagging_count\tlagging_sample\tscope\trun_id",
    ]
    if audit_indexes:
        lines.append("# audit: %s" % ",".join(audit_indexes))
    if run_ids:
        lines.append("# runs: %s" % ",".join(run_ids))
    tot_buckets = tot_replicated = 0
    for idx in sorted(per_index, key=lambda i: (-per_index[i]["total"], i)):
        agg = per_index[idx]
        pct = round(agg["replicated"] * 100.0 / agg["total"], 1) if agg["total"] else 0.0
        sample = ",".join(agg["lagging"][:LAG_SAMPLE_CAP])
        lines.append("%s\t%d\t%d\t%.1f\t%d\t%s\t%s\t%s"
                     % (idx, agg["total"], agg["replicated"], pct,
                        len(agg["lagging"]), sample, scope, runv))
        tot_buckets += agg["total"]
        tot_replicated += agg["replicated"]
    lines.append("# summary\tindexes=%d\tbuckets=%d\treplicated=%d\tscope=%s"
                 % (len(per_index), tot_buckets, tot_replicated, scope))
    return "\n".join(lines) + "\n", tot_buckets, tot_replicated


def _named_proof_state(hostport, state, pending_reason, audit_detail, audit_indexes=None):
    """Shared writer for the named proof states (no CM fetch needed): status
    + counter STATE marker + PENDING replication file + one CM_POLL audit
    line. v1.6.4: every line carries the scope provenance token so the
    proof panels render the state (and never pre-1.6.4 rows)."""
    _write_status(True, None, state,
                  extra={"scope": "frozen", "run_ids": [],
                         "audit_indexes": audit_indexes or []})
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        _atomic_write(COUNTER_TSV,
                      _counter_header() + "# STATE: %s scope=frozen\n" % state)
        iso = time.strftime("%Y-%m-%dT%H:%M:%S%z")
        _atomic_write(REPL_TSV,
                      "# bucket_roller replication proof v%s %s scope=frozen\n"
                      "# PENDING: %s scope=frozen\n"
                      % (VERSION, iso, pending_reason))
    except OSError:
        pass
    _audit("CM_POLL", audit_detail)
    return 0


def _no_migration_evidence(hostport):
    """v1.6.4 named state: the audit on this node carries NO migration
    evidence (no GUID_RENAME / SESSION_RUN / SESSION_CAPTURE target_index).
    No fetch, no flood — the proof panels show the named state only."""
    return _named_proof_state(
        hostport, "no-migration-evidence",
        "no-migration-evidence — no migration evidence in this node's audit "
        "(index=bucket_roller action=GUID_RENAME / SESSION_RUN / SESSION_CAPTURE / SESSION_VERIFY). "
        "Run a migration (Start Migration view) first; the proof panels cover only "
        "audit-evidenced indexes. For the live cluster census set br_scope=all on "
        "the poller stanza (CM Proof view).",
        "no-migration-evidence — no GUID_RENAME/SESSION_RUN/SESSION_CAPTURE/SESSION_VERIFY audit rows on this node")


def _no_migration_scope(hostport, audit_indexes=None):
    """LEGACY named state (v1.6.3 vocabulary, kept for the transforms/JS
    back-compat pins). v1.6.4: the poller itself emits no-migration-evidence
    when the audit sources yield nothing; run files are optional enrichment,
    so an empty PRE set is never an empty state on its own."""
    return _named_proof_state(
        hostport, "no-migration-scope",
        "no-migration-scope — no session PRE capture on this node yet; the proof "
        "panels cover the frozen PRE bucket set of session runs, intersected with "
        "the audit-evidenced indexes. Run a session migration (Start Migration view) "
        "first, or set br_scope=all on the poller stanza for the live cluster census "
        "(CM Proof view).",
        "no-migration-scope — no session PRE run files on this node",
        audit_indexes=audit_indexes)


def _fetch_buckets(cm_url, cm_user, cm_pass, verify):
    url = cm_url.rstrip("/") + "/services/cluster/master/buckets?count=-1&output_mode=json"
    req = urllib.request.Request(url)
    token = base64.b64encode(("%s:%s" % (cm_user, cm_pass)).encode()).decode()
    req.add_header("Authorization", "Basic " + token)
    ctx = None
    if not verify:
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    with urllib.request.urlopen(req, timeout=60, context=ctx) as resp:
        return json.loads(resp.read().decode())


def _peers_of(content):
    """peers_total + host_list — the foreach peers.*.server_name idiom.
    Handles both flattened dotted keys and a nested peers dict."""
    names = []
    peers = content.get("peers")
    if isinstance(peers, dict):
        for p in peers.values():
            if isinstance(p, dict) and p.get("server_name"):
                names.append(str(p["server_name"]))
    for k, v in content.items():
        if PEER_KEY_RE.match(k) and v:
            names.append(str(v))
    return len(names), sorted(set(names))


def _exc_code(e):
    """Exception -> masked reason CODE (same vocabulary as the handler's
    immediate connection test). Type/code only, never request material."""
    if isinstance(e, urllib.error.HTTPError):
        return "http-%d" % e.code
    if isinstance(e, ssl.SSLError):
        return "tls"
    if isinstance(e, (socket.timeout, TimeoutError)):
        return "timeout"
    if isinstance(e, urllib.error.URLError):
        r = e.reason
        if isinstance(r, ssl.SSLError):
            return "tls"
        if isinstance(r, socket.gaierror):
            return "dns"
        if isinstance(r, (socket.timeout, TimeoutError)):
            return "timeout"
        return "conn-refused"
    return "conn-refused"


def _quiet_exit():
    """OPT-IN quiet exit: no stdout, no network, no replication report —
    but v1.6.2 writes the non-secret not-configured state (status file +
    counter marker + one CM_POLL audit line) so the views can SAY
    'not configured' instead of an ambiguous silence. With a SPLUNK_HOME
    mismatch the state is wrong-home (restart-or-env), never silence."""
    reason = "wrong-home" if HOME_NOTE else "not-configured"
    _write_status(False, None, reason)
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        _atomic_write(COUNTER_TSV, _counter_header() + "# STATE: %s scope=frozen\n" % reason)
    except OSError:
        pass
    _audit("CM_POLL", reason)
    return 0


def main():
    _log_home_note()
    pw_path = _resolve_pw_conf()
    raw = _read_raw(pw_path) if pw_path else ""
    meta = _read_meta()
    cm_url = meta.get("cm_url", "")
    cm_user = meta.get("cm_user", "")
    if not raw or not cm_url or not cm_user:
        return _quiet_exit()
    m = URL_RE.match(cm_url)
    hostport = "%s:%s" % (m.group(1), m.group(2)) if m else cm_url

    try:
        import splunk.clilib.cli_common as cc
    except Exception as e:
        # v1.6.2 UNMASK: the real exception type + message (import-time
        # errors carry no secret — e.g. KeyError: 'SPLUNK_DB'), not the
        # misleading generic "module unavailable".
        _warn("Splunk crypto import failed (%s: %s) — check the Splunk python "
              "env (SPLUNK_HOME/SPLUNK_DB/LD_LIBRARY_PATH)" % (type(e).__name__, e),
              hostport, "decrypt-failed")
        return 0
    try:
        cm_pass = cc.decrypt(raw, setEnv=True)
    except Exception as e:
        _warn("stored credential decrypt raised (%s: %s) — re-save it in CM Setup"
              % (type(e).__name__, e), hostport, "decrypt-failed")
        return 0
    if not cm_pass:
        _warn("stored credential could not be decrypted by Splunk — re-save it in CM Setup",
              hostport, "decrypt-failed")
        return 0

    # ---- v1.6.4 scope resolution BEFORE the fetch -------------------------
    # PRIMARY: the audit-derived migrated-index set on this node (older-
    # version/full-mode runs leave audit events without run files). Empty
    # audit set -> named no-migration-evidence state, no fetch. Run files
    # are OPTIONAL enrichment: frozen PRE buckets intersected with the
    # audit set (scope=frozen); absent/no intersection -> census buckets of
    # audit-evidenced indexes carrying THIS node's instance GUID (scope=audit).
    # br_scope=all: additionally write the SEPARATE live full-cluster counter.
    scope = _br_scope()
    audit_indexes = _migrated_indexes()
    if not audit_indexes and scope != "all":
        return _no_migration_evidence(hostport)
    proof_buckets, run_ids = _frozen_proof_set()
    if proof_buckets:
        audset = set(audit_indexes)
        proof_buckets = [b for b in proof_buckets if b["idx"] in audset]
    if proof_buckets:
        proof_scope = "frozen"
    else:
        proof_scope = "audit"  # node-GUID census identity (run files optional)
        run_ids = []

    try:
        data = _fetch_buckets(cm_url, cm_user, cm_pass, _tls_verify())
    except urllib.error.HTTPError as e:
        reason = ("CM refused the stored credential (HTTP %d) — re-save it in CM Setup" % e.code
                  if e.code in (401, 403) else "CM returned HTTP %d" % e.code)
        _warn(reason, hostport, "http-%d" % e.code)
        return 0
    except Exception as e:
        _warn("CM not reachable (%s)" % type(e).__name__, hostport, _exc_code(e))
        return 0
    finally:
        cm_pass = None  # drop the reference; plaintext lives only in memory

    entries = data.get("entry", [])
    iso = time.strftime("%Y-%m-%dT%H:%M:%S%z")

    # ---- live full-cluster census (br_scope=all ONLY, separate file) ------
    live_counts = None
    if scope == "all":
        all_per_index = {}
        for e in entries:
            content = e.get("content", {})
            title = content.get("title") or e.get("title") or e.get("name") or ""
            if "~" not in title:
                continue
            idx = title.split("~")[0]
            cnt, _hosts = _peers_of(content)
            agg = all_per_index.setdefault(idx, {"total": 0, "replicated": 0,
                                                 "lagging": []})
            agg["total"] += 1
            if cnt >= 2:
                agg["replicated"] += 1
            else:
                agg["lagging"].append(title)
        all_text, all_buckets, all_replicated = _counter_text(all_per_index, scope="live")
        try:
            os.makedirs(LOG_DIR, exist_ok=True)
            _atomic_write(COUNTER_ALL_TSV, all_text)
        except OSError as e:
            _warn("cannot write report files (%s)" % type(e).__name__, hostport,
                  "write-error")
            return 0
        live_counts = {"indexes": len(all_per_index), "buckets": all_buckets,
                       "replicated": all_replicated}

    if not audit_indexes:
        # br_scope=all with no migration evidence: the live meter is written;
        # the PROOF surfaces carry the named no-migration-evidence state.
        return _no_migration_evidence(hostport)

    runv = run_ids[0] if len(run_ids) == 1 else ("multi" if run_ids else "-")
    repl_lines = [
        "# bucket_roller replication proof v%s %s scope=%s" % (VERSION, iso, proof_scope),
        "# index\tguid\tbucketId\thosts\thost_list\tverdict\tscope\trun_id",
        "# audit: %s" % ",".join(audit_indexes),
    ]
    if run_ids:
        repl_lines.append("# runs: %s" % ",".join(run_ids))
    per_index = {}
    checked = npass = nfail = 0

    if proof_scope == "audit":
        # ---- audit scope, no (matching) run files: node-GUID identity ------
        # A census bucket was renamed HERE iff its title GUID == this node's
        # instance GUID; only audit-evidenced indexes; replica copies deduped
        # by (index, localId). New buckets without the node GUID never enter.
        node_guid = _instance_guid()
        if not node_guid:
            _warn("cannot read this node's instance GUID (etc/instance.cfg) — "
                  "the audit-scope proof needs it to identify buckets renamed here",
                  hostport, "instance-guid-unreadable")
            return 0
        audset = set(audit_indexes)
        matched = {}   # (idx, localId) -> (cnt, hosts, title, guid)
        for e in entries:
            content = e.get("content", {})
            title = content.get("title") or e.get("title") or e.get("name") or ""
            if "~" not in title:
                continue
            parts = title.split("~")
            idx = parts[0]
            gen = parts[1] if len(parts) > 1 else ""
            guid = parts[2].upper() if len(parts) > 2 else "-"
            if idx not in audset or guid != node_guid:
                continue  # not audit-evidenced / not renamed on this node
            key = (idx, _title_localid(gen))
            cnt, hosts = _peers_of(content)
            prev = matched.get(key)
            if prev is None or (cnt >= 2 and prev[0] < 2):
                matched[key] = (cnt, hosts, title, guid)
        for (idx, _lc), (cnt, hosts, title, guid) in sorted(matched.items()):
            agg = per_index.setdefault(idx, {"total": 0, "replicated": 0,
                                             "lagging": []})
            verdict = "PASS" if cnt >= 2 else "FAIL"
            repl_lines.append("%s\t%s\t%s\t%d\t%s\t%s\t%s\t%s"
                              % (idx, guid, title, cnt, " ".join(hosts),
                                 verdict, proof_scope, runv))
            checked += 1
            agg["total"] += 1
            if verdict == "PASS":
                npass += 1
                agg["replicated"] += 1
            else:
                nfail += 1
                agg["lagging"].append(title)
    else:
        # ---- frozen proof: match census titles to the PRE set --------------
        by_gen, by_identity, by_localid = _proof_maps(proof_buckets)
        proof_indexes = {b["idx"] for b in proof_buckets}
        for b in proof_buckets:
            agg = per_index.setdefault(b["idx"], {"total": 0, "replicated": 0,
                                                  "lagging": []})
            agg["total"] += 1  # FROZEN denominator — new buckets never enter
        matched = {}   # (idx, ct, lc) -> (cnt, hosts, title, guid)
        for e in entries:
            content = e.get("content", {})
            # Live CM JSON shape (p1 lab, 9.4.16): the bucket title travels in
            # entry["name"] (content carries index/peers/etc, no title key).
            title = content.get("title") or e.get("title") or e.get("name") or ""
            if "~" not in title:
                continue
            parts = title.split("~")
            idx = parts[0]
            gen = parts[1] if len(parts) > 1 else ""
            guid = parts[2].upper() if len(parts) > 2 else "-"
            if idx.startswith("_") and idx not in proof_indexes:
                continue  # internal indexes excluded unless present in the set
            b = _match_proof(idx, gen, by_gen, by_identity, by_localid)
            if b is None:
                continue  # NEW bucket — in no PRE set, excluded by construction
            key = (b["idx"], b["ct"], b["lc"])
            cnt, hosts = _peers_of(content)
            prev = matched.get(key)
            if prev is None or (cnt >= 2 and prev[0] < 2):
                matched[key] = (cnt, hosts, title, guid)
        for b in proof_buckets:
            key = (b["idx"], b["ct"], b["lc"])
            agg = per_index[b["idx"]]
            m = matched.get(key)
            if m is not None:
                cnt, hosts, title, guid = m
                verdict = "PASS" if cnt >= 2 else "FAIL"
                repl_lines.append("%s\t%s\t%s\t%d\t%s\t%s\t%s\t%s"
                                  % (b["idx"], guid, title, cnt, " ".join(hosts),
                                     verdict, proof_scope, runv))
                checked += 1
                if verdict == "PASS":
                    npass += 1
                    agg["replicated"] += 1
                else:
                    nfail += 1
                    agg["lagging"].append(title)
            else:
                # Frozen bucket absent from the CM census: honest FAIL (not yet
                # visible/replicated) — the proof denominator never shrinks.
                bid_parts = b["bucketId"].split("~")
                guid = bid_parts[2].upper() if len(bid_parts) > 2 else "-"
                repl_lines.append("%s\t%s\t%s\t0\t-\tFAIL\t%s\t%s"
                                  % (b["idx"], guid, b["bucketId"], proof_scope, runv))
                checked += 1
                nfail += 1
                agg["lagging"].append(b["bucketId"] + " (absent from CM census)")
    repl_lines.append("# summary\tchecked=%d\tpass=%d\tfail=%d\tscope=%s"
                      % (checked, npass, nfail, proof_scope))

    counter_text, tot_buckets, tot_replicated = _counter_text(
        per_index, run_ids, scope=proof_scope, audit_indexes=audit_indexes)

    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        _atomic_write(REPL_TSV, "\n".join(repl_lines) + "\n")
        _atomic_write(COUNTER_TSV, counter_text)
    except OSError as e:
        _warn("cannot write report files (%s)" % type(e).__name__, hostport, "write-error")
        return 0
    # v1.6.2: explicit ok provenance — status file (counts for the UI) +
    # ONE CM_POLL audit line. No secret, only counts. v1.6.3: the status
    # names the frozen scope + the run_ids it covers (+ live_counts when
    # br_scope=all wrote the separate live meter).
    counts = {"indexes": len(per_index), "buckets": tot_buckets,
              "replicated": tot_replicated}
    extra = {"scope": proof_scope, "run_ids": run_ids,
             "audit_indexes": audit_indexes}
    if live_counts is not None:
        extra["live_counts"] = live_counts
    _write_status(True, True, "", counts, extra=extra)
    if proof_scope == "frozen":
        _audit("CM_POLL", "ok indexes=%d buckets=%d replicated=%d scope=frozen runs=%s — %s"
               % (len(per_index), tot_buckets, tot_replicated,
                  ",".join(run_ids), hostport))
    else:
        _audit("CM_POLL", "ok indexes=%d buckets=%d replicated=%d scope=audit evidence=%s — %s"
               % (len(per_index), tot_buckets, tot_replicated,
                  ",".join(audit_indexes), hostport))
    return 0


def _resolve_for_shell():
    """--resolve-for-shell (v1.6.2 unification, bucket_roller.sh): print
    host / port / user / pass of the STORED credential as 4 lines for the
    CLI replication-proof path. The plaintext travels ONLY on this stdout
    pipe into unexported shell variables — never env, argv or a log; the
    ciphertext is decrypted in memory (setEnv=True). Exit 1 silently when
    nothing is stored/resolvable. No status/audit side effects."""
    pw_path = _resolve_pw_conf()
    meta = _read_meta()
    if not pw_path or not meta.get("cm_url") or not meta.get("cm_user"):
        return 1
    m = URL_RE.match(meta["cm_url"])
    if not m:
        return 1
    raw = _read_raw(pw_path)
    if not raw:
        return 1
    try:
        import splunk.clilib.cli_common as cc
    except Exception:
        return 1
    try:
        cm_pass = cc.decrypt(raw, setEnv=True)
    except Exception:
        return 1
    if not cm_pass or "\n" in cm_pass or "\r" in cm_pass:
        return 1
    sys.stdout.write("%s\n%s\n%s\n%s\n" % (m.group(1), m.group(2),
                                           meta["cm_user"], cm_pass))
    return 0


if __name__ == "__main__":
    if "--resolve-for-shell" in sys.argv[1:]:
        sys.exit(_resolve_for_shell())
    if "--resolve-migrated-indexes" in sys.argv[1:]:
        # v1.6.4 shell-consumer helper (same --resolve-for-shell style): the
        # audit-derived migrated-index set, one index per line. Exit 1 when
        # the set is empty. No network, no status/audit side effects.
        _idxs = _migrated_indexes()
        if _idxs:
            sys.stdout.write("\n".join(_idxs) + "\n")
        sys.exit(0 if _idxs else 1)
    try:
        sys.exit(main())
    except Exception as exc:
        # Never a crash loop: the scripted input must always exit quietly.
        # Only the exception TYPE is surfaced — no request material, no secret.
        try:
            meta = _read_meta()
            m = URL_RE.match(meta.get("cm_url", ""))
            hp = "%s:%s" % (m.group(1), m.group(2)) if m else "(unknown CM)"
            _warn("unexpected poller error (%s)" % type(exc).__name__, hp,
                  "unexpected-error")
        except Exception:
            pass
        sys.exit(0)
