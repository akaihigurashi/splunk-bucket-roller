#!/usr/bin/env python3
"""cm_replication_poll — v1.6.0 opt-in CM replication poller (scripted input).

Runs every 300 s (default/inputs.conf [script://...]). OPT-IN: when no CM
credential is stored it exits 0 QUIETLY — no output, no files, no network.
The zero-credential session mode of the app is untouched.

With stored credentials (CM Setup view -> storage/passwords, encrypted by
Splunk itself, $7$ AES-GCM ciphertext at rest in local/passwords.conf):
  1. reads the $7$ blob from local/passwords.conf (file truth, as the splunk
     user) and decrypts IN MEMORY via Splunk's own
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
     in the main log + a '# WARN: <reason>' counter file. Never a crash loop
     (always exit 0), never the secret (or the password-bearing URL) in any
     error surface.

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
import ssl
import sys
import time
import urllib.request
import urllib.error

VERSION = "1.6.0"

APP = "bucket_roller"
REALM = "bucket_roller_cm"
CRED_NAME = "cm_credentials"
STANZA = "credential:%s:%s:" % (REALM, CRED_NAME)

SPLUNK_HOME = os.environ.get("SPLUNK_HOME", "/opt/splunk")
APP_DIR = os.path.join(SPLUNK_HOME, "etc", "apps", APP)
META_CONF = os.path.join(APP_DIR, "local", "cm_credentials.conf")
PW_CONF = os.path.join(APP_DIR, "local", "passwords.conf")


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


def _warn(reason, hostport):
    """Honest WARN: one main-log line + a WARN counter file. No secret."""
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        ts = time.strftime("%Y-%m-%d %H:%M:%S")
        with open(MAIN_LOG, "a") as f:
            f.write("[%s] [WARN] CM replication poll: %s — %s\n" % (ts, hostport, reason))
        os.chmod(MAIN_LOG, 0o644)
    except OSError:
        pass
    _atomic_write(COUNTER_TSV,
                  "# bucket_roller CM counter v%s %s\n# WARN: %s\n"
                  % (VERSION, time.strftime("%Y-%m-%dT%H:%M:%S%z"), reason))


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


def main():
    raw = _conf_value(PW_CONF, STANZA, "password")
    meta = _read_meta()
    cm_url = meta.get("cm_url", "")
    cm_user = meta.get("cm_user", "")
    if not raw or not cm_url or not cm_user:
        return 0  # OPT-IN: no stored credential -> quiet exit, nothing runs
    m = URL_RE.match(cm_url)
    hostport = "%s:%s" % (m.group(1), m.group(2)) if m else cm_url

    try:
        import splunk.clilib.cli_common as cc
    except Exception:
        _warn("Splunk python crypto module unavailable (splunk.clilib.cli_common)", hostport)
        return 0
    cm_pass = cc.decrypt(raw, setEnv=True)
    if not cm_pass:
        _warn("stored credential could not be decrypted by Splunk — re-save it in CM Setup", hostport)
        return 0

    try:
        data = _fetch_buckets(cm_url, cm_user, cm_pass, _tls_verify())
    except urllib.error.HTTPError as e:
        reason = ("CM refused the stored credential (HTTP %d) — re-save it in CM Setup" % e.code
                  if e.code in (401, 403) else "CM returned HTTP %d" % e.code)
        _warn(reason, hostport)
        return 0
    except Exception as e:
        _warn("CM not reachable (%s)" % type(e).__name__, hostport)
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
        _warn("cannot write report files (%s)" % type(e).__name__, hostport)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        # Never a crash loop: the scripted input must always exit quietly.
        # Only the exception TYPE is surfaced — no request material, no secret.
        try:
            meta = _read_meta()
            m = URL_RE.match(meta.get("cm_url", ""))
            hp = "%s:%s" % (m.group(1), m.group(2)) if m else "(unknown CM)"
            _warn("unexpected poller error (%s)" % type(exc).__name__, hp)
        except Exception:
            pass
        sys.exit(0)
