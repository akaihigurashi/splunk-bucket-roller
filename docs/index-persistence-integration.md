# Index-persistence — integration spec (v3.0.6 candidate)

**User requirement:** *"every information from the run, including audit logs,
bucket state etc has to be inside of the two indexes"* — because a **cluster
bundle overwrite wipes app-local state** (`etc/apps/bucket_roller/log/` +
`state/`). Runs must survive in Splunk indexes, not app files.

**Two indexes:**

| index | sourcetype | content | written by |
|---|---|---|---|
| `bucket_roller` | `bucket_roller:cli` | FULL audit/event stream (every `log()` line: run_start, guid_append renames, event_count PRE/POST, run_end, refusals…) | **CLI already** (`log()`→`ingest_log_event`→oneshot/HEC) |
| `bucket_roller_snapshot` | `bucket_roller:bucket` | per-bucket state inventory: name/guid/state/size/eventCount/earliest/latest/migrated/subdir/run_id | **br_api `publish_snapshot`** (on-demand, this unit) **+ CLI run-time emission (A, proposed below)** |

Both indexes are already provisioned by `bucket_roller_setup -action
create_indexes` (`bin/bucket_roller_setup:55` `idx_list=(bucket_roller
bucket_roller_snapshot)`).

---

## 1. What THIS unit changed (applied on branch `idxread`, my files only)

* **`bucket_roller/bin/br_api.py`** (I own this file):
  * Constants `AUDIT_INDEX`/`SNAPSHOT_INDEX`/`*_SOURCETYPE`/`AUDIT_SPL`/
    `SNAPSHOT_SPL`/`INDEX_READ_TTL`/`INDEX_READ_ENABLED`/`INDEX_MGMT_URI`
    (`br_api.py:99–131`).
  * `_idx_transport(session_key)` (`:370`) — reuses `br_eventcount.RestTransport`
    with the **operator session key** (the v3.0.4 count-action auth, live-proven).
  * `_rows_to_lines` (`:405`) — index rows → `lp.parse_lines`-shaped events
    (ascending), so `lp.group_runs/audit_tail/audit_stats/event_audit_tail` work
    **unchanged** → payload keys stay drop-in.
  * `_audit_lines_with_source` (`:422`) — `bucket_roller` index primary; local
    log = **labeled** fallback (`read_source="local-cache"`) when unreachable.
  * `_dedup_snapshot` (`:485`) / `_bucket_state_with_source` (`:500`) —
    `bucket_roller_snapshot` index primary (newest per `(index,bucket)`);
    filesystem detail = labeled fallback.
  * `_fs_bucket_detail` (`:518`) — per-bucket FS inventory (fallback + publish).
  * `publish_snapshot(session_key, run_id, user)` (`:567`) — delivers the current
    inventory into `bucket_roller_snapshot` via the operator session (oneshot
    input REST), best-effort dbinspect enrichment of event_count/state.
  * `build_payload(session_key=None)` (`:633`) — index-backed runs/audit/
    audit_stats/event_audit + `bucket_state`; **additive** keys `bucket_state`,
    `read_source`, `sources`. Existing keys/shapes UNCHANGED.
  * `handle_GET` (`:674`) passes `self.sessionKey`; POST `publish_snapshot`
    action (`:769`, any authenticated session, non-destructive).
  * Index read is gated on `session_key or INDEX_MGMT_URI` so a no-session call
    (existing harness tests) stays local/hermetic — the real handler always has
    an operator session (restmap `requireAuthentication=true`).
* **`webapp/js/screens/{history,audit,overview}.js`** (+ mirrored
  `bucket_roller/appserver/static/webapp/js/screens/`): INDEX vs LOCAL CACHE
  **source badges**; audit screen gains a **Bucket state** panel rendering
  `bucket_state`. overview/history render runs from the index-backed payload.
* **`tests/test-index-persist.sh`** + **`tests/fixtures/stub-splunkd-index.py`**
  (auth-enforcing stub splunkd, two-index store) +
  **`tests/fixtures/stub-splunk-oneshot.py`** (CLI oneshot forwarder). 8 tests.
* **`tests/run-tests.sh`**: test **68** wraps the standalone suite.

**Payload contract (drop-in):** existing keys `generated, version, log{state,
lines}, indexes, buckets, runs, audit, audit_stats, event_audit, guard{mode,
detail}, host{disk,splunk_home}` are byte-for-byte compatible. Additive only:
`bucket_state[]`, `read_source` (`index|local-cache`), `sources{audit_stream,
runs, event_audit, bucket_state}`.

---

## 2. UNAPPLIED bin/ proposal (Agent A owns bin/* — NOT edited here)

