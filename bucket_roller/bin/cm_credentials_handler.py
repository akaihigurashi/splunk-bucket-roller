#!/usr/bin/env python3
"""br_cm_credentials — v1.6.3 custom REST handler for CM credential setup.

OWNER ORDER (2026-12-22): store cluster-manager credentials in the app,
encrypted with Splunk's own method, so the replication checks can run
automatically. Password is WRITE-ONLY: never displayed after save, never
logged, never in a URL. Without stored credentials the app behaves exactly
as before (session mode untouched) — the poller exits quietly.

v1.6.2 (owner complaint 2026-12-22: "I can add credentials but you don't
even tell me if connection succeeded"): save now reports TWO facts —
storage AND an immediate live connection test with the submitted credential
IN MEMORY (GET <cm>/services/server/info, Basic auth, 10 s timeout, TLS
verify per br_tls_verify). The credential is ALWAYS stored (the CM may be
temporarily down); the connection verdict is honest and masked: ok carries
"reachable, authenticated as <user>, Splunk <version>", failure carries a
reason CODE only (http-401/http-403/http-<code>/timeout/dns/tls/conn-refused)
— never the secret. GET ?action=test re-runs the same test against the
STORED credential (decrypted in memory via clilib, setEnv=True). On a
successful save-test ONE immediate poller run is spawned detached
(setsid nohup, brstart launcher pattern, launcher log) so the views fill
within ~a minute instead of waiting for the next 5-minute tick.
Audit: CM_CREDS_TESTED user@host + ok/reason only.

v1.6.2 also derives SPLUNK_HOME robustly (sane env wins, else the file's
own location, else /opt/splunk — a wrong/absent env is noted, never
silently trusted; root cause of the live /u01-node "no automatic poll yet"
incident, shared contract with the poller).

MECHANISM (lab-proved on p1, Splunk 9.4.16, 2026-12-22 — evidence:
/tmp/opencode/audit-20261222/cred-proof/PROOF.md + NN.log):
  Splunk's native storage/passwords endpoint. POSTing a credential through
  splunkd REST with the REQUESTING ADMIN's sessionKey makes splunkd itself
  encrypt the password ($7$, AES-GCM — Splunk's own crypto) and write
  CIPHERTEXT ONLY to etc/apps/bucket_roller/local/passwords.conf. No
  plaintext ever touches argv, a URL, a log line or this handler's response.
  Contrast proved live: every conf read path (btool, EAI configs endpoint,
  clilib getConfKeyValue) returns the RAW $7$ blob — nothing auto-decrypts;
  the poller decrypts explicitly via splunk.clilib.cli_common.decrypt
  (setEnv=True: ciphertext via environment, never argv), in memory only.

ENDPOINT (default/restmap.conf [script:brcmcreds], admin-only capability
bucket_roller_cm_creds enforced by splunkd via restmap `capability =`):
  POST   /servicesNS/nobody/bucket_roller/br_cm_credentials
         args: cm_url (https://host:port), cm_user, password  -> save
         Response: stored=true PLUS connection={ok,detail|reason} — the
         live test verdict, separate from the storage fact.
  GET    same URL -> masked status ONLY (stored, user@host, saved_ts).
         Never fetches or returns clear_password / the stored secret.
  GET    same URL ?action=test -> live connection test of the STORED
         credential (file read + clilib decrypt in memory, setEnv=True);
         same masked verdict shape, audit CM_CREDS_TESTED.
  DELETE same URL -> remove credential + metadata, audit CM_CREDS_CLEARED.

Non-secret metadata (cm_url, cm_user, saved_ts) lives in
local/cm_credentials.conf [cm] — plaintext by design, it is not a secret.
Audit lines (bucket_roller_audit.log, the app's epoch|ISO|ACTION|index|detail
schema): CM_CREDS_SAVED / CM_CREDS_TESTED / CM_CREDS_CLEARED with user@host
plus (for TESTED) ok/reason code only.

Handler contract (primary source: /opt/splunk/lib/python3.9/site-packages/
splunk/rest/__init__.py dispatch + BaseRestHandler, read live on p1):
subclass BaseRestHandler, implement handle_GET/handle_POST/handle_DELETE;
self.args merges query+form args; self.sessionKey is the requesting user's
session; self.response carries the reply.
"""

