#!/usr/bin/env bash
# test-eventcount.sh - STANDALONE fixture harness for bin/br_eventcount.py
# (event-count audit: PRE/POST counts, reconciliation, cluster-proof honesty).
#
# Hermetic: NO Splunk, NO network. Every REST-touching path is exercised
# through the duck-typed transport stub (.search / .get_json) with fixture and
# HOSTILE payloads - string-typed counts/epochs are coerced at the boundary
# (this codebase's string-payload bug history), garbage becomes an explicit
# error, NEVER a fabricated 0. Filesystem tests use a fixture SPLUNK_HOME.
#
# Run directly:            bash tests/test-eventcount.sh   (exit 0 = all pass)
# Integration (v3.0.4):    add to tests/run-tests.sh - see
#                          docs/eventcount-integration.md §Harness wiring.
#
# Style parity with run-tests.sh: pass/fail counters, run_test subshells.

# shellcheck disable=SC2317
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MOD="$REPO_ROOT/bucket_roller/bin/br_eventcount.py"
LP="$REPO_ROOT/bucket_roller/bin/br_logparse.py"

TMPDIR_TEST="$(mktemp -d "${TMPDIR:-/tmp}/br-eventcount-tests.XXXXXX")"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

PASS=0
FAIL=0
FAILED_TESTS=()
pass() { PASS=$((PASS+1)); printf 'PASS: %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf 'FAIL: %s\n' "$1"; }
run_test() {
    local name="$1"; shift
    if ( "$@" ) >/dev/null; then pass "$name"; else fail "$name"; fi
}

command -v python3 >/dev/null 2>&1 || { echo "python3 not installed" >&2; exit 1; }
[[ -f "$MOD" ]] || { echo "missing $MOD" >&2; exit 1; }

# Fixture SPLUNK_HOME: one audited index with legacy + migrated + degenerate
# buckets, a cold legacy bucket, hot/non-bucket noise, and a GUID constant.
FX_GUID="A1B2C3D4-E5F6-7A8B-9C0D-EF1234567890"
FX="$TMPDIR_TEST/splunk-home"
mkdir -p "$FX/etc" "$FX/bin" "$FX/var/lib/splunk/auditidx/db" "$FX/var/lib/splunk/auditidx/colddb"
printf 'guid = %s\n' "$FX_GUID" > "$FX/etc/instance.cfg"
mkdir -p "$FX/var/lib/splunk/auditidx/db/db_1600000600_1599999600_1"          # legacy warm
mkdir -p "$FX/var/lib/splunk/auditidx/db/db_1600001200_1600000600_2_${FX_GUID}" # migrated
mkdir -p "$FX/var/lib/splunk/auditidx/db/rb_1600001800_1600001200_3"          # legacy replicated
mkdir -p "$FX/var/lib/splunk/auditidx/db/tb_1600002400_1600001800_4"          # legacy thawed-style
mkdir -p "$FX/var/lib/splunk/auditidx/db/db_1600003000_1600003000_5"          # zero-width range
mkdir -p "$FX/var/lib/splunk/auditidx/db/hot_v1_9"                            # hot: never legacy
mkdir -p "$FX/var/lib/splunk/auditidx/db/somedir"                             # noise
touch    "$FX/var/lib/splunk/auditidx/db/notabucketfile"                      # noise
mkdir -p "$FX/var/lib/splunk/auditidx/colddb/db_1599999000_1599998600_9"      # legacy cold

export FX MOD LP FX_GUID TMPDIR_TEST

# ---------------------------------------------------------------------------
test_compile_gate() {
    python3 -m py_compile "$MOD" || return 1
    # importable WITHOUT splunk, and WITHOUT ssl (live-proved: bare bundled
    # py3.7 has no ssl; urllib.request treats ssl as optional at import). Block
    # ssl/_ssl, then prove the module imports + pure/reconcile/empty paths run,
    # and the REST transport gives the honest 'splunk cmd python3' guidance.
    python3 - <<'PYEOF'
import importlib.util, os, sys
class BlockSSL:
    def find_spec(self, name, path=None, target=None):
        if name in ("ssl", "_ssl"):
            raise ImportError("blocked: simulating bare bundled py3.7 (no ssl)")
        return None
sys.meta_path.insert(0, BlockSSL())
for m in ("ssl", "_ssl", "urllib.request"):
    sys.modules.pop(m, None)
spec = importlib.util.spec_from_file_location("br_eventcount", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
assert ec.__doc__, "module docstring lost"
assert not any(k.startswith("splunk") for k in sys.modules), "splunk import leaked"
res = {"ok": True, "index": "x", "total": 5, "method": "tstats", "error": None,
       "per_bucket": [{"earliest": 1, "latest": 2, "count": 5}]}
r = ec.reconcile(res, dict(res))
assert r["verdict"] == "pass" and r["delta"] == 0, r
# empty count needs no transport/ssl -> honest 0 even with ssl blocked
z = ec.count_events(os.environ["FX"], "auditidx", [])
assert z["ok"] and z["total"] == 0, z
# REST transport with ssl blocked -> honest CountError guidance, NOT a traceback
try:
    ec.RestTransport(splunk_home=os.environ["FX"])
    raise SystemExit("RestTransport built without ssl - should have raised")
except ec.CountError as e:
    assert "splunk cmd python3" in str(e), str(e)
# and count_events surfaces it as unavailable (never a fabricated number)
u = ec.count_events(os.environ["FX"], "auditidx", [{"earliest": 1, "latest": 2}])
assert u["ok"] is False and u["method"] == "unavailable" and u["total"] is None, u
assert "splunk cmd python3" in u["error"], u
print("ssl-free pure paths OK")
PYEOF
}
run_test "ec1. py_compile + splunk-free import + ssl-free pure/reconcile/empty paths" test_compile_gate

# ---------------------------------------------------------------------------
test_coercion() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
E = ec.CountError
# epochs: int / integer-string / int-valued float accepted; junk rejected
for v in (1600000000, "1600000000", " 1600000000 ", 1600000000.0, 0, "0"):
    assert ec._to_epoch(v, "x") == int(float(v)), v
for v in (True, False, None, "", "abc", "12.5", "-5", -5, 1.5, [], {}, "1;.search"):
    try: ec._to_epoch(v, "x"); raise SystemExit("accepted bad epoch %r" % (v,))
    except E: pass
# counts: tstats returns STRING numbers - the exact historical bug class
for v in (22394, "22394", " 22394 ", 22394.0, 0, "0"):
    assert ec._to_count(v, "x") == int(float(v)), v
for v in (True, None, "", "abc", "12.5", "-3", -3, [], {}, "22394 ", {"count": 1}):
    if v == "22394 ": continue  # whitespace-padded numeric string is legal
    try: ec._to_count(v, "x"); raise SystemExit("accepted bad count %r" % (v,))
    except E: pass
PYEOF
}
run_test "ec2. boundary coercion: string payloads in, bool/junk/negative rejected" test_coercion

# ---------------------------------------------------------------------------
test_ranges() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
E = ec.CountError
r = ec.normalize_ranges([{"earliest": "1600000600", "latest": "1600001200"},
                         {"earliest": 1599999600, "latest": 1600000600},
                         {"earliest": 1599999600, "latest": 1600000600}])  # dup
assert r == [{"earliest": 1599999600, "latest": 1600000600},
             {"earliest": 1600000600, "latest": 1600001200}], r  # sorted+deduped
assert ec.normalize_ranges([]) == []
for bad in ([{"earliest": 5, "latest": 4}],            # reversed: caller bug, surfaced
            [{"earliest": 5}],                          # missing key
            ["notadict"], [{"earliest": "x", "latest": 1}],
            "notalist", [{"earliest": True, "latest": 2}]):
    try: ec.normalize_ranges(bad); raise SystemExit("accepted %r" % (bad,))
    except E: pass
try: ec.normalize_ranges([{"earliest": 1, "latest": 2}] * (ec.MAX_RANGES + 1))
except E: pass
else: raise SystemExit("range cap missing")
PYEOF
}
run_test "ec3. range normalization: coerce/sort/dedupe, reversed pair rejected" test_ranges

