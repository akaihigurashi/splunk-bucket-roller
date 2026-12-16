#!/usr/bin/env bash
# test-index-persist.sh - v3.0.6 index-persistence proof (HERMETIC).
#
# User requirement: EVERY run artifact (full audit stream, per-bucket state,
# run history, event-count PRE/POST) must live in a Splunk INDEX, because a
# cluster bundle overwrite wipes app-local state. Two indexes:
#   bucket_roller           full audit/event stream
#   bucket_roller_snapshot  per-bucket state inventory
#
# This suite uses an AUTH-ENFORCING stub splunkd (fixtures/stub-splunkd-index.py,
# 401 without an operator session, 200 with) whose event store is SERVER-SIDE
# index data, independent of the app's local log/state. It proves:
#   ip1  auth wall: search 401 without a session, 200 with
#   ip2  authenticated delivery -> every audit line + every bucket record is
#        searchable in the CORRECT index; br_api reads them via operator session
#   ip3  payload keys are DROP-IN (existing keys unchanged; additive only)
#   ip4  WIPE-STATE survival: delete app state/ + log/ -> full audit + bucket
#        state + history STILL render from the indexes (cluster-overwrite proof)
#   ip5  index unreachable -> LABELED local-cache fallback (no silent drop)
#   ip6  spool re-delivery via the REAL CLI drain -> index; failure keeps spool
#   ip7  UI (history/audit/overview) renders from the index-backed payload + badge
#   ip8  no silent drop: unavailable != 0, string coercion, honest empty
#
# NO external network (127.0.0.1 stub only), NO real Splunk. Run:
#   bash tests/test-index-persist.sh   (exit 0 = all pass)
# Integration: tests/run-tests.sh test 68 wraps this file.

# shellcheck disable=SC2317,SC1091,SC1090,SC2034
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$REPO_ROOT/bucket_roller"
API="$APP_DIR/bin/br_api.py"
CLI="$APP_DIR/bin/bucket-roller"
STUB_SRV="$REPO_ROOT/tests/fixtures/stub-splunkd-index.py"
STUB_ONESHOT="$REPO_ROOT/tests/fixtures/stub-splunk-oneshot.py"
NODE_BIN=""
for c in node /home/code/.local/share/node-v22/bin/node; do
    command -v "$c" >/dev/null 2>&1 && { NODE_BIN="$c"; break; }
done

TMPDIR_TEST="$(mktemp -d "${TMPDIR:-/tmp}/br-idxpersist-tests.XXXXXX")"
SRV_PID=""
cleanup() { [[ -n "$SRV_PID" ]] && kill "$SRV_PID" 2>/dev/null; rm -rf "$TMPDIR_TEST"; }
trap cleanup EXIT