import base64
import json
import os
import re
import socket
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.request

from splunk.rest import BaseRestHandler
import splunk.rest as rest

VERSION = "1.7.0"

APP = "bucket_roller"
REALM = "bucket_roller_cm"
CRED_NAME = "cm_credentials"
# storage/passwords entry name when a realm is set (lab-proved on p1):
ENTRY_NAME = "%s:%s:" % (REALM, CRED_NAME)
STANZA = "credential:%s" % ENTRY_NAME


def _resolve_splunk_home():
    """v1.6.2 ROOT-CAUSE FIX (owner live incident: /u01/splunk node, the
    scripted-input child lacked SPLUNK_HOME -> the naive env default
    resolved /opt/splunk -> passwords.conf 'not found' -> silent forever
    'not configured'). NEVER silently trust a wrong env value:
      1. env override IF set AND <env>/etc/apps/<app> exists;
      2. ELSE derive from this file's own location (bin/ is always
         <home>/etc/apps/bucket_roller/bin — four levels up), sanity:
         absolute, not '/', must contain etc/apps/bucket_roller;
      3. ELSE a structurally-valid env (<env>/etc/apps exists), ELSE the
         packaged /opt/splunk last resort.
    Returns (home, note) — note names an env-vs-derived mismatch (paths
    only, no secret) for the status file / log / UI."""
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
# v1.6.2: splunkd MAY place the storage/passwords entry in system/local
# instead of the app's local/ — the resolver checks app-local FIRST (the
# lab-proved 9.4.16 location for /servicesNS/nobody/<app>/storage/passwords),
# then system-local. Handler AND poller share the same resolution order.
SYS_PW_CONF = os.path.join(SPLUNK_HOME, "etc", "system", "local", "passwords.conf")
# Poll status file (poller writes it on EVERY run incl. the quiet exit; the
# handler reads it for the four-state status and writes pending/not-configured
# transitions itself). Non-secret: ts/stored/ok/reason/counts only.
STATUS_DIR = os.path.join(SPLUNK_HOME, "var", "lib", "bucket-roller")
STATUS_JSON = os.path.join(STATUS_DIR, "cm_poll_status.json")
COUNTER_TSV_NAME = "bucket_roller_cm_counter.tsv"


def _resolve_log_dir(anchor_file):
    """Audit where ingestion actually watches: the app's effective monitor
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


LOG_DIR = _resolve_log_dir("bucket_roller_audit.log")
AUDIT_LOG = os.path.join(LOG_DIR, "bucket_roller_audit.log")
# Same launcher log the brstart CSC appends to (runtime files live OUTSIDE
# the app dir — wiped on redeploy otherwise).
LAUNCHER_LOG = os.path.join(LOG_DIR, "bucket_roller_launcher.log")
POLL_SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                           "cm_replication_poll.py")

# br_tls_verify is read from the poller's inputs stanza — ONE setting for
# both the immediate test and the scheduled polls (same stanzas as the poller).
SCRIPT_STANZA_EXPANDED = "script://%s/etc/apps/%s/bin/cm_replication_poll.py" % (SPLUNK_HOME, APP)
SCRIPT_STANZA_LITERAL = "script://$SPLUNK_HOME/etc/apps/%s/bin/cm_replication_poll.py" % APP

URL_RE = re.compile(r"^https://([A-Za-z0-9._-]+):(\d{1,5})/?$")


def _audit(action, detail):
    """One audit line in the app's exact schema. Never carries a secret."""
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        now = time.time()
        iso = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(now))
        # %z renders +HHMM; the script's date -Iseconds renders +HH:MM —
        # normalize to the same shape the br-extract-audit regex expects.
        if iso and iso[-5] in "+-" and ":" not in iso[-5:]:
            iso = iso[:-2] + ":" + iso[-2:]
        with open(AUDIT_LOG, "a") as f:
            f.write("%d|%s|%s|-|%s\n" % (int(now), iso, action, detail))
        os.chmod(AUDIT_LOG, 0o644)
    except OSError:
        pass  # audit failure must not leak the secret via an exception path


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
    """v1.6.2 ROOT-CAUSE FIXES (shared with the poller, live-proven on p1):
    the splunk.clilib import depends on splunkd's env/sys.path setup —
    insert the RUNNING python version's <home>/lib/python3*/site-packages
    into sys.path BEFORE any splunk.clilib import (several python3.X dirs
    can exist — p1: 3.7 AND 3.9; pick the running version, else highest).
    cli_common also reads os.environ["SPLUNK_DB"] AT IMPORT TIME
    (KeyError: 'SPLUNK_DB' in bare children) — setdefault SPLUNK_HOME /
    SPLUNK_DB / LD_LIBRARY_PATH first; a detected env mismatch overrides
    SPLUNK_HOME with the derived home. Harmless under splunkd."""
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
    """File truth: WHERE did splunkd actually write the ciphertext stanza?
    App-local passwords.conf first (lab-proved 9.4.16 location), then
    system/local/passwords.conf. The live stanza name carries the TRAILING
    COLON ([credential:bucket_roller_cm:cm_credentials:]); the colon-less
    variant is tolerated, never normalized away. Returns the path, or None
    when the stanza exists in neither. (No REST GET — the storage/passwords
    GET response carries clear_password; this handler must never touch it.)"""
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


