# Event-count audit — integration spec (v3.0.4 candidate)

**Status:** PROPOSAL ONLY. Nothing here is applied. This unit (`eventcount-audit`
branch) ships NEW files only:

* `bucket_roller/bin/br_eventcount.py` — the counting module (fixed contract).
* `tests/test-eventcount.sh` — standalone fixture harness (14 tests, green).
* `docs/eventcount-integration.md` — this spec.

Integration (v3.0.4) wires them in AFTER v3.0.3 ships, and owns the version
bump / app.conf / nav / CHANGELOG / run-tests.sh edits this unit must not touch.

**Base commit of this worktree:** `b5a317a` (v3.0.3). Line anchors below are
against that tree; the main tree is moving, so each anchor also names the
function + a distinctive code string to re-locate it after a rebase.

---

## 1. The requirement + the contract

User (verbatim): *"for auditing a requirement is to have a count of the event
pre migration (legacy buckets) and after migration (prove all legacy events
are clustered)"*.

The caller runs `count_events()` **PRE** and **POST** with the **SAME** bucket
time-ranges; `reconcile()` turns the two results into the per-index audit
record `{events_before, events_after, delta, verdict}`.

```
count_events(splunk_home, index, ranges, auth=None, method="tstats",
             transport=None, mgmt_uri=None, deadline_s=60) -> dict
```

* **input** `splunk_home` (str), `index` (str), `ranges`
  `[{"earliest": <epoch>, "latest": <epoch>}, ...]`, `auth` means
  (`None` | `{"session_key": ...}` | `{"username":..., "password":...}`).
* **output** (exact keys):

```json
{"ok": true, "method": "dbinspect", "index": "os", "total": 344606655,
 "per_bucket": [{"earliest": 1375048138, "latest": 1636689087, "count": 216}],
 "error": null, "elapsed_ms": 543}
```

`elapsed_ms` is additive. **`unavailable != 0`**: any failure →
`ok=false, method="unavailable", total=null, error="<reason>"`. A
transport/validation failure gives `per_bucket=[]`; a per-bucket data error
keeps the good buckets and sets the failed one's `count=null`. Counts are NEVER
fabricated. Empty range list → `ok=true, total=0` (a real zero, decided before
any network/ssl).

Bucket dir convention (LIVE-verified 9.2.1): `db_<latest>_<earliest>_<localid>[_<guid>]`
— **latest FIRST**. `os/db/db_1636689087_1375048138_2` = latest 1636689087,
earliest 1375048138. `legacy_ranges()` / `_range_of_dir()` map min/max so field
order is handled; `normalize_ranges()` rejects `earliest > latest` (a reversed
pair is a caller bug, surfaced not silently swapped).

---

## 2. Proven methods + live timing evidence

Lab: **akasplunk 9.2.1** (Free), index `os`, **53 bucket dirs / 51 unique
ranges**, 344,606,655 events. Probes 2026-12-11, read-only. Transcripts:
`/tmp/opencode/ec-probe1.out`, `ec-probe2.out`, `ec-probe3.out`, `ec-final.sh`.

| method | jobs | wall time | per-bucket | exactness |
|---|---|---|---|---|
| **`dbinspect`** (RECOMMENDED) | **1** | **524–543 ms** for all 53 | `eventCount` field | `sum == totalEventCount` **EXACT** (344,606,655 == 344,606,655) |
| `tstats` per range | 53 | 66.3 s total; **min 522 / median 959 / max 6997 ms** each | `count` (string) | searchable semantics; **overlap double-counts** (sum 719,369,293 vs 344,606,655 physical) |
| index `totalEventCount` | 1 GET | ~50 ms | index-level | sanity cross-check only |

**Findings that drive the design:**

1. **`dbinspect` HAS `eventCount` on 9.2.1** (NOT `numEvents`). Live fields:
   `bucketId, startEpoch, endEpoch, eventCount, guId, path, state, rawSize,
   sizeOnDiskMB, hostCount, sourceCount, sourceTypeCount, modTime, tsidxState,
   splunk_server, id, index`. One job covers the whole index → fast + exact.
   **Use `method="dbinspect"` for the audit.**