PASS=0; FAIL=0; FAILED_TESTS=()
pass() { PASS=$((PASS+1)); printf 'PASS: %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf 'FAIL: %s\n' "$1"; }
run_test() { local n="$1"; shift; if ( "$@" ) >/dev/null; then pass "$n"; else fail "$n"; fi; }

command -v python3 >/dev/null 2>&1 || { echo "python3 not installed" >&2; exit 1; }
[[ -f "$API" && -f "$STUB_SRV" && -f "$STUB_ONESHOT" ]] || { echo "missing fixtures" >&2; exit 1; }

# ---- fixture SPLUNK_HOME (candidate index with live buckets) + app log/state --
FX="$TMPDIR_TEST/splunk-home"
GUID="A1B2C3D4-E5F6-7A8B-9C0D-EF1234567890"
mkdir -p "$FX/etc" "$FX/bin" "$FX/var/lib/splunk/main/db" "$FX/var/lib/splunk/main/colddb"
printf 'guid = %s\n' "$GUID" > "$FX/etc/instance.cfg"
printf '#!/bin/sh\nexit 0\n' > "$FX/bin/splunk"; chmod +x "$FX/bin/splunk"
mkdir -p "$FX/var/lib/splunk/main/db/db_1600000600_1599999600_1"
mkdir -p "$FX/var/lib/splunk/main/db/db_1600001200_1600000600_2_${GUID}"
mkdir -p "$FX/var/lib/splunk/main/colddb/db_1599999000_1599998600_9"
APPLOG="$TMPDIR_TEST/app/log"; APPSTATE="$TMPDIR_TEST/app/state"
mkdir -p "$APPLOG" "$APPSTATE/runs" "$APPSTATE/spool"
printf '[2026-12-11 10:00:00] [INFO] bucket-roller v3.0.5 starting; run id: br_local_000; dry_run=0; as_root=0; user=akai; requested_via=cli\n' > "$APPLOG/bucket_roller.log"
printf '[2026-12-11 10:00:10] [INFO] migration complete; indexes=main; total_legacy_buckets=1; outcome=success; renamed=1; skipped=0; skipped_indexes=none\n' >> "$APPLOG/bucket_roller.log"
# cluster-guard stub (avoid any real probe/network in _guard)
printf '{"cluster_name":"harness-stub","master_guid":"00000000-0000-0000-0000-000000000001"}' > "$TMPDIR_TEST/cluster-stub.json"
export BUCKET_ROLLER_CLUSTER_PROBE_FILE="$TMPDIR_TEST/cluster-stub.json"
export BUCKET_ROLLER_SPLUNK_HOME="$FX"

# ---- start the auth-enforcing stub splunkd (ephemeral port) ------------------
python3 "$STUB_SRV" 0 "$TMPDIR_TEST/store.json" > "$TMPDIR_TEST/server.out" 2>&1 &
SRV_PID=$!
PORT=""
for _ in $(seq 1 50); do
    PORT="$(sed -n 's/^PORT=//p' "$TMPDIR_TEST/server.out" 2>/dev/null | head -1)"
    [[ -n "$PORT" ]] && break
    sleep 0.1
done
[[ -n "$PORT" ]] || { echo "stub server did not start" >&2; cat "$TMPDIR_TEST/server.out" >&2; exit 1; }
export BR_STUB_URL="http://127.0.0.1:$PORT"
export BR_STUB_KEY="fixture-operator-session-key"
export IDX_API="$API" IDX_FX="$FX" IDX_APPLOG="$APPLOG/bucket_roller.log" IDX_GUID="$GUID"
export IDX_TMP="$TMPDIR_TEST"

# ---- setup: authenticated delivery of a full run into the audit index + a
#      bucket-state snapshot into the snapshot index (the write side) ----------
python3 - <<'PYEOF' || { echo "setup delivery failed" >&2; exit 1; }
import importlib.util, json, os, sys, urllib.request
url = os.environ["BR_STUB_URL"]; key = os.environ["BR_STUB_KEY"]
GUID = os.environ["IDX_GUID"]; T0 = 1796900000
def post(path, data, ctype="application/x-www-form-urlencoded"):
    req = urllib.request.Request(url + path, data=data.encode(),
                                 headers={"Authorization": "Splunk " + key, "Content-Type": ctype})
    with urllib.request.urlopen(req, timeout=10) as r:
        return r.status
# full audit stream (CLI event schema) -> bucket_roller index
evts = [
    (T0,    "INFO", "run_start",   "bucket-roller v3.0.5 starting; run id: br_idx_001; dry_run=0; as_root=0; user=akai; requested_via=cli"),
    (T0+5,  "INFO", "guid_append", "renamed db_1600000600_1599999600_1 -> db_1600000600_1599999600_1_" + GUID),
    (T0+8,  "INFO", "event_count", "index=main events_before=100 events_after=100 delta=0 verdict=pass; run_id=br_idx_001"),
    (T0+10, "INFO", "run_end",     "migration complete; indexes=main; total_legacy_buckets=1; outcome=success; renamed=1; skipped=0; skipped_indexes=none; event_audit=pass"),
]
nd = "\n".join(json.dumps({"time": t, "host": "h", "index": "bucket_roller", "source": "bucket-roller",
                           "sourcetype": "bucket_roller:cli",
                           "event": {"run_id": "br_idx_001", "level": lv, "action": ac, "index": "main",
                                     "bucket": "", "guid": GUID, "message": msg}})
               for t, lv, ac, msg in evts)
assert post("/services/collector/event", nd, "application/json") == 200
# bucket-state snapshot via br_api.publish_snapshot (operator session, FS scan)
spec = importlib.util.spec_from_file_location("br_api", os.environ["IDX_API"])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.INDEX_MGMT_URI = url; ba.LOG_FILE = os.environ["IDX_APPLOG"]
res = ba.publish_snapshot(key, run_id="br_idx_001", user="akai")
assert res["ok"] and res["delivered"] >= 3, res
print("setup: audit stream + %d bucket records delivered" % res["delivered"])
PYEOF

# ---------------------------------------------------------------------------
test_auth_wall() {
    python3 - <<'PYEOF'
import json, os, urllib.request, urllib.error
url = os.environ["BR_STUB_URL"]; key = os.environ["BR_STUB_KEY"]
def search(auth):
    h = {"Authorization": "Splunk " + key} if auth else {}
    req = urllib.request.Request(url + "/services/search/jobs",
                                 data=b"search=search+index%3Dbucket_roller&output_mode=json", headers=h)
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code
assert search(False) == 401, "unauthenticated search must 401"
assert search(True) in (200, 201), "authenticated search must succeed"
PYEOF
}
run_test "ip1. auth wall: search 401 without operator session, 200 with" test_auth_wall

# ---------------------------------------------------------------------------
test_index_backed_payload() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("br_api", os.environ["IDX_API"])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.INDEX_MGMT_URI = os.environ["BR_STUB_URL"]; ba.LOG_FILE = os.environ["IDX_APPLOG"]
p = ba.build_payload(session_key=os.environ["BR_STUB_KEY"])
assert p["read_source"] == "index", p["read_source"]
assert p["sources"]["audit_stream"] == "index" and p["sources"]["bucket_state"] == "index", p["sources"]
# every delivered audit line is present (newest-first tail)
msgs = [a["msg"] for a in p["audit"]]
assert any("starting; run id: br_idx_001" in m for m in msgs), msgs
assert any("renamed db_1600000600_1599999600_1" in m for m in msgs), msgs
assert any("migration complete" in m for m in msgs), msgs
# run history reconstructed from the index
assert len(p["runs"]) == 1 and p["runs"][0]["run_id"] == "br_idx_001", p["runs"]
assert p["runs"][0]["renamed"] == 1 and p["runs"][0]["event_verdict"] == "pass", p["runs"][0]
# event-count PRE/POST from the index
assert len(p["event_audit"]) == 1, p["event_audit"]
ea = p["event_audit"][0]
assert ea["index"] == "main" and ea["events_before"] == 100 and ea["delta"] == 0 and ea["verdict"] == "pass", ea
# every bucket-state record from the snapshot index
bs = {(b["index"], b["bucket"]): b for b in p["bucket_state"]}
assert ("main", "db_1600000600_1599999600_1") in bs, bs
assert ("main", "db_1600001200_1600000600_2_" + os.environ["IDX_GUID"]) in bs, bs
assert ("main", "db_1599999000_1599998600_9") in bs, bs
assert bs[("main", "db_1600000600_1599999600_1")]["migrated"] is False
assert bs[("main", "db_1600001200_1600000600_2_" + os.environ["IDX_GUID"])]["migrated"] is True
PYEOF
}
run_test "ip2. authenticated delivery -> every audit line + bucket record searchable in correct index" test_index_backed_payload