# ---------------------------------------------------------------------------
test_tstats_stub() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
RANGES = [{"earliest": 1599999600, "latest": 1600000600},
          {"earliest": 1600000600, "latest": 1600001200}]
def spl(e, l): return "| tstats count where index=auditidx earliest=%d latest=%d" % (e, l)
class Stub:
    def __init__(self): self.calls = []
    def search(self, s):
        self.calls.append(s)
        # HOSTILE string-typed counts - the exact 9.2.1 REST shape
        return {spl(1599999600, 1600000600): [{"count": "22394"}],
                spl(1600000600, 1600001200): [{"count": "1486"}]}[s]
st = Stub()
out = ec.count_events(os.environ["FX"], "auditidx", RANGES, transport=st)
assert out["ok"] is True and out["error"] is None, out
assert out["method"] == "tstats" and out["index"] == "auditidx"
assert out["total"] == 23880 and isinstance(out["total"], int), out
assert out["per_bucket"] == [{"earliest": 1599999600, "latest": 1600000600, "count": 22394},
                             {"earliest": 1600000600, "latest": 1600001200, "count": 1486}], out
assert set(out) == {"ok", "method", "index", "total", "per_bucket", "per_dir",
                    "error", "elapsed_ms"}
# v3.1.2: tstats has NO dir granularity -> per_dir is present but empty
# (schema-stable key; the per-dir verdict baseline comes from dbinspect only)
assert out["per_dir"] == [], out
assert isinstance(out["elapsed_ms"], int)
assert st.calls == [spl(1599999600, 1600000600), spl(1600000600, 1600001200)]  # SAME ranges, one job each
# ranges accepted as strings end-to-end (coercion at the contract boundary)
out2 = ec.count_events(os.environ["FX"], "auditidx",
                       [{"earliest": "1599999600", "latest": "1600000600"}], transport=st)