2. **`tstats` overlap caveat:** ranges are evaluated against the WHOLE index,
   so overlapping bucket ranges (os has 28/51 overlapping) double-count shared
   events. Fine for the PRE/POST **delta** (identical ranges both sides) but
   `total` is a sum-over-ranges, not the index count. `dbinspect` counts
   physical per-bucket events → no inflation.
3. **`latest` is EXCLUSIVE; zero-width ranges:** degenerate `db_X_X_<id>`
   buckets hold events AT epoch X (`dbinspect eventCount` 1/12), but
   `tstats earliest=X latest=X` = empty `[X,X)` → 0 (live: `[X,X+1)` → 1/96).
   `dbinspect` is exact here too. Delta audit unaffected (same ranges both sides).
4. **`dbinspect.guId` is the INSTANCE guid even for legacy buckets** (live:
   `C16FD67A-…` on un-suffixed dirs) → it is **NOT rename proof**. The honest
   server-side rename signal is the **`path` basename** carrying the GUID suffix
   (`cluster_ready()` uses that, not `guId`).

---

## 3. Auth-path verdict (all live-proved, no stored creds)

| path | means | verdict | evidence |
|---|---|---|---|
| **CLI / worker** | `auth=None` → local mgmt REST `127.0.0.1:8089`, no auth for local requests | **PROVEN** | re-probed unauth search jobs OK; same pattern as CLI `test_mode_indexed_count` (v2.6.0) |
| **br_api handler** | `auth={"session_key": self.sessionKey}` → `Authorization: Splunk <key>` | **PROVEN** | admin sessionKey (len 102, carries `^`/`_`) → dbinspect count OK, **427–436 ms**. `self.sessionKey` already used by `br_api._roles()` (v3.0.0, lab-proved current-context) |
| explicit basic | `auth={"username","password"}` | **PROVEN** | admin basic → count OK (escape hatch; never persisted) |
| browser fallback | same-origin `/en-US/splunkd/__raw/services/search/jobs` + session cookie + `X-Splunk-Form-Key` | **PROVEN** | admin web login 200 → `__raw` job → count 344,606,655. Only needed if server-side auth unavailable |
| bad key | invalid session key | **honest** | HTTP 401 → `method="unavailable"`, never a number |

**Server-side auth IS possible** → the CLI path honestly reports real counts;
`method="unavailable"` is reserved for genuine failure, not used as a dodge.

### 3a. CRITICAL invocation finding — ssl / `splunk cmd python3`

Splunk's bundled **python3.7 cannot `import ssl`** when launched bare
(`ImportError: libssl.so.1.0.0`); it needs Splunk's openssl lib path. Live-proved:

* **bare `$SPLUNK_HOME/bin/python3`** → module imports, **pure paths work**
  (`reconcile`, `legacy_ranges`, `bucket_evidence`, empty-count). REST count →
  honest `unavailable` with guidance *"run the REST path via 'splunk cmd python3'"*.
* **`$SPLUNK_HOME/bin/splunk cmd python3`** → ssl loads (OpenSSL 1.0.2zj-fips),
  REST count OK. **This is the invocation integration MUST use for counting.**

The module keeps `import ssl` LAZY (inside `RestTransport.__init__`, converted
to a `CountError` with that guidance) so `import br_eventcount` and all pure
paths work under any interpreter. `urllib.request` treats ssl as optional at
import, so the module loads even on bare py3.7.

**Free-mode note (lab only):** lab is Splunk Free → only `admin` can log in
(`auth/login` as `akai` → 401 "Only 'admin' user is supported in free mode");
basic auth as `akai` maps to admin context. Production Enterprise has the real
`akai`/operator accounts. The module is auth-agnostic; integration passes the
operator's session key (br_api) or nothing (on-instance CLI).

---

## 4. CLI wiring — `bucket_roller/bin/bucket-roller`

The CLI is bash with **no system-python dependency** (by design, line ~742).
Splunk's bundled python is always present, so invoke the module via
`$SPLUNK_BIN cmd python3` (proven §3a). `$SPLUNK_BIN` is set in
`resolve_options()` at **line 1264** (`SPLUNK_BIN="${SPLUNK_HOME}/bin/splunk"`).

### 4a. New helper (place near `run_splunk`, line 575–587)