# ---------------------------------------------------------------------------
test_keys_dropin() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("br_api", os.environ["IDX_API"])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.INDEX_MGMT_URI = os.environ["BR_STUB_URL"]; ba.LOG_FILE = os.environ["IDX_APPLOG"]
p = ba.build_payload(session_key=os.environ["BR_STUB_KEY"])
# the pre-v3.0.6 key set must be present and unchanged in shape
required = {"generated", "version", "log", "indexes", "buckets", "runs", "audit",
            "audit_stats", "event_audit", "guard", "host"}
assert required <= set(p), sorted(required - set(p))
assert set(p["log"]) == {"state", "lines"}, p["log"]
assert set(p["host"]) == {"disk", "splunk_home"}, p["host"]
assert set(p["guard"]) == {"mode", "detail"}, p["guard"]
for r in p["runs"]:
    assert {"run_id", "time", "date", "duration_s", "duration_str", "indexes",
            "buckets", "skipped", "status", "event_verdict", "mode", "renamed"} <= set(r), r
for a in p["audit"]:
    assert set(a) == {"t", "level", "runid", "msg"}, a
for b in p["buckets"]:
    assert {"index", "legacy_db", "legacy_colddb", "migrated", "pending_bytes", "migrated_bytes"} <= set(b), b
# additive v3.0.6 keys
assert {"bucket_state", "read_source", "sources"} <= set(p)
import json; json.dumps(p)  # serializable (no datetime leak)
PYEOF
}
run_test "ip3. payload keys drop-in: existing keys/shapes unchanged, v3.0.6 additive only" test_keys_dropin