assert out2["ok"] and out2["total"] == 22394, out2
PYEOF
}
run_test "ec4. tstats contract: string counts coerced, exact output shape, one job per range" test_tstats_stub

# ---------------------------------------------------------------------------
test_hostile_unavailable() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
R = [{"earliest": 100, "latest": 200}]
SPL = "| tstats count where index=auditidx earliest=100 latest=200"
def run(rows=None, fail=None):
    class Stub:
        def search(self, s):
            assert s == SPL, s
            if fail: raise ec.CountError(fail)
            return rows
    return ec.count_events(os.environ["FX"], "auditidx", R, transport=Stub())
# garbage count -> ok False, total None, count None - NEVER 0
for rows in ([{"count": "abc"}], [{"count": None}], [{}], [], [{"count": True}],
             [{"count": "12.5"}], "notalist", [None]):
    out = run(rows=rows)
    assert out["ok"] is False, (rows, out)
    assert out["total"] is None, (rows, out)
    assert out["method"] == "unavailable", (rows, out)
    assert out["error"], (rows, out)
    if rows and isinstance(rows, list) and rows and isinstance(rows[0], dict):
        assert out["per_bucket"][0]["count"] is None, (rows, out)
# transport failure -> unavailable with empty per_bucket (no partial fiction)
out = run(fail="management REST unreachable after retry:Connection refused")
assert out == {k: out[k] for k in out} and out["ok"] is False
assert out["method"] == "unavailable" and out["total"] is None and out["per_bucket"] == []
assert "unreachable" in out["error"]
# injection hostile index / ranges -> rejected before any search
class Boom:
    def search(self, s): raise SystemExit("SEARCH REACHED with hostile input: " + s)
for idx in ("os; rm -rf", "os|stats", "../etc", "", None, "os`id`"):
    out = ec.count_events(os.environ["FX"], idx, R, transport=Boom())
    assert out["ok"] is False and out["method"] == "unavailable", (idx, out)
out = ec.count_events(os.environ["FX"], "auditidx",
                      [{"earliest": "0; search index=_internal", "latest": 200}], transport=Boom())
assert out["ok"] is False
PYEOF
}
run_test "ec5. hostile payloads + transport failure: unavailable != 0, injection never reaches search" test_hostile_unavailable

# ---------------------------------------------------------------------------
test_empty_zero() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
class Boom:
    def search(self, s): raise SystemExit("network touched for empty ranges")
out = ec.count_events(os.environ["FX"], "auditidx", [], transport=Boom())
assert out["ok"] is True and out["total"] == 0 and out["per_bucket"] == [], out
PYEOF
}
run_test "ec6. empty legacy list = honest 0 (no network, not unavailable)" test_empty_zero

# ---------------------------------------------------------------------------
test_dbinspect_stub() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
class Stub:
    def __init__(self, rows): self.rows = rows; self.calls = []
    def search(self, s):
        self.calls.append(s); assert s == "| dbinspect index=auditidx", s
        return self.rows
# string-typed epochs/counts (hostile REST/proxy payload), shared-range rows SUM
rows = [{"startEpoch": "100", "endEpoch": "200", "eventCount": "10"},
        {"startEpoch": "100", "endEpoch": "200", "eventCount": "5"},
        {"startEpoch": "200", "endEpoch": "300", "eventCount": "7"}]
out = ec.count_events(os.environ["FX"], "auditidx",
                      [{"earliest": 100, "latest": 200}, {"earliest": 200, "latest": 300}],
                      method="dbinspect", transport=Stub(rows))
assert out["ok"] and out["method"] == "dbinspect" and out["total"] == 22, out
assert [b["count"] for b in out["per_bucket"]] == [15, 7], out
st = Stub(rows); ec.count_events(os.environ["FX"], "auditidx",
    [{"earliest": 100, "latest": 200}], method="dbinspect", transport=st)