def _credential_present():
    return _resolve_pw_conf() is not None


def _read_poll_status():
    """The poller's status file (non-secret). None when absent/unreadable."""
    try:
        with open(STATUS_JSON) as f:
            st = json.load(f)
        return st if isinstance(st, dict) else None
    except (OSError, ValueError):
        return None


def _write_poll_status(stored, ok, reason, counts=None):
    """Same schema the poller writes: {ts, stored, ok, reason, counts?}.
    ok=None means 'no verdict yet' (pending / not configured)."""
    try:
        os.makedirs(STATUS_DIR, exist_ok=True)
        payload = {"ts": time.time(), "stored": stored, "ok": ok, "reason": reason}
        if counts:
            payload["counts"] = counts
        if HOME_NOTE:
            payload["home_note"] = HOME_NOTE
        tmp = STATUS_JSON + ".tmp"
        with open(tmp, "w") as f:
            f.write(json.dumps(payload) + "\n")
        os.chmod(tmp, 0o644)
        os.replace(tmp, STATUS_JSON)
    except OSError:
        pass  # best-effort: the poller refreshes it on its next run


def _write_counter_state(state):
    """Counter-TSV state marker (header + '# STATE: <state> scope=frozen')
    so the CM Proof panel can distinguish not-configured / pending from a
    failed poll. v1.6.4: the scope provenance token is on EVERY line — the
    proof panels filter on cc_scope, so pre-1.6.4 rows can never render.
    The poller overwrites it with real rows / WARN on its next run."""
    path = os.path.join(LOG_DIR, COUNTER_TSV_NAME)
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w") as f:
            f.write("# bucket_roller CM counter v%s %s scope=frozen\n# STATE: %s scope=frozen\n"
                    % (VERSION, time.strftime("%Y-%m-%dT%H:%M:%S%z"), state))
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except OSError:
        pass


def _conf_value(path, stanza, key):
    """Minimal single-stanza conf reader (file truth) — same as the poller's."""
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


def _tls_verify():
    """TLS verification ON by default; br_tls_verify=false in the poller's
    inputs stanza disables it (self-signed CM certs). Mirrors the poller."""
    try:
        import splunk.clilib.cli_common as cc
        for stanza in (SCRIPT_STANZA_EXPANDED, SCRIPT_STANZA_LITERAL):
            v = cc.getConfKeyValue("inputs", stanza, "br_tls_verify")
            if v:
                return str(v).strip().lower() not in ("false", "0", "no")
    except Exception:
        pass
    return True  # default: verify