# ---------------------------------------------------------------------------
test_wipe_survival() {
    # delete the app-local log + state (the cluster bundle-overwrite wipe)
    rm -rf "$APPLOG" "$APPSTATE"
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("br_api", os.environ["IDX_API"])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.INDEX_MGMT_URI = os.environ["BR_STUB_URL"]; ba.LOG_FILE = os.environ["IDX_APPLOG"]
assert not os.path.exists(os.environ["IDX_APPLOG"]), "wipe did not remove the local log"
p = ba.build_payload(session_key=os.environ["BR_STUB_KEY"])
# FULL audit + history + bucket state STILL render from the indexes
assert p["read_source"] == "index", p["read_source"]
assert p["sources"]["bucket_state"] == "index", p["sources"]
assert len(p["runs"]) >= 1 and p["runs"][0]["run_id"] == "br_idx_001", p["runs"]
assert any("migration complete" in a["msg"] for a in p["audit"]), p["audit"]
assert len(p["event_audit"]) >= 1 and p["event_audit"][0]["delta"] == 0, p["event_audit"]
assert len(p["bucket_state"]) >= 3, p["bucket_state"]
print("wipe-survival: audit+history+bucket_state rendered from indexes with local log/state DELETED")
PYEOF
}
run_test "ip4. WIPE-STATE survival: delete app state/+log -> audit+history+bucket state still from indexes" test_wipe_survival

# ---------------------------------------------------------------------------
test_labeled_fallback() {
    # restore a local log, point the index at a DEAD endpoint -> labeled cache
    mkdir -p "$APPLOG"
    printf '[2026-12-11 11:00:00] [INFO] bucket-roller v3.0.5 starting; run id: br_local_001; dry_run=0; as_root=0; user=akai; requested_via=cli\n' > "$APPLOG/bucket_roller.log"
    printf '[2026-12-11 11:00:09] [INFO] migration complete; indexes=main; total_legacy_buckets=1; outcome=success; renamed=1; skipped=0; skipped_indexes=none\n' >> "$APPLOG/bucket_roller.log"
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("br_api", os.environ["IDX_API"])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.INDEX_MGMT_URI = "http://127.0.0.1:1"; ba.LOG_FILE = os.environ["IDX_APPLOG"]
p = ba.build_payload(session_key=os.environ["BR_STUB_KEY"])
assert p["read_source"] == "local-cache", p["read_source"]
assert p["sources"]["audit_stream"] == "local-cache" and p["sources"]["bucket_state"] == "local-cache", p["sources"]
assert any(r["run_id"] == "br_local_001" for r in p["runs"]), p["runs"]
assert p["log"]["state"] == "ok", p["log"]
# index down AND local missing -> honest empty, never fabricated
ba.LOG_FILE = os.path.join(os.environ["IDX_TMP"], "absent.log")
ba._LOG_CACHE[:] = [None, None]; ba._AUDIT_IDX_CACHE[:] = [0.0, None]; ba._SNAP_IDX_CACHE[:] = [0.0, None]
p2 = ba.build_payload(session_key=os.environ["BR_STUB_KEY"])
assert p2["read_source"] == "local-cache" and p2["log"]["state"] == "missing", p2["log"]
assert p2["runs"] == [] and p2["audit"] == [], "must be honestly empty, not invented"
PYEOF
}
run_test "ip5. index unreachable -> LABELED local-cache fallback; down+missing = honest empty (no silent drop)" test_labeled_fallback

