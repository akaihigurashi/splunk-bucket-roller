#!/usr/bin/env python3
"""cm_replication_poll — v1.6.2 opt-in CM replication poller (scripted input).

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
  4. writes TWO files into the tool's log dir (atomic tmp+rename), ingested
     by the app's monitor stanzas:
       bucket_roller_cm_replication.tsv — sourcetype bucket_roller:replication,
         the EXISTING v1.4.0 row contract (header/columns/rows/summary), so
         the existing Replication view fills unchanged.
       bucket_roller_cm_counter.tsv — sourcetype bucket_roller:cm_counter,
         per-index counter rows for the CM Proof view's native panel.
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
CM bucket titles are index~generation~GUID — the CM's bucket identifier
(title) travels in the bucketId column; guid is uppercased like the CLI's.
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

VERSION = "1.6.2"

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
                        return os.path.dirname(line[len("[monitor://"):-1])
        except OSError:
            continue
    return os.environ.get("BUCKET_ROLLER_LOG_DIR",
                          os.path.join(SPLUNK_HOME, "var", "log", "bucket_roller"))


LOG_DIR = _resolve_log_dir("bucket_roller_cm_counter.tsv")
MAIN_LOG = os.path.join(LOG_DIR, "bucket_roller.log")
AUDIT_LOG = os.path.join(LOG_DIR, "bucket_roller_audit.log")
REPL_TSV = os.path.join(LOG_DIR, "bucket_roller_cm_replication.tsv")
COUNTER_TSV = os.path.join(LOG_DIR, "bucket_roller_cm_counter.tsv")

SCRIPT_STANZA_EXPANDED = "script://%s/etc/apps/%s/bin/cm_replication_poll.py" % (SPLUNK_HOME, APP)
SCRIPT_STANZA_LITERAL = "script://$SPLUNK_HOME/etc/apps/%s/bin/cm_replication_poll.py" % APP

PEER_KEY_RE = re.compile(r"^peers\.[^.]+\.server_name$")
URL_RE = re.compile(r"^https://([A-Za-z0-9._-]+):(\d{1,5})/?$")
LAG_SAMPLE_CAP = 20  # lagging_sample keeps at most 20 titles; count is exact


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


def _write_status(stored, ok, reason, counts=None):
    """cm_poll_status.json — non-secret, written on EVERY run (incl. the
    quiet exit) so the UI can always distinguish the states. home_note
    surfaces an env-vs-derived SPLUNK_HOME mismatch (paths only)."""
    try:
        os.makedirs(STATUS_DIR, exist_ok=True)
        payload = {"ts": time.time(), "stored": stored, "ok": ok, "reason": reason}
        if counts:
            payload["counts"] = counts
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
    return "# bucket_roller CM counter v%s %s\n" % (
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
                  _counter_header() + "# WARN: %s\n# STATE: failed\n" % reason)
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
        _atomic_write(COUNTER_TSV, _counter_header() + "# STATE: %s\n" % reason)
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
    repl_lines = [
        "# bucket_roller replication proof v%s %s" % (VERSION, iso),
        "# index\tguid\tbucketId\thosts\thost_list\tverdict",
    ]
    per_index = {}
    checked = npass = nfail = 0
    for e in entries:
        content = e.get("content", {})
        # Live CM JSON shape (p1 lab, 9.4.16): the bucket title travels in
        # entry["name"] (content carries index/peers/etc, no title key).
        title = content.get("title") or e.get("title") or e.get("name") or ""
        if "~" not in title:
            continue
        parts = title.split("~")
        idx = parts[0]
        guid = parts[2].upper() if len(parts) > 2 else "-"
        cnt, hosts = _peers_of(content)
        verdict = "PASS" if cnt >= 2 else "FAIL"
        repl_lines.append("%s\t%s\t%s\t%d\t%s\t%s"
                          % (idx, guid, title, cnt, " ".join(hosts), verdict))
        checked += 1
        if verdict == "PASS":
            npass += 1
        else:
            nfail += 1
        agg = per_index.setdefault(idx, {"total": 0, "replicated": 0, "lagging": []})
        agg["total"] += 1
        if cnt >= 2:
            agg["replicated"] += 1
        else:
            agg["lagging"].append(title)
    repl_lines.append("# summary\tchecked=%d\tpass=%d\tfail=%d" % (checked, npass, nfail))

    counter_lines = [
        "# bucket_roller CM counter v%s %s" % (VERSION, iso),
        "# idx\ttotal_buckets\treplicated\tpct\tlagging_count\tlagging_sample",
    ]
    tot_buckets = tot_replicated = 0
    for idx in sorted(per_index, key=lambda i: (-per_index[i]["total"], i)):
        agg = per_index[idx]
        pct = round(agg["replicated"] * 100.0 / agg["total"], 1) if agg["total"] else 0.0
        sample = ",".join(agg["lagging"][:LAG_SAMPLE_CAP])
        counter_lines.append("%s\t%d\t%d\t%.1f\t%d\t%s"
                             % (idx, agg["total"], agg["replicated"], pct,
                                len(agg["lagging"]), sample))
        tot_buckets += agg["total"]
        tot_replicated += agg["replicated"]
    counter_lines.append("# summary\tindexes=%d\tbuckets=%d\treplicated=%d"
                         % (len(per_index), tot_buckets, tot_replicated))

    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        _atomic_write(REPL_TSV, "\n".join(repl_lines) + "\n")
        _atomic_write(COUNTER_TSV, "\n".join(counter_lines) + "\n")
    except OSError as e:
        _warn("cannot write report files (%s)" % type(e).__name__, hostport, "write-error")
        return 0
    # v1.6.2: explicit ok provenance — status file (counts for the UI) +
    # ONE CM_POLL audit line. No secret, only counts.
    counts = {"indexes": len(per_index), "buckets": tot_buckets,
              "replicated": tot_replicated}
    _write_status(True, True, "", counts)
    _audit("CM_POLL", "ok indexes=%d buckets=%d replicated=%d — %s"
           % (len(per_index), tot_buckets, tot_replicated, hostport))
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
