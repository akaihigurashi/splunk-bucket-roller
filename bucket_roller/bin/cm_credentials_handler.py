#!/usr/bin/env python3
"""br_cm_credentials — v1.6.1 custom REST handler for CM credential setup.

OWNER ORDER (2026-12-22): store cluster-manager credentials in the app,
encrypted with Splunk's own method, so the replication checks can run
automatically. Password is WRITE-ONLY: never displayed after save, never
logged, never in a URL. Without stored credentials the app behaves exactly
as before (session mode untouched) — the poller exits quietly.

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
  GET    same URL -> masked status ONLY (stored, user@host, saved_ts).
         Never fetches or returns clear_password / the stored secret.
  DELETE same URL -> remove credential + metadata, audit CM_CREDS_CLEARED.

Non-secret metadata (cm_url, cm_user, saved_ts) lives in
local/cm_credentials.conf [cm] — plaintext by design, it is not a secret.
Audit lines (bucket_roller_audit.log, the app's epoch|ISO|ACTION|index|detail
schema): CM_CREDS_SAVED / CM_CREDS_CLEARED with user@host only.

Handler contract (primary source: /opt/splunk/lib/python3.9/site-packages/
splunk/rest/__init__.py dispatch + BaseRestHandler, read live on p1):
subclass BaseRestHandler, implement handle_GET/handle_POST/handle_DELETE;
self.args merges query+form args; self.sessionKey is the requesting user's
session; self.response carries the reply.
"""

import json
import os
import re
import time

from splunk.rest import BaseRestHandler
import splunk.rest as rest

VERSION = "1.6.1"

APP = "bucket_roller"
REALM = "bucket_roller_cm"
CRED_NAME = "cm_credentials"
# storage/passwords entry name when a realm is set (lab-proved on p1):
ENTRY_NAME = "%s:%s:" % (REALM, CRED_NAME)
STANZA = "credential:%s" % ENTRY_NAME

SPLUNK_HOME = os.environ.get("SPLUNK_HOME", "/opt/splunk")
APP_DIR = os.path.join(SPLUNK_HOME, "etc", "apps", APP)
META_CONF = os.path.join(APP_DIR, "local", "cm_credentials.conf")
PW_CONF = os.path.join(APP_DIR, "local", "passwords.conf")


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
                        return os.path.dirname(line[len("[monitor://"):-1])
        except OSError:
            continue
    return os.environ.get("BUCKET_ROLLER_LOG_DIR",
                          os.path.join(SPLUNK_HOME, "var", "log", "bucket_roller"))


LOG_DIR = _resolve_log_dir("bucket_roller_audit.log")
AUDIT_LOG = os.path.join(LOG_DIR, "bucket_roller_audit.log")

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


def _credential_present():
    """File truth: does the ciphertext stanza exist? (No REST GET — the
    storage/passwords GET response carries clear_password; this handler
    must never touch it.)"""
    try:
        with open(PW_CONF) as f:
            return ("[%s]" % STANZA) in f.read()
    except OSError:
        return False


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
        try:
            _write_meta(cm_url, cm_user)
        except OSError as e:
            return self._err("credential stored, but metadata write failed (%s)" % type(e).__name__, 500)
        _audit("CM_CREDS_SAVED", "%s@%s:%s" % (cm_user, host, port))
        return self._json({
            "stored": True,
            "masked": "%s@%s:%s" % (cm_user, host, port),
            "note": "stored encrypted by Splunk — never displayed again",
        })

    def handle_GET(self):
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
        return self._json({"stored": False, "cleared": True})