# ---------------------------------------------------------------------------
test_spool_redelivery() {
    local spool="$TMPDIR_TEST/spooltest"; mkdir -p "$spool"
    local stubbin="$TMPDIR_TEST/splunk-oneshot"; cp "$STUB_ONESHOT" "$stubbin"; chmod +x "$stubbin"
    # v3.1.0 §1.4 hermetic confirm seam: every re-POSTed key reports as landed
    # (the read-back stand-in; channel mechanics are proven elsewhere).
    cat > "$TMPDIR_TEST/confirm-all.sh" <<'EOF'
#!/bin/sh
for k in "$@"; do printf '%s\n' "$k"; done
EOF
    chmod +x "$TMPDIR_TEST/confirm-all.sh"
    # a NEW run's events sit undelivered in the spool (v3.1.0 shape: keyed)
    python3 - "$spool/oneshot.ndjson" <<'PYEOF'
import json, sys
T = 1796900500
evts = [(T, "INFO", "run_start", "br_spool_002:1:run_start", "bucket-roller v3.0.5 starting; run id: br_spool_002; dry_run=0; as_root=0; user=akai; requested_via=cli"),
        (T+9, "INFO", "run_end", "br_spool_002:2:run_end", "migration complete; indexes=main; total_legacy_buckets=2; outcome=success; renamed=2; skipped=0; skipped_indexes=none")]
with open(sys.argv[1], "w") as fh:
    for t, lv, ac, key, msg in evts:
        fh.write(json.dumps({"time": t, "host": "h", "index": "bucket_roller", "source": "bucket-roller",
                             "sourcetype": "bucket_roller:cli",
                             "event": {"run_id": "br_spool_002", "level": lv, "action": ac,
                                       "event_key": key, "index": "main",
                                       "bucket": "", "guid": "", "message": msg}}) + "\n")
PYEOF
    # drain via the REAL CLI path -> stub oneshot forwarder -> stub index
    # v3.1.0 SEMANTIC UPDATE: per-record re-POST + confirm-before-truncate -
    # the seam stands in for the index read-back, the truncation + searchability
    # assertions below prove the whole path.
    (
        source "$CLI"; trap - ERR EXIT; set +e
        SPLUNK_USER="$(id -un)"; SPLUNK_BIN="$stubbin"
        ONESHOT_SPOOL_DIR="$spool"; HEC_INDEX="bucket_roller"; LOG_FILE="$TMPDIR_TEST/spool.log"
        ONESHOT_INDEX="bucket_roller"
        BUCKET_ROLLER_CONFIRM_SEARCH_CMD="$TMPDIR_TEST/confirm-all.sh"
        export BUCKET_ROLLER_CONFIRM_SEARCH_CMD
        oneshot_spool_drain
    ) >/dev/null 2>&1
    # spool truncated after CONFIRMED drain + the re-delivered run is searchable in the index
    [[ ! -s "$spool/oneshot.ndjson" ]] || { printf '  spool must be truncated after confirmed drain\n' >&2; return 1; }
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("br_api", os.environ["IDX_API"])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.INDEX_MGMT_URI = os.environ["BR_STUB_URL"]; ba.LOG_FILE = os.environ["IDX_APPLOG"]
p = ba.build_payload(session_key=os.environ["BR_STUB_KEY"])
assert any(r["run_id"] == "br_spool_002" for r in p["runs"]), "spool re-delivery not searchable: %s" % [r["run_id"] for r in p["runs"]]
PYEOF
    # NO SILENT DROP: a failed drain (dead server) KEEPS the spool
    local spool2="$TMPDIR_TEST/spoolfail"; mkdir -p "$spool2"
    printf '{"time":1796900900,"index":"bucket_roller","sourcetype":"bucket_roller:cli","event":{"run_id":"br_keep","level":"INFO","action":"run_end","message":"migration complete; indexes=main; outcome=success; renamed=1"}}\n' > "$spool2/oneshot.ndjson"
    (
        source "$CLI"; trap - ERR EXIT; set +e
        SPLUNK_USER="$(id -un)"; SPLUNK_BIN="$stubbin"
        ONESHOT_SPOOL_DIR="$spool2"; HEC_INDEX="bucket_roller"; LOG_FILE="$TMPDIR_TEST/spool2.log"
        BR_STUB_URL="http://127.0.0.1:1"
        oneshot_spool_drain
    ) >/dev/null 2>&1
    [[ -s "$spool2/oneshot.ndjson" ]] || { printf '  failed drain must KEEP the spool (no silent drop)\n' >&2; return 1; }
}
run_test "ip6. spool re-delivery via real CLI drain -> index searchable; failed drain keeps spool" test_spool_redelivery