def _connection_test(cm_url, cm_user, cm_pass):
    """Live connection test with the credential IN MEMORY: GET
    <cm>/services/server/info?output_mode=json&count=1, Basic auth, 10 s
    timeout, TLS verify per br_tls_verify. Verdict is masked by contract:
    ok -> 'reachable, authenticated as <user>, Splunk <version>';
    fail -> reason CODE + type/code detail only, NEVER the secret."""
    url = cm_url.rstrip("/") + "/services/server/info?output_mode=json&count=1"
    req = urllib.request.Request(url)
    token = base64.b64encode(("%s:%s" % (cm_user, cm_pass)).encode()).decode()
    req.add_header("Authorization", "Basic " + token)
    ctx = None
    if not _tls_verify():
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    try:
        with urllib.request.urlopen(req, timeout=10, context=ctx) as resp:
            data = json.loads(resp.read().decode())
        ver = ""
        try:
            ver = str(data["entry"][0]["content"].get("version", ""))
        except Exception:
            pass
        detail = "reachable, authenticated as %s" % cm_user
        if ver:
            detail += ", Splunk %s" % ver
        return {"ok": True, "detail": detail}
    except urllib.error.HTTPError as e:
        return {"ok": False, "reason": "http-%d" % e.code, "detail": "HTTP %d" % e.code}
    except ssl.SSLError as e:
        return {"ok": False, "reason": "tls", "detail": type(e).__name__}
    except (socket.timeout, TimeoutError):
        return {"ok": False, "reason": "timeout", "detail": "timeout"}
    except urllib.error.URLError as e:
        r = e.reason
        if isinstance(r, ssl.SSLError):
            reason = "tls"
        elif isinstance(r, socket.gaierror):
            reason = "dns"
        elif isinstance(r, (socket.timeout, TimeoutError)):
            return {"ok": False, "reason": "timeout", "detail": "timeout"}
        else:
            reason = "conn-refused"  # refused / unreachable / reset — code only
        return {"ok": False, "reason": reason, "detail": type(r).__name__}
    except OSError as e:
        return {"ok": False, "reason": "conn-refused", "detail": type(e).__name__}
    finally:
        token = None  # drop the auth material; plaintext lives only in memory


def _inputs_restart_needed():
    """monitor_runtime heuristic (brprobe check e, v1.5.5 incident): the
    app's inputs.conf (default AND local) mtime vs splunkd's last start
    (splunkd.pid mtime; fallback var/run/splunk dir mtime, approximate).
    True = the conf changed AFTER splunkd started -> the running splunkd
    never loaded the poller/monitor stanzas; a restart is required.
    None = start time not determinable (honest unknown, never a guess)."""
    mtimes = []
    for conf in (os.path.join(APP_DIR, "local", "inputs.conf"),
                 os.path.join(APP_DIR, "default", "inputs.conf")):
        try:
            mtimes.append(os.stat(conf).st_mtime)
        except OSError:
            continue
    if not mtimes:
        return None
    start = None
    for marker in (os.path.join(SPLUNK_HOME, "var", "run", "splunk", "splunkd.pid"),
                   os.path.join(SPLUNK_HOME, "var", "run", "splunk")):
        try:
            start = os.stat(marker).st_mtime
            break
        except OSError:
            continue
    if start is None:
        return None
    return max(mtimes) > start


def _spawn_immediate_poll():
    """ONE detached poller run so the views fill within ~a minute instead of
    waiting for the next 300 s tick. Same pattern as the brstart launcher:
    setsid nohup, stdin </dev/null, stdout+stderr >> launcher log,
    start_new_session=True, LD_* sanitized out of splunkd's environ.
    Best-effort: a spawn failure never fails the save (the 5-minute tick
    still runs). Returns True when spawned."""
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        fd = os.open(LAUNCHER_LOG, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o666)
    except OSError:
        return False
    try:
        try:
            os.write(fd, ("[%s] cm_credentials v%s: connection ok — spawning one immediate poll\n"
                          % (time.strftime("%Y-%m-%d %H:%M:%S"), VERSION)).encode())
        except OSError:
            pass
        # v1.6.2 live-proven on p1: splunk's python NEEDS
        # LD_LIBRARY_PATH=<home>/lib (libssl.so.1.0.0 for _ssl) and a correct
        # SPLUNK_HOME env for clilib — the brstart-style blanket LD_* strip
        # killed the immediate poll's decrypt. Set both explicitly; strip
        # the OTHER LD_* vars (brstart's system-curl lesson does not apply
        # to this pure-python child, but keep the environ tidy).
        env = {k: v for k, v in os.environ.items() if not k.startswith("LD_")}
        env["SPLUNK_HOME"] = SPLUNK_HOME
        env["SPLUNK_DB"] = os.environ.get("SPLUNK_DB") or os.path.join(SPLUNK_HOME, "var", "lib", "splunk")
        env["LD_LIBRARY_PATH"] = os.path.join(SPLUNK_HOME, "lib")
        # Prefer Splunk's OWN python (clilib native decrypt lives in its
        # site-packages); sys.executable is the fallback.
        py = os.path.join(SPLUNK_HOME, "bin", "python3")
        if not os.access(py, os.X_OK):
            py = sys.executable
        subprocess.Popen(["setsid", "nohup", py, POLL_SCRIPT],
                         env=env, stdin=subprocess.DEVNULL, stdout=fd,
                         stderr=subprocess.STDOUT, start_new_session=True,
                         close_fds=True)
        return True
    except OSError:
        return False
    finally:
        os.close(fd)