assert len(st.calls) == 1  # ONE job for the whole index (the 524 ms live path)
# missing row -> not registered -> count None, ok False (never a fabricated 0)
out = ec.count_events(os.environ["FX"], "auditidx", [{"earliest": 900, "latest": 999}],
                      method="dbinspect", transport=Stub(rows))
assert out["ok"] is False and out["total"] is None and out["per_bucket"][0]["count"] is None, out
assert "not registered" in out["error"]
# garbage eventCount / epoch -> honest error
for bad in ([{"startEpoch": "100", "endEpoch": "200", "eventCount": "lots"}],
            [{"startEpoch": "x", "endEpoch": "200", "eventCount": "1"}]):
    out = ec.count_events(os.environ["FX"], "auditidx", [{"earliest": 100, "latest": 200}],
                          method="dbinspect", transport=Stub(bad))
    assert out["ok"] is False and out["total"] is None, (bad, out)
# unknown method rejected
out = ec.count_events(os.environ["FX"], "auditidx", [{"earliest": 1, "latest": 2}],
                      method="magic", transport=Stub(rows))
assert out["ok"] is False and "method" in out["error"]
PYEOF
}
run_test "ec7. dbinspect: one job, string coercion, shared-range sum, missing row != 0" test_dbinspect_stub

# ---------------------------------------------------------------------------
test_reconcile() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
def res(total, per, ok=True, index="auditidx", method="tstats", error=None):
    return {"ok": ok, "method": method if ok else "unavailable", "index": index,
            "total": total, "per_bucket": per, "error": error}
P = [{"earliest": 100, "latest": 200, "count": 10}, {"earliest": 200, "latest": 300, "count": 5}]
before = res(15, P)
after  = res(15, [dict(b) for b in P])
r = ec.reconcile(before, after)
assert r["ok"] and r["verdict"] == "pass" and r["delta"] == 0, r
assert r["events_before"] == 15 and r["events_after"] == 15
assert r["per_bucket"] == [{"earliest": 100, "latest": 200, "events_before": 10, "events_after": 10, "delta": 0},
                           {"earliest": 200, "latest": 300, "events_before": 5, "events_after": 5, "delta": 0}], r
# string-typed totals/counts through reconcile (coercion holds at EVERY boundary)
r = ec.reconcile(res("15", [{"earliest": 100, "latest": 200, "count": "15"}]),
                 res("15", [{"earliest": 100, "latest": 200, "count": "15"}]))
assert r["ok"] and r["delta"] == 0 and r["events_before"] == 15, r
# event loss -> mismatch, delta negative, ok True (computed) but verdict carries it
after_loss = res(12, [{"earliest": 100, "latest": 200, "count": 10}, {"earliest": 200, "latest": 300, "count": 2}])
r = ec.reconcile(before, after_loss)
assert r["ok"] and r["verdict"] == "mismatch" and r["delta"] == -3, r
assert r["per_bucket"][1]["delta"] == -3
# unavailable side -> verdict unavailable, delta None, ok False (NEVER delta 0 fiction)
bad = res(None, [], ok=False, error="management REST unreachable")
for b, a in ((bad, after), (before, bad), (bad, bad)):
    r = ec.reconcile(b, a)
    assert r["ok"] is False and r["verdict"] == "unavailable" and r["delta"] is None, r
    assert r["events_before"] is None or r["events_after"] is None
# different range sets / index -> ranges_differ, never silently reconciled
r = ec.reconcile(before, res(15, [{"earliest": 100, "latest": 200, "count": 15}]))
assert r["verdict"] == "ranges_differ" and r["ok"] is False and r["delta"] is None, r
r = ec.reconcile(before, res(15, P, index="other"))
assert r["verdict"] == "ranges_differ", r
# malformed payloads -> honest error, no traceback
r = ec.reconcile({"ok": True, "index": "auditidx", "total": 1, "per_bucket": [{"bogus": 1}]}, after)
assert r["ok"] is False and r["error"], r
r = ec.reconcile(None, None)
assert r["ok"] is False and r["error"], r
PYEOF
}
run_test "ec8. reconcile: delta-0 pass, loss mismatch, unavailable != 0, ranges_differ guard" test_reconcile