# ---------------------------------------------------------------------------
test_ui_renders_from_index() {
    [[ -n "$NODE_BIN" ]] || { printf '  no node binary\n' >&2; return 1; }
    # generate an index-backed payload (post-wipe) for the screens
    python3 - <<'PYEOF'
import importlib.util, json, os
spec = importlib.util.spec_from_file_location("br_api", os.environ["IDX_API"])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.INDEX_MGMT_URI = os.environ["BR_STUB_URL"]; ba.LOG_FILE = os.environ["IDX_APPLOG"]
p = ba.build_payload(session_key=os.environ["BR_STUB_KEY"])
json.dump(p, open(os.path.join(os.environ["IDX_TMP"], "payload.json"), "w"))
PYEOF
    "$NODE_BIN" - "$REPO_ROOT/webapp/js/screens/history.js" "$REPO_ROOT/webapp/js/screens/audit.js" "$REPO_ROOT/webapp/js/screens/overview.js" "$TMPDIR_TEST/payload.json" <<'EOF'
const fs = require("fs"), vm = require("vm");
const payload = JSON.parse(fs.readFileSync(process.argv[5], "utf8"));
function loadScreen(path, extra) {
  const src = fs.readFileSync(path, "utf8");
  const ctx = Object.assign({ window: {}, Promise, matchMedia: () => ({ matches: true }),
    document: { createElement: () => ({ style: {}, className: "", dataset: {},
      set innerHTML(v) { this._html = v; }, get innerHTML() { return this._html || ""; },
      appendChild() {}, querySelectorAll: () => [], addEventListener() {} }),
      querySelector: () => null, querySelectorAll: () => [] },
    setInterval: () => 0, clearInterval: () => {} }, extra || {});
  ctx.window.BRData = { api: () => Promise.resolve(payload), gb: (b) => (Number(b) / 1e9).toFixed(1),
    // v3.2.0: faithful replica of the real D.vol (run-tests.sh test 140 pins it)
    vol: (b) => { b = Number(b); if (!isFinite(b)) b = 0;
      return b < 1e3 ? Math.round(b) + " B" : b < 1e6 ? (b / 1e3).toFixed(1) + " KB"
        : b < 1e9 ? (b / 1e6).toFixed(1) + " MB" : (b / 1e9).toFixed(1) + " GB"; },
    sums: (ix) => { const s = { legacyDb: 0, legacyCold: 0, migrated: 0, pendingBytes: 0, migratedBytes: 0 };
      (ix || []).forEach((r) => { s.legacyDb += Number(r.legacy_db) || 0; s.legacyCold += Number(r.legacy_colddb) || 0;
        s.migrated += Number(r.migrated) || 0; s.pendingBytes += Number(r.pending_bytes) || 0; s.migratedBytes += Number(r.migrated_bytes) || 0; }); return s; } };
  ctx.window.BR = { esc: (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c])) };
  ctx.window.CalScene = { countUps() {}, audit() {} };
  // v3.1.0 §6.9: screens register their live poll with the shell controller
  ctx.window.BRShell = { poll() {}, stopPoll() {} };
  vm.runInNewContext(src, ctx);
  return ctx.window.BRScreens;
}
(async () => {
  // history renders runs from the index-backed payload + INDEX badge
  const h = loadScreen(process.argv[2]).history;
  const hs = await h.load();
  if (!hs.runs.some((r) => r[1] === "br_idx_001")) throw new Error("history runs not from index: " + JSON.stringify(hs.runs));
  const hhtml = h.render(hs);
  if (!hhtml.includes("INDEX")) throw new Error("history missing INDEX source badge");
  // run rows are built by init() into #tbody - capture them
  // (v3.1.0 §6.9: init() also applies the level filter via querySelectorAll)
  const rows = [];
  const tbody = { appendChild: (tr) => rows.push(tr), querySelectorAll: () => [] };
  const hroot = { querySelector: (sel) => (sel === "#tbody" ? tbody : null), querySelectorAll: () => [] };
  h.init(hroot, hs);
  const rowHtml = rows.map((r) => r._html || "").join("\n");
  if (!rowHtml.includes("br_idx_001")) throw new Error("history run id not rendered");
  // audit renders the stream + bucket state + badges from the index
  const a = loadScreen(process.argv[3]).audit;
  const as = await a.load();
  if (!as.pool.length) throw new Error("audit pool empty");
  if (!as.bucketState.length) throw new Error("audit bucket state empty");
  const ahtml = a.render(as);
  if (!ahtml.includes("INDEX")) throw new Error("audit missing INDEX badge");
  if (!ahtml.includes("Bucket state")) throw new Error("audit missing bucket-state panel");
  if (!ahtml.includes("db_1600000600_1599999600_1")) throw new Error("audit bucket record not rendered");
  // overview reads runs + shows the badge
  const o = loadScreen(process.argv[4]).overview;
  const os = await o.load();
  if (os.runs < 1) throw new Error("overview runs not from index");
  if (!o.render(os).includes("INDEX")) throw new Error("overview missing INDEX badge");
  // a local-cache payload must show the LOCAL CACHE badge (honest fallback)
  const cached = Object.assign({}, payload, { read_source: "local-cache", sources: { audit_stream: "local-cache", bucket_state: "local-cache" } });
  const h2ctx = loadScreen(process.argv[2]);
  // re-load with cached payload by overriding api
  const src = fs.readFileSync(process.argv[2], "utf8");
  const ctx = { window: {}, Promise, matchMedia: () => ({ matches: true }), document: { createElement: () => ({ style: {} }) } };
  ctx.window.BRData = { api: () => Promise.resolve(cached), gb: (b) => (Number(b) / 1e9).toFixed(1),
    vol: (b) => { b = Number(b); if (!isFinite(b)) b = 0;
      return b < 1e3 ? Math.round(b) + " B" : b < 1e6 ? (b / 1e3).toFixed(1) + " KB"
        : b < 1e9 ? (b / 1e6).toFixed(1) + " MB" : (b / 1e9).toFixed(1) + " GB"; },
    sums: () => ({ legacyDb: 0, legacyCold: 0, migrated: 0, pendingBytes: 0, migratedBytes: 0 }) };
  ctx.window.BR = { esc: (s) => String(s) };
  vm.runInNewContext(src, ctx);
  const cs = await ctx.window.BRScreens.history.load();
  if (!ctx.window.BRScreens.history.render(cs).includes("LOCAL CACHE")) throw new Error("fallback badge missing");
  console.log("UI renders audit+history+bucket-state from index; INDEX/LOCAL CACHE badges OK");
})().catch((e) => { console.error("ip7 FAIL: " + e.message); process.exit(1); });
EOF
}
run_test "ip7. UI (history/audit/overview) renders from index-backed payload + source badges" test_ui_renders_from_index