The audit stream already lands in `bucket_roller` (no change needed). The
**snapshot write side at run time** is the missing piece for automatic
population (this unit's `publish_snapshot` covers on-demand). Proposed:

### 2a. CLI emits per-bucket snapshot events — `bin/bucket-roller`

Anchor: `append_guid_to_buckets()` (`:994`), per-bucket rename log
(`:1018` `log INFO guid_append "renamed ${bucket_name} -> ${bucket_name}_${guid}"`),
`SPLUNK_DB` set (`:1403`), `build_hec_json()` (`:379`), `hec_extra` (`:363`),
run_end (`:2629`). Add a helper that, for each selected index, enumerates
`$SPLUNK_DB/<idx>/{db,colddb}` bucket dirs and emits one `bucket_roller:bucket`
event per bucket into `bucket_roller_snapshot` (PRE before stop, POST after
start), tagged with `run_id`. Reuse the existing ingestion path
(`ingest_log_event`/oneshot/HEC) with a snapshot-specific builder:

```bash
# emit_bucket_snapshot INDEX PHASE  (PHASE=pre|post; read-only enumeration)
emit_bucket_snapshot() {
    local idx="$1" phase="$2" b name sub guid migrated size e l
    for sub in db colddb; do
        for b in "$SPLUNK_DB/$idx/$sub"/*; do
            [[ -d "$b" ]] || continue
            name="$(basename "$b")"
            is_legacy_bucket "$name" && migrated=false || migrated=true
            # event{} keys: index,bucket,guid,state,size_bytes,event_count,
            # earliest,latest,migrated,subdir,run_id,phase,requested_via
            # deliver via the snapshot index (sourcetype bucket_roller:bucket)
            ...
        done
    done
}
```

Call sites: PRE alongside the event-count PRE snapshot (`:2458` area, before
`stop_splunk`); POST after `start_splunk` + drains, before run_end (`:2629`).
Delivery must target `index=bucket_roller_snapshot sourcetype=bucket_roller:bucket`
(the existing `HEC_INDEX`/oneshot default is `bucket_roller` — the snapshot
emitter overrides index/sourcetype per event). Spool-on-failure semantics
identical to the audit stream (no silent drop).

### 2b. Worker state/done — `bin/bucket-roller-worker`

The worker already carries `event_audit` in `state/done/<job>.state.json`
(v3.0.4). Optionally add a `bucket_state_delivered` count for provenance. No
change required for the read side (br_api reads the index, not the state file).

### 2c. Version / releases / CHANGELOG / nav (A's)

Bump to 3.0.6 in lockstep (app.conf, SCRIPT_VERSION, BR_VERSION, nav pills,
index.html asset refs), regenerate `releases/` trees (this unit did NOT touch
releases/), CHANGELOG entry. The webapp mirror
(`appserver/static/webapp/`) is synced by this unit for the three edited
screens; A's `tools/sync-webapp.sh` + release packaging picks them up.

---

## 3. Read-side semantics (honest labels)

* **Index primary, local fallback labeled.** `read_source`/`sources` tell the UI
  exactly which source served each section. `local-cache` is shown as a warning
  badge, never silently passed off as index data.
* **Wipe survival:** deleting app `log/`+`state/` does not touch the indexes →
  audit/runs/event_audit/bucket_state still render (test ip4).
* **unavailable != 0:** an unreachable index with no local cache yields honest
  empty (`log.state="missing"`, `runs=[]`), never fabricated numbers (ip5).
* **String coercion at the boundary:** snapshot numbers/bools and audit rows are
  coerced; hostile/junk rows skipped, never invented (ip8).
* **buckets/indexes aggregates** stay the live FS scan (`var/lib/splunk` is index
  data, NOT app state, so it also survives an app-dir overwrite); the per-bucket
  `bucket_state` detail is the index-backed inventory.

---

## 4. Gates (this unit)

* `python3 -m py_compile bucket_roller/bin/br_api.py` — OK.
* `node --check webapp/js/screens/{history,audit,overview}.js` — OK.
* `bash tests/test-index-persist.sh` — **8/8**.
* `bash tests/run-tests.sh` — **69 passed, 0 failed** (incl. test 50 mirror sync,
  51/52/55 br_api, 66 auth-wall, 67 hygiene, 68 index-persistence).

---

## 5. Merge notes for A

1. This branch edits ONLY `br_api.py`, the three screens (+mirror), and `tests/`.
   No `bin/bucket-roller`/worker/setup, no app.conf/releases/tools/index.html/
   version.js edits — clean merge into A's tree.
2. Apply §2a (CLI snapshot emission) to populate `bucket_roller_snapshot` at run
   time; until then `publish_snapshot` (web action) populates it on demand.
3. Bump version + regenerate releases (§2c).
4. Re-run `tests/run-tests.sh` (test 68 is the index-persistence gate).