```bash
# eventcount_run METHOD INDEX RANGES_ARG OUT_FILE  (RANGES_ARG: --legacy-dirs
# for PRE, or "--ranges-file <f>" for POST). READ-ONLY counting via the bundled
# interpreter under `splunk cmd` (ssl lib env). Best-effort: a failure writes an
# honest unavailable JSON and NEVER aborts the migration (audit is additive).
eventcount_run() {
    local method="$1" idx="$2" ranges_arg="$3" out="$4"
    local mod="$APP_ROOT/bin/br_eventcount.py"
    [[ -f "$mod" ]] || { printf '{"ok":false,"method":"unavailable","index":"%s","total":null,"per_bucket":[],"error":"br_eventcount.py missing"}\n' "$idx" > "$out"; return 0; }
    # shellcheck disable=SC2086
    "$SPLUNK_BIN" cmd python3 "$mod" count --splunk-home "$SPLUNK_HOME" \
        --index "$idx" --method "$method" $ranges_arg > "$out" 2>/dev/null \
        || printf '{"ok":false,"method":"unavailable","index":"%s","total":null,"per_bucket":[],"error":"count invocation failed"}\n' "$idx" > "$out"
}
```

### 4b. PRE count — after phase-1 legacy count, BEFORE `stop_splunk`

Anchor: **line 2242** `log INFO legacy_count "per-index legacy counts: …"`
(function `main`, just before **line 2245** `stop_splunk`). Counting is
read-only and Splunk is still up → valid PRE snapshot. Skip on dry-run/test-mode
(no real migration). Proposed insert after 2242:

```bash
    # v3.0.4 event-count audit PRE snapshot (read-only; Splunk still up).
    # Ranges come from the legacy dirs NOW; POST reuses the SAME saved ranges.
    declare -A EC_PRE_FILE=() EC_RANGES_FILE=()
    if [[ $DRY_RUN -eq 0 && $TEST_MODE -eq 0 ]]; then
        local ec_dir="$APP_ROOT/state/runs"; mkdir -p "$ec_dir" 2>/dev/null || true
        for idx in "${SELECTED_INDEXES[@]}"; do
            local pre="$ec_dir/${RUN_ID}.${idx}.pre.json"
            eventcount_run dbinspect "$idx" --legacy-dirs "$pre"
            EC_PRE_FILE["$idx"]="$pre"
            # carry the PRE ranges forward verbatim (POST must use IDENTICAL ranges)
            local rf="$ec_dir/${RUN_ID}.${idx}.ranges.json"
            "$SPLUNK_BIN" cmd python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); json.dump([{"earliest":b["earliest"],"latest":b["latest"]} for b in p.get("per_bucket",[])], open(sys.argv[2],"w"))' "$pre" "$rf" 2>/dev/null || true
            EC_RANGES_FILE["$idx"]="$rf"
        done
    fi
```

### 4c. POST count + reconcile + evidence — after `start_splunk` + drains, BEFORE `run_end`

Anchor: after **line 2288** `oneshot_spool_drain`, before **line 2290**
`print_monitor_cmd` / the `run_end` block at **2318–2324**. Splunk is back up
(`start_splunk` line 2280) → POST snapshot valid. Proposed insert:

```bash
    # v3.0.4 event-count audit POST + reconciliation (read-only).
    local ec_verdict="unavailable" ec_before="" ec_after="" ec_delta=""
    if [[ $DRY_RUN -eq 0 && $TEST_MODE -eq 0 ]]; then
        local ec_dir="$APP_ROOT/state/runs"
        for idx in "${SELECTED_INDEXES[@]}"; do
            local post="$ec_dir/${RUN_ID}.${idx}.post.json"
            local rf="${EC_RANGES_FILE[$idx]:-}"
            [[ -n "$rf" && -f "$rf" ]] && eventcount_run dbinspect "$idx" "--ranges-file $rf" "$post" \
                || eventcount_run dbinspect "$idx" --legacy-dirs "$post"
            local audit="$ec_dir/${RUN_ID}.${idx}.eventcount.json"
            "$SPLUNK_BIN" cmd python3 "$APP_ROOT/bin/br_eventcount.py" reconcile \
                --before "${EC_PRE_FILE[$idx]}" --after "$post" > "$audit" 2>/dev/null || true
            # one clean emit of the four audit fields, then read them
            local vb va vd vv
            read -r vb va vd vv <<< "$("$SPLUNK_BIN" cmd python3 -c 'import json,sys
r=json.load(open(sys.argv[1]))
f=lambda x: "null" if x is None else x
print(f(r.get("events_before")), f(r.get("events_after")), f(r.get("delta")), r.get("verdict","unavailable"))' "$audit" 2>/dev/null || echo 'null null null unavailable')"
            log INFO event_count "index=${idx} events_before=${vb} events_after=${va} delta=${vd} verdict=${vv}" "$idx"
            hec_extra events_before "$vb"; hec_extra events_after "$va"; hec_extra event_delta "$vd"; hec_extra event_verdict "$vv"
        done
    fi
```