# ---------------------------------------------------------------------------
test_no_silent_drop() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("br_api", os.environ["IDX_API"])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
GUID = os.environ["IDX_GUID"]
# sourcetype pinned to A's authoritative writer family
assert ba.SNAPSHOT_SOURCETYPE == "bucket_roller:snapshot", ba.SNAPSHOT_SOURCETYPE
# action is a JSON key in _raw (NOT an indexed field) -> filtered POST-spath
assert '| where action="snapshot_bucket"' in ba.SNAPSHOT_SPL, ba.SNAPSHOT_SPL
assert "snapshot action=" not in ba.SNAPSHOT_SPL, "action must NOT be in the search clause"
# A's ACTUAL snapshot_bucket fields: name=bucket, data index=bucket_index,
# size_on_disk_mb (MB float), migrated 0/1, event_count, earliest/latest, run_id.
rec = ba._norm_bucket_record({"bucket_index": "main", "bucket": "db_1600001200_1600000600_2_" + GUID,
                              "state": "warm", "migrated": "1", "event_count": "456",
                              "size_on_disk_mb": "12.5", "earliest": "1600000600",
                              "latest": "1600001200", "run_id": "br_idx_001"})
assert rec["index"] == "main" and rec["bucket"].endswith(GUID), rec
assert rec["size_on_disk_mb"] == 12.5 and rec["event_count"] == 456 and rec["migrated"] is True, rec
assert rec["guid"] == GUID and rec["subdir"] is None, rec   # guid derived from name; subdir NOT fabricated
assert "size_bytes" not in rec, "must NOT invent size_bytes"
assert rec["old_name"] is None and rec["new_name"] is None, rec  # rename-pair fields absent on inventory
# legacy bucket: no GUID suffix -> guid None, migrated 0 -> False, missing numbers None
leg = ba._norm_bucket_record({"bucket_index": "main", "bucket": "db_1600000600_1599999600_1", "migrated": "0"})
assert leg["guid"] is None and leg["migrated"] is False and leg["event_count"] is None, leg
# name shadowed by the empty standard bucket field -> recovered from A's message
shadow = ba._norm_bucket_record({"bucket": "", "bucket_index": "main", "migrated": "0",
                                 "message": "bucket state: db_1600000600_1599999600_1 index=main state=warm migrated=0"})
