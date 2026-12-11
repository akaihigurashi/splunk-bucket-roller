#!/usr/bin/env python3
"""Auth-enforcing stub splunkd REST server for index-persistence tests.

HERMETIC: binds 127.0.0.1 only, no real Splunk, no external network. Mimics the
ENTERPRISE auth wall (401 without a valid operator session) and the two indexes:
  bucket_roller           (sourcetype bucket_roller:cli)    full audit stream
  bucket_roller_snapshot  (sourcetype bucket_roller:snapshot) per-bucket inventory

The event store lives in THIS server process (persisted to a JSON file), i.e.
server-side INDEX data - independent of the app's local log/state. Deleting the
app state/log (the cluster-overwrite wipe) does NOT touch this store, which is
exactly the survival property under test.

Endpoints (all /services/* require Authorization: Splunk <KEY> or Basic
admin:SplunkLab2026!, else 401):
  POST /services/search/jobs                  create a job from the SPL
  GET  /services/search/jobs/<sid>            dispatchState DONE
  GET  /services/search/jobs/<sid>/results    execute the SPL against the store
  POST /services/search/jobs/export           stream json_rows NDJSON (the
       v3.0.6 read-seam path br_eventcount.RestTransport.search() uses; lab-
       proved shape: one object with fields[] + rows[][])
  POST /services/data/inputs/oneshot          ingest a NDJSON file (name=<path>)
  POST /services/collector/event              HEC-style ingest (JSON / NDJSON)
  GET  /services/authentication/current-context  admin identity
  GET  /services/server/info                  health

SPL understood (the exact shapes br_api.py issues): search index=X sourcetype=Y
earliest=-30d | spath | sort 0 -_time | head N | table f1,f2,...  and
| dbinspect index=X (synthesized from the snapshot store).

Usage: python3 stub-splunkd-index.py <port> <storefile>
"""
import base64
import json
import os
import re
import sys
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VALID_KEY = "fixture-operator-session-key"
BASIC_USER, BASIC_PASS = "admin", "SplunkLab2026!"
AUDIT_INDEX = "bucket_roller"
SNAPSHOT_INDEX = "bucket_roller_snapshot"

STORE = {AUDIT_INDEX: [], SNAPSHOT_INDEX: []}
JOBS = {}
LOCK = threading.Lock()
STOREFILE = None
_job_counter = [0]


def load_store():
    global STORE
    if STOREFILE and os.path.isfile(STOREFILE):
        try:
            with open(STOREFILE) as fh:
                STORE = json.load(fh)
        except (OSError, ValueError):
            pass
    for k in (AUDIT_INDEX, SNAPSHOT_INDEX):
        STORE.setdefault(k, [])


def save_store():
    if STOREFILE:
        try:
            with open(STOREFILE, "w") as fh:
                json.dump(STORE, fh)
        except OSError:
            pass


def ingest_event(evt):
    """Store one HEC-style event dict under its top-level index."""
    if not isinstance(evt, dict):
        return False
    idx = evt.get("index")
    if idx not in STORE:
        STORE[idx] = []
    STORE[idx].append(evt)
    return True


def flatten(evt):
    """spath-style: top-level time/_time + the event{} fields into one row."""
    row = {}
    t = evt.get("time")
    row["_time"] = t
    row["time"] = t
    inner = evt.get("event")
    if isinstance(inner, dict):
        row.update(inner)
    # some deliveries put fields at top level; keep them too
    for k, v in evt.items():
        if k not in ("event",) and k not in row:
            row[k] = v
    return row