> The invariant: **per-index `event_count` log line + additive HEC keys**, and
> a per-run audit JSON at `state/runs/<run_id>.<index>.eventcount.json`. All
> four fields are `null`-safe (unavailable renders `null`, never 0). The
> `event_count` action token is new; `lp.audit_tail`/`audit_stats` ignore
> unknown actions gracefully, and §6b adds the dedicated parser.

### 4d. `run_end` additive keys

Anchor: **lines 2318–2324** (`hec_extra legacy_counted/renamed/skipped` then
`log INFO run_end "migration complete; …"`). Add an aggregate additive key so
the overview/rex stay backward compatible (the message keeps every existing
token). Proposed: after line 2321 `hec_extra skipped …`, add
`hec_extra event_audit_verdict "<pass|mismatch|unavailable>"` (worst per-index
verdict) and append `; event_audit=<verdict>` to the run_end message ONLY as a
new trailing token (overview.xml rex splits on `total_legacy_buckets=`,
run_history on `outcome=` — both unaffected by a trailing addition).

---

## 5. Worker wiring — `bucket_roller/bin/bucket-roller-worker`

The worker invokes the CLI (**line 662** `"${CLI_CMD[@]}" "${cli_args[@]}"`) and
writes the terminal state JSON. Enrich `state/done/<job>.state.json` with the
audit so the queue path carries the same record as the CLI path.

### 5a. `write_state` — add audit fields

Anchor: **lines 381–400**, the `printf '{"job_id":…,"message":"%s"}\n'` at
**392**. Add `events_before/events_after/delta/event_verdict` (per-index array
or aggregate). Proposed shape (additive keys, old consumers unaffected):

```json
{"job_id":"…","status":"done","started_at":…,"finished_at":…,"exit_code":0,
 "indexes":["os"],"requested_via":"app","message":"migration completed successfully",
 "event_audit":{"verdict":"pass","events_before":344606655,"events_after":344606655,"delta":0,
                "per_index":[{"index":"os","events_before":…,"events_after":…,"delta":0,"verdict":"pass"}]}}
```

### 5b. `finalize_job` / `process_job` — read the CLI audit record

Anchor: `finalize_job` **782–794** (calls `write_state` at **792**);
`process_job` success **700–705**, fail **708–717**. The CLI writes
`state/runs/<run_id>.<index>.eventcount.json`; the worker knows `job_id`
(`JOB_ID_CUR`, line 442) and passes `--job-id` to the CLI (line 658). Propose:
the CLI ALSO keys a copy by job_id when `--job-id` is set
(`state/runs/<job_id>.eventcount.json`, aggregate), and `finalize_job` reads it
(best-effort; absent → `event_audit.verdict="unavailable"`, never a fabricated
0) and passes it into `write_state`. Keep `blank_hec_token` (769) ordering.

---

## 6. br_api wiring — `bucket_roller/bin/br_api.py`

### 6a. GET payload — surface the audit records

Anchor: `build_payload()` **321–342** (returns `runs`, `audit`, `audit_stats`,
`indexes`, `buckets`, `guard`, `host`). Add an `event_audit` key read from
`state/runs/*.eventcount.json` (newest per index/run) and/or parsed from the
`event_count` log lines. Proposed addition to the returned dict:

```python
        "event_audit": lp.event_audit_tail(lines, _runs_dir()),  # new pure parser
```

`_runs_dir()` = `os.path.join(APP_ROOT, "state", "runs")`. Reads are
best-effort; missing dir → `[]` (honest empty, not mock).

### 6b. New pure parser in `br_logparse.py`

Anchor: `br_logparse.py` `RUN_END_RE` **line 25**, `group_runs` **95**,
`_close` **157–175**, `audit_tail` **184**. Add:

* `EVENT_COUNT_RE = re.compile(r"index=(\S+) events_before=(\S+) events_after=(\S+) delta=(\S+) verdict=(\w+)")`
* `event_audit_tail(lines, n=40)` → newest-first per-index records, **coercing
  string numbers** (`int()` with try/except → `None`, never 0) — the codebase's
  string-payload rule. `null`/`None` tokens → `None`.
* Optionally enrich `group_runs`/`_close` to attach the run's aggregate
  `event_verdict` from the `run_end` additive key (§4d) so history rows carry it.

### 6c. Optional POST read action `count` (on-demand audit from the UI)

Anchor: `READ_ACTIONS` **line 53**, `handle_POST` **384**, `_roles` **359–382**
(`self.sessionKey`), `_run` **229**. Add `"count"` to `READ_ACTIONS` (any
authenticated session; read-only). Handler runs the module **in-process** with
the operator's session key (no subprocess, no stored creds):

```python
            elif action == "count":
                import br_eventcount as ec
                idx = body.get("index"); ranges = body.get("ranges")
                method = body.get("method", "dbinspect")
                res = ec.count_events(_splunk_home(), idx, ranges,
                                      auth={"session_key": self.sessionKey},
                                      method=method)
                self._reply(200 if res["ok"] else 500, res)
```

`self.sessionKey` is the dispatcher-provided operator session (same key
`_roles()` already uses). Validate `idx`/`ranges` at the boundary (the module
already does; br_api should also reject non-list ranges / bad index before
calling, parity with `validate_queue_indexes`). **No destructive gate** — this
is read-only. If `self.sessionKey` is unavailable, fall back to `auth=None`
(on-instance local REST) or return the module's honest `unavailable`.

---

## 7. Webapp wiring — run-history detail + audit screen

### 7a. `webapp/js/screens/history.js` — per-index before/after/delta + verdict chip

Anchor: `render` **15–26** (runs table header **line 23**), `init` **27–45**
(row build **32–34**), `map` **48–71** (row tuple **66**). Add an expandable
run-detail row (or extra columns) showing the audit. Proposed: extend the row
tuple in `map` (line 66) with `r.event_audit` and render a verdict chip +
before/after/delta. The chip vocabulary mirrors the existing `ok|warn|err`
chips (line 34): `pass`→ok, `mismatch`→err, `unavailable`→warn (honest, never
green-by-default). Example detail cell:

```js
// in init(), after the status chip cell:
var ea = r[7]; // event_audit aggregate carried from the payload
var chip = ea ? (ea.verdict === "pass" ? "ok" : ea.verdict === "mismatch" ? "err" : "warn") : "warn";
var txt = ea && ea.delta != null
  ? (ea.events_before + " → " + ea.events_after + " (Δ " + ea.delta + ")")
  : "count unavailable";
// append <td><span class="chip '+chip+'">'+esc(verdict)+'</span> '+esc(txt)+'</td>
```

All values through `window.BR.esc()` (XSS rule, parity with existing cells).
`delta == null` renders "count unavailable", NEVER 0. Add the matching `<th>`
in the header (line 23). Coerce numbers in `map` (`Number(x)` — the data.js
`sums()` string-coercion rule, line 84–95).

### 7b. `webapp/js/screens/audit.js` — event_count lines in the stream

Anchor: `map` **100–119** (`pool: d.audit`), `render` **15–36**, console
`makeLine` **49–56**. The `event_count` log lines already flow through
`lp.audit_tail` → `d.audit` → the console (no new fetch). Optionally add an
"Event audit" stats panel (per-index verdict counts) sourced from the new
`d.event_audit` payload key (§6a). Chip mapping: `verdict=pass`→ok,
`mismatch`→err, `unavailable`→warn. The existing `audit_tail` chip heuristic
(`complete|verified|accepted|passed`→ok, line 198) should treat
`verdict=mismatch` as err — propose the parser emit an explicit level so the
console colors it correctly.

### 7c. `webapp/js/data.js`

Anchor: `api` **21–35**, `sums` **84–95**. No endpoint change (same GET). If
the optional POST `count` action (§6c) is wired, reuse `post("count", {index,
ranges, method})` (line 57) — same CSRF/session rules already implemented.
Coerce any audit numbers with `Number()` (the standing string-payload rule).