# ---------------------------------------------------------------------------
test_filesystem_parity() {
    python3 - <<'PYEOF'
import importlib.util, os
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); return m
ec = load("ec", os.environ["MOD"]); lp = load("lp", os.environ["LP"])
fx = os.environ["FX"]; guid = os.environ["FX_GUID"]
ranges = ec.legacy_ranges(fx, "auditidx")
# legacy dirs only: db_1, rb_3, tb_4, zero-width db_5, cold db_9 - NOT the GUID dir/hot/noise
assert ranges == [{"earliest": 1599998600, "latest": 1599999000},
                  {"earliest": 1599999600, "latest": 1600000600},
                  {"earliest": 1600001200, "latest": 1600001800},
                  {"earliest": 1600001800, "latest": 1600002400},
                  {"earliest": 1600003000, "latest": 1600003000}], ranges
# PARITY with br_logparse.is_legacy_name (the SPA scan's predicate) on every fixture name
db = os.path.join(fx, "var", "lib", "splunk", "auditidx", "db")
for name in sorted(os.listdir(db)):
    if not os.path.isdir(os.path.join(db, name)): continue
    m = ec.BUCKET_DIR_RE.match(name)
    ec_legacy = bool(m) and not ec.GUID_TAIL_RE.search(name)
    assert ec_legacy == lp.is_legacy_name(name), ("parity drift", name)
# evidence: migrated range shows the GUID dir, legacy range the legacy dir
# (bucket_evidence returns ranges SORTED by earliest - normalize_ranges parity)
ev = ec.bucket_evidence(fx, "auditidx", [{"earliest": 1600000600, "latest": 1600001200},
                                          {"earliest": 1599999600, "latest": 1600000600}])
assert ev[0]["legacy_dirs"] == ["db_1600000600_1599999600_1"] and ev[0]["guid_dirs"] == [], ev
assert ev[1]["guid_dirs"] == ["db_1600001200_1600000600_2_" + guid] and ev[1]["legacy_dirs"] == [], ev
# db_<latest>_<earliest> order-proof: reversed-field dir still maps min/max
assert ec._range_of_dir("db_1636689087_1375048138_2") == (1375048138, 1636689087)
PYEOF
}
run_test "ec9. filesystem: legacy ranges, br_logparse predicate parity, GUID evidence" test_filesystem_parity

# ---------------------------------------------------------------------------
test_cluster_ready() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
fx = os.environ["FX"]; guid = os.environ["FX_GUID"]
db = os.path.join(fx, "var", "lib", "splunk", "auditidx", "db")
def row(e, l, path, count="5"):
    return {"startEpoch": str(e), "endEpoch": str(l), "eventCount": count,
            "bucketId": "auditidx~0~" + guid, "path": path, "state": "warm",
            "guId": guid}  # guId = INSTANCE guid even for legacy (live-proved) - not rename proof
class Stub:
    def __init__(self, rows): self.rows = rows
    def search(self, s):
        assert s == "| dbinspect index=auditidx", s
        if isinstance(self.rows, Exception): raise self.rows
        return self.rows
migrated_range = {"earliest": 1600000600, "latest": 1600001200}
legacy_range   = {"earliest": 1599999600, "latest": 1600000600}
missing_range  = {"earliest": 9000000000, "latest": 9000000600}
rows = [row(1600000600, 1600001200, db + "/db_1600001200_1600000600_2_" + guid),
        row(1599999600, 1600000600, db + "/db_1600000600_1599999600_1")]
after = {"ok": True, "method": "tstats", "index": "auditidx", "total": 10,
         "per_bucket": [{"earliest": 1600000600, "latest": 1600001200, "count": 5},
                        {"earliest": 1599999600, "latest": 1600000600, "count": 5}], "error": None}
out = ec.cluster_ready(fx, "auditidx", [migrated_range, legacy_range, missing_range],
                       after=after, transport=Stub(rows))
b = { (x["earliest"], x["latest"]): x for x in out["buckets"] }
m = b[(1600000600, 1600001200)]
assert m["verdict"] == "replication_ready" and m["registered"] and m["guid_registered"], m
assert m["searchable"] and m["count_after"] == 5
l = b[(1599999600, 1600000600)]
assert l["verdict"] == "not_migrated" and l["registered"], l
assert l["guid_registered"] is False, ("legacy path must NOT count as GUID-registered", l)
assert b[(9000000000, 9000000600)]["verdict"] == "missing"
assert out["ok"] is False  # not every range ready
assert out["peer_receipt"] == "not verifiable from this member"
assert "not verifiable from this member" in out["label"]
# all-migrated fixture view: only the migrated range -> ok True, still honest peer label
out = ec.cluster_ready(fx, "auditidx", [migrated_range], after=after, transport=Stub(rows))
assert out["ok"] is True and "replication-ready: 1/1" in out["label"], out
assert out["peer_receipt"] == "not verifiable from this member"
# registration unavailable -> registered None, verdict unverified, error surfaced
out = ec.cluster_ready(fx, "auditidx", [migrated_range], after=after,
                       transport=Stub(ec.CountError("management REST unreachable")))