assert shadow["bucket"] == "db_1600000600_1599999600_1", shadow
# junk numbers -> None (never a fabricated 0)
bad = ba._norm_bucket_record({"bucket_index": "main", "bucket": "b", "event_count": "lots", "size_on_disk_mb": "x"})
assert bad["event_count"] is None and bad["size_on_disk_mb"] is None, bad
# rows->lines coerces/skips hostile payloads, never invents a line
lines = ba._rows_to_lines([{"message": "ok", "level": "info", "time": 1796900000},
                           {"message": 123, "level": "INFO"}, "notadict", {"level": "INFO"}])
assert len(lines) == 1 and lines[0]["msg"] == "ok" and lines[0]["level"] == "INFO", lines
# dedup keeps newest per (index,bucket)
d = ba._dedup_snapshot([{"bucket_index": "main", "bucket": "b", "state": "warm", "_time": 2},
                        {"bucket_index": "main", "bucket": "b", "state": "hot", "_time": 1}])
assert len(d) == 1 and d[0]["state"] == "warm", d
PYEOF
    # node --check gate on the shipped screens
    [[ -n "$NODE_BIN" ]] && for f in history audit overview; do
        "$NODE_BIN" --check "$REPO_ROOT/webapp/js/screens/$f.js" || return 1
    done
    python3 -m py_compile "$API" || return 1
}
run_test "ip8. no silent drop: A-field-map coercion, guid-from-name, no invented bytes, hostile skip, dedup, gates" test_no_silent_drop

# ---------------------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then printf 'failed: %s\n' "${FAILED_TESTS[*]}"; exit 1; fi
exit 0