> Mirror rule: `webapp/` and `bucket_roller/appserver/static/webapp/` must stay
> in sync (harness test 50). Integration edits BOTH trees; this unit edits
> neither (spec only).

---

## 8. Cluster-proof semantics (honest labels — audit artifact)

`cluster_ready(splunk_home, index, ranges, after=None, …)` combines:

* **filesystem**: GUID-suffixed dir per range, legacy dirs gone (`bucket_evidence`).
* **registration**: `dbinspect` row per range (`bucketId`), and the **`path`
  basename** carries the GUID suffix (`guid_registered`) — NOT the `guId` field
  (§2.4: that's the instance guid even for legacy).
* **searchability**: the POST count determined a count (`count>0` answers
  queries; `count==0` + registered = empty-but-registered).

Per-bucket verdict: `replication_ready | not_migrated | missing | unverified`.
This is **REPLICATION-READY proof**. **Peer receipt is ALWAYS labelled
`"not verifiable from this member"`** — proving actual peer receipt needs
cluster-manager API access this member does not have. The module never claims
peer receipt. Live pre-migration os correctly reports `not_migrated`,
`registered=True`, `guid_registered=False`, peer label intact.

---

## 9. Harness wiring into `tests/run-tests.sh` (integration does this)

`tests/test-eventcount.sh` is standalone (own pass/fail counters, exit 0 on
all-pass, hermetic — no Splunk/network). Integration adds ONE wrapper test
(after test 63, line ~4039) — do NOT inline the 14 sub-tests:

```bash
test_eventcount_v304() {
    bash "$REPO_ROOT/tests/test-eventcount.sh"
}
run_test "64. v3.0.4 event-count audit: coercion, tstats/dbinspect fixtures, reconcile delta-0, cluster-proof honesty, ssl-free pure paths" test_eventcount_v304
```

`run_test` runs it in a subshell with stdout suppressed; non-zero exit → FAIL.
The standalone script prints its own 14 PASS lines when run directly
(`bash tests/test-eventcount.sh`). Also add `br_eventcount.py` to the
`py_compile` gate in test 51 (line 2829) and the releases/variant trees
(tests 54/58) so the new bin file ships in classic + webapp variants.

---

## 10. Semantics caveats integration must preserve

* **unavailable != 0** everywhere (CLI log, worker state, payload, UI). A failed
  count renders "unavailable"/`null`, never a green 0.
* **SAME ranges PRE/POST.** POST reuses the saved PRE ranges (§4b/4c); after
  rename the dirs are GUID-suffixed so `--legacy-dirs` would find nothing POST.
  `reconcile()` returns `ranges_differ` (ok=false) if the sets diverge.
* **dbinspect primary** (exact, 1 job, no overlap inflation). tstats is the
  searchable-semantics alternative; its `total` is sum-over-ranges (overlap
  caveat §2.2) — label it if used.
* **hot buckets / newer data** live outside the legacy ranges; the index
  `totalEventCount` cross-check note explains a below-total sum (§2, `cross_check`).
* **counting is read-only and best-effort** — it must NEVER abort or fail a
  migration (additive audit, same invariant as HEC/oneshot ingestion).
* **invoke REST via `splunk cmd python3`** (§3a); bare py3.7 only for pure paths.

---

## 11. Live evidence appendix (reproduce)

```
ssh mgmt.akai → ssh akai@172.20.20.90           # lab jump (read-only)
# dbinspect 1 job, exact:
splunk cmd python3 br_eventcount.py count --splunk-home /opt/splunk \
    --index os --legacy-dirs --method dbinspect
#   -> ok=true total=344606655 elapsed_ms≈543 (53 buckets)
# tstats per-range timing: 53 jobs 66.3 s; min 522 / median 959 / max 6997 ms
# cross-check: totalEventCount 344606655 == dbinspect sum (exact)
# reconcile PRE/POST same ranges: verdict=pass delta=0
# session-key auth: admin sessionKey -> count ok, 427 ms
# bare py3.7 REST: honest unavailable ("run via splunk cmd python3")
```

Probe scripts + transcripts: `/tmp/opencode/ec-probe1.sh|.out`,
`ec-probe2.sh|.out`, `ec-probe3.sh|.out`, `ec-smoke.sh`, `ec-final.sh`.