assert out["ok"] is False and out["error"] and out["buckets"][0]["registered"] is None, out
assert out["buckets"][0]["verdict"] == "unverified"
# guid FIELD alone must never pass as rename proof: legacy path + instance guId
out = ec.cluster_ready(fx, "auditidx", [legacy_range], transport=Stub(rows))
assert out["buckets"][0]["guid_registered"] is False
PYEOF
}
run_test "ec10. cluster-proof: replication_ready vs not_migrated/missing/unverified, peer receipt always labelled" test_cluster_ready

# ---------------------------------------------------------------------------
test_auth_validation() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
E = ec.CountError
assert ec.validate_auth(None) == {}                      # local no-auth (CLI path)
assert ec.validate_auth({"session_key": "abc123DEF_-."}) == {"Authorization": "Splunk abc123DEF_-."}
# live-proved 9.2.1 admin sessionKey carries '^' and '_' - must be accepted
assert ec.validate_auth({"session_key": "abc^_DEF123"}) == {"Authorization": "Splunk abc^_DEF123"}
h = ec.validate_auth({"username": "akai", "password": "p:w"})
assert h["Authorization"].startswith("Basic ")
import base64
assert base64.b64decode(h["Authorization"][6:]).decode() == "akai:p:w"
for bad in ({"session_key": ""}, {"session_key": "abc\r\nX-Evil: 1"}, {"session_key": None},
            {"session_key": "key with space"}, {"username": "a\r\nb", "password": "x"},
            {"username": "a:b", "password": "x"}, {"username": "only"}, "notadict",
            {"session_key": True}):
    try: ec.validate_auth(bad); raise SystemExit("accepted bad auth %r" % (bad,))
    except E: pass
PYEOF
}
run_test "ec11. auth means: session-key/basic headers, CRLF + charset injection rejected" test_auth_validation

# ---------------------------------------------------------------------------
test_cross_check() {
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
class Stub:
    def __init__(self, doc): self.doc = doc
    def get_json(self, path, params=None):
        assert path == "/services/data/indexes/auditidx", path
        if isinstance(self.doc, Exception): raise self.doc
        return self.doc
doc = {"entry": [{"content": {"totalEventCount": "344606655"}}]}  # string-typed (hostile)
assert ec.index_total_event_count("auditidx", transport=Stub(doc)) == 344606655
counts = {"ok": True, "total": 344606655}
cc = ec.cross_check("auditidx", counts, transport=Stub(doc))
assert cc["matches"] is True and cc["total_event_count"] == 344606655, cc
cc = ec.cross_check("auditidx", {"ok": True, "total": 719369293}, transport=Stub(doc))
assert cc["matches"] is False and "overlapping" in cc["note"], cc
cc = ec.cross_check("auditidx", {"ok": True, "total": 100}, transport=Stub(doc))
assert cc["matches"] is False and "outside" in cc["note"], cc
cc = ec.cross_check("auditidx", {"ok": False, "total": None}, transport=Stub(doc))
assert cc["matches"] is None, cc
cc = ec.cross_check("auditidx", counts, transport=Stub(ec.CountError("down")))
assert cc["matches"] is None and "unavailable" in cc["note"], cc
try:
    ec.index_total_event_count("auditidx", transport=Stub({"entry": [{"content": {}}]}))
    raise SystemExit("missing totalEventCount accepted")
except ec.CountError: pass
PYEOF
}
run_test "ec12. index-total cross-check: coercion, overlap/hot notes, unavailable honesty" test_cross_check