def _write_meta(cm_url, cm_user):
    os.makedirs(os.path.dirname(META_CONF), exist_ok=True)
    with open(META_CONF, "w") as f:
        f.write("# bucket_roller CM connection metadata (v%s) — NON-SECRET.\n"
                "# The password lives ONLY in passwords.conf, encrypted by\n"
                "# Splunk ($7$). It is never stored or echoed here.\n"
                "[cm]\n"
                "cm_url = %s\n"
                "cm_user = %s\n"
                "saved_ts = %s\n" % (VERSION, cm_url, cm_user,
                                      time.strftime("%Y-%m-%dT%H:%M:%S%z")))
    os.chmod(META_CONF, 0o600)


class CmCredentialsHandler(BaseRestHandler):

    def _json(self, payload, status=200):
        self.response.setStatus(status)
        self.response.setHeader("content-type", "application/json")
        self.response.write(json.dumps(payload))
        return ""

    def _err(self, msg, status=400):
        # Generic, secret-free error surface. Exception class names only —
        # str(exception) could embed request material.
        return self._json({"error": msg}, status)

    def handle_POST(self):
        if (self.args.get("action") or "").strip() == "poll":
            return self._handle_poll()
        cm_url = (self.args.get("cm_url") or "").strip()
        cm_user = (self.args.get("cm_user") or "").strip()
        password = self.args.get("password") or ""
        m = URL_RE.match(cm_url)
        if not m:
            return self._err("cm_url must be https://host:port (e.g. https://cm.example.com:8089)")
        if not cm_user:
            return self._err("cm_user is required")
        if not password:
            return self._err("password is required")
        if "\n" in password or "\r" in password:
            return self._err("password must not contain line breaks")
        host, port = m.group(1), m.group(2)
        if not (1 <= int(port) <= 65535):
            return self._err("cm_url port out of range")
        postargs = {"name": CRED_NAME, "realm": REALM, "password": password}
        try:
            try:
                rest.simpleRequest(
                    "/servicesNS/nobody/%s/storage/passwords" % APP,
                    sessionKey=self.sessionKey, postargs=postargs,
                    method="POST", raiseAllErrors=True)
            except Exception:
                # Already exists -> update the existing entry in place.
                rest.simpleRequest(
                    "/servicesNS/nobody/%s/storage/passwords/%s" % (APP, ENTRY_NAME),
                    sessionKey=self.sessionKey,
                    postargs={"password": password},
                    method="POST", raiseAllErrors=True)
        except Exception as e:
            return self._err("Splunk refused to store the credential (%s). "
                             "Check the CM URL/user and try again." % type(e).__name__, 502)
        # v1.6.2: ASSERT the ciphertext actually landed — splunkd may write
        # app-local OR system-local passwords.conf; resolve the real path
        # (same order the poller reads). Nowhere = storage unverified, honest
        # 502 instead of a fake "stored".
        pw_path = _resolve_pw_conf()
        if pw_path is None:
            return self._err("Splunk accepted the credential but the ciphertext "
                             "stanza was found in neither local/passwords.conf "
                             "(app) nor system/local/passwords.conf — storage "
                             "unverified, nothing reported as stored", 502)
        try:
            _write_meta(cm_url, cm_user)
        except OSError as e:
            return self._err("credential stored, but metadata write failed (%s)" % type(e).__name__, 500)
        masked = "%s@%s:%s" % (cm_user, host, port)
        _audit("CM_CREDS_SAVED", masked)
        # v1.6.2: storage is only HALF the answer. Test the connection NOW,
        # with the submitted credential still in memory — the CM may be down,
        # so the credential is stored regardless and the two facts are
        # reported separately. Reason codes only; never the secret.
        conn = _connection_test(cm_url, cm_user, password)
        password = None  # drop the reference; plaintext lives only in memory
        _audit("CM_CREDS_TESTED", "%s %s" % (masked, "ok" if conn["ok"] else conn["reason"]))
        out = {
            "stored": True,
            "masked": masked,
            "note": "stored encrypted by Splunk — never displayed again",
            "stored_at": pw_path,  # path only — never the secret
            "connection": conn,
            "ts": time.time(),
        }
        if conn["ok"]:
            # Pending transition FIRST (status file + counter marker), then
            # ONE immediate poll — the views show 'first check pending' and
            # fill within ~a minute instead of waiting for the 5-min tick.
            _write_poll_status(True, None, "pending")
            _write_counter_state("pending")
            if _spawn_immediate_poll():
                out["poll_started"] = True
        return self._json(out)

    def _handle_poll(self):
        """POST action=poll — 'Poll CM now': spawn ONE poller run detached
        and return immediately (the CM census can take tens of seconds on
        large clusters; the UI watches the status file for the verdict)."""
        meta = _read_meta()
        if not _credential_present() or not meta.get("cm_url") or not meta.get("cm_user"):
            return self._err("not configured — save a credential in CM Setup first", 400)
        m = URL_RE.match(meta.get("cm_url", ""))
        masked = "%s@%s:%s" % (meta["cm_user"], m.group(1), m.group(2)) if m \
            else "%s@%s" % (meta["cm_user"], meta.get("cm_url", ""))
        ts = time.time()
        _write_poll_status(True, None, "pending")
        _write_counter_state("pending")
        if not _spawn_immediate_poll():
            return self._err("could not spawn the poller (launcher log unwritable "
                             "or setsid unavailable) — the next 5-minute tick still runs", 500)
        _audit("CM_POLL_TRIGGERED", masked)
        return self._json({"started": True, "ts": ts})

    def _handle_test(self):
        """GET ?action=test — live test of the STORED credential. Reads the
        ciphertext from passwords.conf (file truth, NEVER the REST GET that
        carries clear_password) and decrypts IN MEMORY via Splunk's own
        clilib (setEnv=True: ciphertext via environment, never argv)."""
        meta = _read_meta()
        cm_url, cm_user = meta.get("cm_url", ""), meta.get("cm_user", "")
        if not _credential_present() or not cm_url or not cm_user:
            return self._err("no stored CM credential to test — save one first", 400)
        m = URL_RE.match(cm_url)
        masked = "%s@%s:%s" % (cm_user, m.group(1), m.group(2)) if m else "%s@%s" % (cm_user, cm_url)
        pw_path = _resolve_pw_conf() or PW_CONF
        raw = _conf_value(pw_path, STANZA, "password") or \
            _conf_value(pw_path, STANZA.rstrip(":"), "password")
        conn = None
        try:
            import splunk.clilib.cli_common as cc
        except Exception as e:
            # UNMASK (v1.6.2): real exception type + message — import-time
            # errors carry no secret (e.g. KeyError: 'SPLUNK_DB').
            conn = {"ok": False, "reason": "decrypt-failed",
                    "detail": "%s: %s" % (type(e).__name__, e)}
        else:
            try:
                cm_pass = cc.decrypt(raw, setEnv=True)
            except Exception as e:
                cm_pass = None
                conn = {"ok": False, "reason": "decrypt-failed",
                        "detail": "%s: %s" % (type(e).__name__, e)}
            if cm_pass:
                conn = _connection_test(cm_url, cm_user, cm_pass)
                cm_pass = None  # drop the reference; plaintext only in memory
            elif conn is None:
                conn = {"ok": False, "reason": "decrypt-failed",
                        "detail": "stored credential could not be decrypted — re-save it"}
        _audit("CM_CREDS_TESTED", "%s %s" % (masked, "ok" if conn["ok"] else conn["reason"]))
        return self._json({"tested": True, "stored": True, "masked": masked,
                           "stored_at": pw_path, "connection": conn})

    def handle_GET(self):
        if (self.args.get("action") or "").strip() == "test":
            return self._handle_test()
        meta = _read_meta()
        stored = _credential_present()
        out = {"stored": stored, "version": VERSION}
        if stored and meta.get("cm_user") and meta.get("cm_url"):
            m = URL_RE.match(meta["cm_url"])
            hostport = "%s:%s" % (m.group(1), m.group(2)) if m else meta["cm_url"]
            out["masked"] = "%s@%s" % (meta["cm_user"], hostport)
            out["cm_url"] = meta["cm_url"]
            out["cm_user"] = meta["cm_user"]
            out["saved_ts"] = meta.get("saved_ts", "")
            out["note"] = "stored encrypted by Splunk — never displayed again"
        # v1.6.2 four-state status: the poller's status file (written on
        # EVERY run incl. the quiet exit) + the saved_ts comparison give
        # not-configured / pending-first-poll / ok / warn-reason; the
        # monitor_runtime mtime heuristic adds input-not-loaded(restart).
        status = _read_poll_status()
        out["last_poll"] = status
        home_note = HOME_NOTE or (status or {}).get("home_note", "")
        if home_note:
            out["home_note"] = home_note  # paths only — never a secret
        restart = _inputs_restart_needed()
        if restart is not None:
            out["inputs_restart_needed"] = restart
        if stored:
            saved_epoch = 0.0
            try:
                saved_epoch = time.mktime(time.strptime(
                    meta.get("saved_ts", "")[:19], "%Y-%m-%dT%H:%M:%S"))
            except (ValueError, OverflowError):
                pass
            stale = (not status or float(status.get("ts", 0)) < saved_epoch
                     or status.get("ok") is None)
            explained = (status or {}).get("reason") in (
                "input-not-loaded", "wrong-home", "no-migration-scope",
                "no-migration-evidence")
            if stale and restart and not explained:
                # The silence is EXPLAINED: splunkd never loaded the poller.
                # Make it explicit in the status file + counter marker too
                # (only on transition — no per-refresh file churn).
                if not status or status.get("reason") != "input-not-loaded":
                    _write_poll_status(True, None, "input-not-loaded")
                    _write_counter_state("input-not-loaded")
                    out["last_poll"] = _read_poll_status()
                out["pending"] = False
            else:
                out["pending"] = bool(stale and not explained)
        return self._json(out)

    def handle_DELETE(self):
        meta = _read_meta()
        masked = ""
        m = URL_RE.match(meta.get("cm_url", ""))
        if meta.get("cm_user") and m:
            masked = "%s@%s:%s" % (meta["cm_user"], m.group(1), m.group(2))
        try:
            rest.simpleRequest(
                "/servicesNS/nobody/%s/storage/passwords/%s" % (APP, ENTRY_NAME),
                sessionKey=self.sessionKey, method="DELETE", raiseAllErrors=True)
        except Exception as e:
            # Not present is a fine end state for Clear (idempotent).
            if _credential_present():
                return self._err("Splunk refused to remove the credential (%s)" % type(e).__name__, 502)
        try:
            if os.path.exists(META_CONF):
                os.remove(META_CONF)
        except OSError as e:
            return self._err("credential removed, but metadata cleanup failed (%s)" % type(e).__name__, 500)
        _audit("CM_CREDS_CLEARED", masked or "(unknown)")
        # Immediate not-configured transition (the poller's next quiet exit
        # refreshes the same state): the views must never keep showing a
        # stale ok/pending verdict for a credential that no longer exists.
        _write_poll_status(False, None, "not-configured")
        _write_counter_state("not-configured")
        return self._json({"stored": False, "cleared": True})