def run_spl(spl):
    spl = (spl or "").strip()
    m = re.match(r"^\|\s*dbinspect\s+index=(\S+)", spl)
    if m:
        idx = m.group(1)
        rows = []
        for evt in STORE.get(SNAPSHOT_INDEX, []):
            f = flatten(evt)
            if f.get("index") != idx:
                continue
            sub = f.get("subdir", "db")
            rows.append({
                "bucketId": "%s~0~%s" % (idx, f.get("guid", "")),
                "path": "/opt/splunk/var/lib/splunk/%s/%s/%s" % (idx, sub, f.get("bucket", "")),
                "startEpoch": f.get("earliest"), "endEpoch": f.get("latest"),
                "eventCount": f.get("event_count"), "state": f.get("state", "warm"),
                "guId": f.get("guid", ""),
            })
        return rows
    # search index=X sourcetype=Y ... | spath | sort 0 -_time | head N | table ...
    mi = re.search(r"index=(\S+)", spl)
    ms = re.search(r"sourcetype=(\S+)", spl)
    # action is a JSON key in _raw, filtered post-extraction via `where action="X"`
    # (parse the WHERE clause specifically - eval action=coalesce also contains action=).
    ma = re.search(r"where\s+action=[\"']?([^\"'\s|]+)", spl)
    idx = mi.group(1) if mi else None
    st = ms.group(1) if ms else None
    ac = ma.group(1) if ma else None
    events = STORE.get(idx, []) if idx else []
    rows = [flatten(e) for e in events
            if (st is None or e.get("sourcetype") == st)
            and (ac is None or (e.get("event") or {}).get("action") == ac)]
    desc = bool(re.search(r"sort\s+0\s+-_time", spl))
    rows.sort(key=lambda r: (r.get("_time") or 0), reverse=desc)
    mh = re.search(r"\|\s*head\s+(\d+)", spl)
    if mh:
        rows = rows[:int(mh.group(1))]
    mt = re.search(r"\|\s*table\s+(.+)$", spl)
    if mt:
        fields = [f.strip() for f in mt.group(1).split(",")]
        rows = [{f: r.get(f) for f in fields} for r in rows]
    return rows


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass  # quiet

    def _authed(self):
        h = self.headers.get("Authorization", "")
        if h == "Splunk " + VALID_KEY:
            return True
        if h.startswith("Basic "):
            try:
                u, _, p = base64.b64decode(h[6:]).decode().partition(":")
                return u == BASIC_USER and p == BASIC_PASS
            except Exception:
                return False
        return False

    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _deny(self):
        self._send(401, {"messages": [{"type": "ERROR", "text": "Unauthorized"}]})

    def _body(self):
        n = int(self.headers.get("Content-Length", 0) or 0)
        return self.rfile.read(n).decode("utf-8", "replace") if n else ""

    def _form(self):
        return urllib.parse.parse_qs(self._body())

    def do_GET(self):
        if not self._authed():
            return self._deny()
        path = urllib.parse.urlparse(self.path).path
        if path == "/services/server/info":
            return self._send(200, {"entry": [{"content": {"version": "9.2.1-stub"}}]})
        if path == "/services/authentication/current-context":
            return self._send(200, {"entry": [{"content": {"username": "admin", "roles": ["admin"]}}]})
        m = re.match(r"^/services/search/jobs/([^/]+)/results$", path)
        if m:
            sid = m.group(1)
            with LOCK:
                spl = JOBS.get(sid)
            if spl is None:
                return self._send(404, {"messages": [{"text": "unknown sid"}]})
            return self._send(200, {"results": run_spl(spl)})
        m = re.match(r"^/services/search/jobs/([^/]+)$", path)
        if m:
            return self._send(200, {"entry": [{"content": {"dispatchState": "DONE"}}]})
        return self._send(404, {"messages": [{"text": "not found"}]})

    def do_POST(self):
        if not self._authed():
            return self._deny()
        path = urllib.parse.urlparse(self.path).path
        if path == "/services/search/jobs":
            form = self._form()
            spl = (form.get("search") or [""])[0]
            with LOCK:
                _job_counter[0] += 1
                sid = "stub-%d" % _job_counter[0]
                JOBS[sid] = spl
            return self._send(201, {"sid": sid})
        if path == "/services/search/jobs/export":
            # v3.0.6 read-seam: RestTransport.search() POSTs here with
            # output_mode=json_rows (the lab-proved path). Faithful stream
            # shape: one NDJSON object carrying fields[] + rows[][].
            form = self._form()
            spl = (form.get("search") or [""])[0]
            om = (form.get("output_mode") or [""])[0]
            if om != "json_rows":
                return self._send(400, {"messages": [{"text": "stub export supports output_mode=json_rows only"}]})
            rows = run_spl(spl)
            if rows:
                fields = list(rows[0].keys())
                payload = {"preview": False, "init_offset": 0, "messages": [],
                           "fields": fields,
                           "rows": [[r.get(f) for f in fields] for r in rows]}
            else:
                payload = {"preview": False, "init_offset": 0, "messages": [],
                           "fields": [], "rows": []}
            body = (json.dumps(payload) + "\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/x-ndjson")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return None
        if path == "/services/data/inputs/oneshot":
            form = self._form()
            name = (form.get("name") or [""])[0]
            idx = (form.get("index") or [AUDIT_INDEX])[0]
            stype = (form.get("sourcetype") or [""])[0]
            if not name or not os.path.isfile(name):
                return self._send(400, {"messages": [{"text": "oneshot name file missing"}]})
            n = 0
            with LOCK:
                with open(name) as fh:
                    for line in fh:
                        line = line.strip()
                        if not line:
                            continue
                        try:
                            evt = json.loads(line)
                        except ValueError:
                            continue
                        evt.setdefault("index", idx)
                        if stype:
                            evt.setdefault("sourcetype", stype)
                        if ingest_event(evt):
                            n += 1
                save_store()
            return self._send(201, {"entry": [{"content": {"ingested": n}}]})
        if path == "/services/collector/event":
            raw = self._body()
            n = 0
            with LOCK:
                for line in raw.splitlines():
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        evt = json.loads(line)
                    except ValueError:
                        continue
                    if ingest_event(evt):
                        n += 1
                save_store()
            return self._send(200, {"text": "Success", "code": 0, "ackId": n})
        return self._send(404, {"messages": [{"text": "not found"}]})


def main():
    global STOREFILE
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    STOREFILE = sys.argv[2] if len(sys.argv) > 2 else None
    load_store()
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    actual = srv.server_address[1]
    # print the bound port so the test can read it (port 0 => ephemeral)
    sys.stdout.write("PORT=%d\n" % actual)
    sys.stdout.flush()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