# ---------------------------------------------------------------------------
test_cli() {
    local t="$TMPDIR_TEST/cli"
    mkdir -p "$t"
    # reconcile through the REAL CLI: fixture count JSONs with STRING totals
    cat > "$t/before.json" <<'EOF'
{"ok": true, "method": "tstats", "index": "auditidx", "total": "15",
 "per_bucket": [{"earliest": 100, "latest": 200, "count": "10"},
                {"earliest": 200, "latest": 300, "count": "5"}], "error": null}
EOF
    cat > "$t/after.json" <<'EOF'
{"ok": true, "method": "tstats", "index": "auditidx", "total": "15",
 "per_bucket": [{"earliest": 100, "latest": 200, "count": "10"},
                {"earliest": 200, "latest": 300, "count": "5"}], "error": null}
EOF
    python3 "$MOD" reconcile --before "$t/before.json" --after "$t/after.json" > "$t/r.json" || return 1
    python3 - "$t/r.json" <<'PYEOF' || return 1
import json, sys
r = json.load(open(sys.argv[1]))
assert r["ok"] and r["verdict"] == "pass" and r["delta"] == 0 and r["events_before"] == 15, r
PYEOF
    # mismatch exits 1 but still prints the honest record
    sed 's/"total": "15"/"total": "12"/; s/"count": "5"/"count": "2"/' "$t/after.json" > "$t/after_loss.json"
    if python3 "$MOD" reconcile --before "$t/before.json" --after "$t/after_loss.json" > "$t/r2.json"; then
        printf '  mismatch must exit 1\n' >&2; return 1
    fi
    python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["verdict"]=="mismatch" and r["delta"]==-3, r' "$t/r2.json" || return 1
    # empty ranges: honest 0 WITHOUT network (no Splunk on the harness box)
    python3 "$MOD" count --splunk-home "$FX" --index auditidx --ranges '[]' > "$t/c.json" || return 1
    python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["ok"] and r["total"]==0 and r["method"]=="tstats", r' "$t/c.json" || return 1
    # hostile ranges JSON / bad index: JSON error on stdout, exit 1, no traceback
    python3 "$MOD" count --splunk-home "$FX" --index auditidx --ranges 'not-json' > "$t/e1.json" && return 1
    python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["ok"] is False and r["error"], r' "$t/e1.json" || return 1
    python3 "$MOD" count --splunk-home "$FX" --index 'bad;index' --ranges '[]' > "$t/e2.json" && return 1
    python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["ok"] is False, r' "$t/e2.json" || return 1
    # legacy-dirs range builder is importable and fixture-correct (ec9 covers it);
    # here: --ranges-file flows through the same normalization
    printf '[{"earliest":"100","latest":"200"},{"earliest":100,"latest":200}]' > "$t/ranges.json"
    python3 "$MOD" count --splunk-home "$FX" --index auditidx --ranges-file "$t/ranges.json" --mgmt-uri https://127.0.0.1:1 --deadline-s 1 > "$t/e3.json" && return 1
    python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["ok"] is False and r["method"]=="unavailable" and r["total"] is None, r' "$t/e3.json" || return 1
    return 0
}
run_test "ec13. CLI: reconcile pass/mismatch exits, empty-zero, hostile input JSON, unreachable != 0" test_cli

# ---------------------------------------------------------------------------
test_no_mock_guard() {
    # standing rule: no mock-data fallback, no invented constants in shipped code
    if grep -nw 'MOCK' "$MOD" >/dev/null 2>&1; then
        printf '  MOCK token in br_eventcount.py\n' >&2; return 1
    fi
    # the peer-receipt label must be the honest constant, never a claim
    grep -q 'PEER_RECEIPT_LABEL = "not verifiable from this member"' "$MOD" || return 1
    # unavailable paths must never assign a numeric total: audit the failure helper
    python3 - <<'PYEOF'
import importlib.util, os
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
u = ec._unavailable("auditidx", "x", 0)
assert u["total"] is None and u["per_bucket"] == [] and u["ok"] is False
PYEOF
}
run_test "ec14. honesty guards: no MOCK, peer-receipt label, unavailable helper never numeric" test_no_mock_guard

# ---------------------------------------------------------------------------
# ec15: v3.0.6 read-seam fix - the EXPORT path (lab-proved). The old
# jobs+poll+results cycle returned [] on the auth-enforcing lab although rows
# existed; search() now POSTs /services/search/jobs/export with
# output_mode=json_rows and parses {fields,rows}/{fields,row}/flat shapes into
# the list-of-dicts contract. Hermetic: fake urlopen replays a MINIATURIZED
# capture of the real lab payload + hostile/auth/retry semantics.
# ---------------------------------------------------------------------------
test_export_seam() {
    python3 - <<'PYEOF'
import importlib.util, os, io, json, time
import urllib.request, urllib.error
spec = importlib.util.spec_from_file_location("ec", os.environ["MOD"])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
E = ec.CountError

# search() sleeps 2s between retries - neutralize for the hermetic run
_real_sleep = time.sleep
time.sleep = lambda s: None
try:
    # --- parser shapes: lab-capture shape first ({"fields":..,"rows":[[..]]})
    lab_line = json.dumps({"preview": False, "init_offset": 0, "messages": [],
                           "fields": ["index", "_raw"],
                           "rows": [["bucket_roller", '{"action":"run_end"}'],
                                    ["bucket_roller_snapshot", '{"action":"snapshot_bucket"}']]})
    assert ec._json_rows_to_dicts(json.loads(lab_line)) == [
        {"index": "bucket_roller", "_raw": '{"action":"run_end"}'},
        {"index": "bucket_roller_snapshot", "_raw": '{"action":"snapshot_bucket"}'}]
    # per-object row shape + flat passthrough + never-fabricated junk
    assert ec._json_rows_to_dicts(json.loads('{"fields":["count"],"row":["42"]}')) \
        == [{"count": "42"}]
    assert ec._json_rows_to_dicts(json.loads('{"count":"7"}')) == [{"count": "7"}]
    assert ec._json_rows_to_dicts(["not", "a", "dict"]) == []

    # --- transport contract via fake urlopen
    class FakeResp:
        def __init__(self, payload): self._p = payload
        def read(self): return self._p if isinstance(self._p, bytes) else self._p.encode()
        def __enter__(self): return self
        def __exit__(self, *a): return False

    calls, mode = [], {"queue": []}
    def fake_urlopen(req, timeout=None, context=None):
        calls.append(req)
        item = mode["queue"].pop(0)
        if isinstance(item, Exception):
            raise item
        return FakeResp(item)
    urllib.request.urlopen = fake_urlopen

    t = ec.RestTransport(mgmt_uri="https://127.0.0.1:8089", auth=None, deadline_s=5)

    # 1) export endpoint + json_rows + -30d default when the SPL has NO time
    mode["queue"] = [lab_line]
    rows = t.search("| dbinspect index=main")
    assert len(rows) == 2 and isinstance(rows[0], dict), rows
    req = calls[-1]
    assert req.get_full_url().endswith("/services/search/jobs/export"), req.get_full_url()
    assert req.get_method() == "POST"
    body = req.data.decode()
    assert "output_mode=json_rows" in body and "earliest_time=-30d" in body, body

    # 2) SPL governs: embedded earliest=/latest= or relative token -> NO param
    mode["queue"] = [lab_line]
    t.search("| tstats count where index=main earliest=100 latest=200")
    assert "earliest_time" not in calls[-1].data.decode()
    mode["queue"] = [lab_line]
    t.search("search index=x earliest=-24h")
    assert "earliest_time" not in calls[-1].data.decode()

    # 3) auth wall: 401 -> CountError verdict, FAIL FAST (no retry)
    calls.clear()
    mode["queue"] = [urllib.error.HTTPError(
        "https://127.0.0.1:8089", 401, "refused", {},
        io.BytesIO(b'{"messages":["auth required"]}'))]
    try:
        t.search("search index=main")
        raise SystemExit("401 must raise CountError")
    except E as e:
        assert "refused auth (HTTP 401)" in str(e), str(e)
    assert len(calls) == 1, "auth verdict must not retry"

    # 4) other HTTP: honest CountError, no retry
    calls.clear()
    mode["queue"] = [urllib.error.HTTPError(
        "https://127.0.0.1:8089", 500, "oops", {}, io.BytesIO(b"boom"))]
    try:
        t.search("search index=main")
        raise SystemExit("500 must raise CountError")
    except E as e:
        assert "HTTP 500" in str(e), str(e)
    assert len(calls) == 1

    # 5) transport hiccup: ONE retry, then success (restart window)
    calls.clear()
    mode["queue"] = [urllib.error.URLError("connection refused"), lab_line]
    rows = t.search("search index=main")
    assert len(rows) == 2 and len(calls) == 2, (len(rows), len(calls))

    # 6) unreachable twice: honest CountError after the single retry
    calls.clear()
    mode["queue"] = [urllib.error.URLError("a"), urllib.error.URLError("b")]
    try:
        t.search("search index=main")
        raise SystemExit("double failure must raise CountError")
    except E as e:
        assert "unreachable after retry" in str(e), str(e)
    assert len(calls) == 2

    # 7) garbage line: CountError (never fabricated rows), no retry
    calls.clear()
    mode["queue"] = ["{not json at all"]
    try:
        t.search("search index=main")
        raise SystemExit("garbage must raise CountError")
    except E as e:
        assert "non-JSON" in str(e), str(e)
    assert len(calls) == 1

    # 8) tstats consumer compatibility: field-name keys survive the zip
    mode["queue"] = [json.dumps({"fields": ["count"], "rows": [["719369293"]]})]
    rows = t.search("| tstats count where index=main earliest=1 latest=2")
    assert ec._to_epoch(rows[0]["count"], "x") == 719369293, rows
    print("export-seam parsing + contract OK")
finally:
    time.sleep = _real_sleep
PYEOF
}
run_test "ec15. read-seam export path: json_rows parsing (lab shape), SPL-governs/-30d, auth fail-fast, one retry, no fabrication" test_export_seam

# ---------------------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
    printf 'failed: %s\n' "${FAILED_TESTS[*]}"
    exit 1
fi
exit 0
