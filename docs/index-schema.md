# Index schema reference — `bucket_roller` + `bucket_roller_snapshot`

**Scope:** the two Splunk indexes the app reads and writes, as of **v3.0.6
(index persistence)**. Since v3.0.6 the indexes — not the app folder — are the
**durable system of record** for the audit trail, per-bucket state, and run
history: app-local `conf/ log/ state/` are ephemeral (a bundle push or app
reinstall overwrites them), while the indexes are cluster-replicated and
survive. Why, and what survives exactly: [cluster-durability.md](cluster-durability.md).

Both indexes are **created by the operator, cluster-wide** — the app ships no
index definitions and no retention guess (Setup view → *Create bucket_roller +
bucket_roller_snapshot indexes*, or `| brsetup -action create_indexes`; on an
indexer cluster use your cluster process so the definition reaches all peers).
Retention is operator policy — see [cluster-durability.md](cluster-durability.md).

| Index | Role | Written by |
|---|---|---|
| `bucket_roller` | **Full audit / event stream** — every log event of every CLI/worker run, plus worker job events | CLI + worker ingestion: on-instance `splunk add oneshot` (default) or HEC (optional) |
| `bucket_roller_snapshot` | **Per-bucket state inventory** (v3.0.6) + replication-trend aggregates | migration runs (per-bucket inventory) and the shipped scheduled search `bucket_roller_replication_snapshot` (trend rows, every 10 min) |

---

## 1. `bucket_roller` — full audit / event stream

- **sourcetype:** `bucket_roller:cli` · **source:** `bucket-roller`
- One JSON object per event. Envelope (HEC metadata; the oneshot default
  delivers the same payload):

```json
{"time": 1733800000, "host": "indexer-01", "index": "bucket_roller",
 "source": "bucket-roller", "sourcetype": "bucket_roller:cli",
 "event": { "run_id": "...", "level": "INFO", "action": "guid_append",
            "index": "main", "bucket": "db_...", "guid": "...",
            "message": "..." }}
```

- The envelope `time` (epoch) becomes the indexed `_time`. The console/file
  log line carries the human-readable timestamp `[YYYY-MM-DD HH:MM:SS]`
  (`ts`); the file log (`<app>/log/bucket_roller.log`) is the local source of
  truth, the index is the durable searchable copy.
- **Extraction:** the payload is a nested `event` object. Bare `| spath` does
  **not** flatten it on 9.2.x (live-reproduced 2026-12-10) — always extract
  explicit keys: `| spath output=<field> path=event{}.<key>` (the idiom every
  shipped view uses). No index-time props/transforms are required.
- **Schema policy: additive only.** Keys are never renamed or removed; older
  events simply lack newer keys and searches degrade honestly.

### Core fields (every event)

| Field | Meaning |
|---|---|
| `ts` / `_time` | Event timestamp. File-log lines: `[ts]` local time; ingested events: envelope `time` (epoch) → `_time`. |
| `level` | `INFO` \| `WARN` \| `ERROR` \| `DEBUG` |
| `action` | Event type token — vocabulary below |
| `run_id` | One id per CLI run (`uuidgen`, or timestamp/pid/random fallback). Correlates **all** events of a run; printed at start. |
| `index` | Target index name (empty on run-level events) |
| `bucket` | Bucket directory name (empty where not applicable) |
| `guid` | Instance GUID from `etc/instance.cfg` (empty where not applicable) |
| `message` | Human-readable text. Some messages carry stable `key=value` tokens the views `rex` (e.g. `total_legacy_buckets=`, `outcome=`) — these tokens are kept forever for backward compatibility. |

### Rename evidence (`action=guid_append`, one event per rename)

| Field | Meaning |
|---|---|
| `old_name` | Bucket directory name **before** the rename (legacy, no GUID suffix) |
| `new_name` | Bucket directory name **after** (`<old_name>_<guid>`) |

Together with `index`/`bucket`/`guid`, the index alone is a complete record of
every bucket rename (v2.2.0+).

### Structured additive keys (by action)

| Action | Extra keys |
|---|---|
| `run_start` | `operator` (effective user; `SUDO_USER` under sudo), `hostname`, `splunk_home`, `tool_version`, `requested_via` (`cli`\|`app`), `job_id` (app-triggered runs), `test_mode` (test-mode runs) |
| `run_end` | `legacy_counted`, `renamed`, `skipped` (stringified integers), `event_audit_verdict` (worst per-index event-count verdict, v3.0.4+); message keeps `total_legacy_buckets=` + `outcome=` tokens |
| `event_count` | **PRE/POST event-count audit** — see below |
| `job_start` / `job_step` / `job_end` (worker) | `job_id`, `requested_via`; `run_id` correlation kept; failed jobs end with an ERROR `job_end` |
| `cluster_force` (guard bypass) | Loud WARN audit of every `--force` / `force=true` REAL run (verdict + operator decision) |

**Action vocabulary:** `run_start`, `index_selected`, `roll_hot_buckets`,
`promote_cold`, `legacy_count`, `splunk_stop`, `splunk_start`, `guid_append`,
`chown`, `event_count`, `run_end`, `error`, `job_start`, `job_step`, `job_end`,
`test_seed`, plus delivery/diagnostic actions (`auth`, `cluster_force`,
`oneshot_error`, `hec_spool`, … — delivery-failure WARNs are never re-ingested).

### `event_count` — PRE/POST event-count audit (v3.0.4+)

One event per selected index, emitted after the POST count + reconcile
(read-only, best-effort; never fails the migration):

| Key | Meaning |
|---|---|
| `events_before` | PRE count — physical events in the legacy buckets, counted while Splunk is still up, before the stop/rename phase |
| `events_after` | POST count — same **identical bucket time-ranges** re-counted after restart (ranges saved PRE are reused verbatim) |
| `event_delta` | `events_after − events_before` (0 = nothing lost) |
| `event_verdict` | `pass` \| `mismatch` \| `unavailable` |

Counting method is `dbinspect` `eventCount` (physical per-bucket counts, exact;
live-verified on 9.2.1). **`unavailable` ≠ 0:** a failed count renders
`null`/`unavailable`, never a fabricated green zero. Full contract, caveats
(tstats overlap, zero-width ranges, `guId` is not rename proof), and live
evidence: [eventcount-integration.md](eventcount-integration.md).

---

## 2. `bucket_roller_snapshot` — per-bucket state inventory

Two record shapes share this index:

### 2a. Per-bucket inventory (v3.0.6 index persistence)

One record per bucket observed by a migration run — the durable, searchable
answer to "what state was every bucket in, and did the run migrate it?".
Field contract:

| Field | Meaning |
|---|---|
| `name` | Bucket directory name (`db_*` / `rb_*` / `tb_*`); joins to `bucket` / `old_name` / `new_name` in the audit stream |
| `guid_suffix` | GUID-suffix presence on `name` — legacy buckets carry none; the suffix is what makes the bucket indexer-cluster-compatible |
| `state` | Bucket lifecycle state: `hot` \| `warm` \| `cold` (dbinspect state) |
| `size` | On-disk size (dbinspect `sizeOnDiskMB` semantics) |
| `eventCount` | Physical events in the bucket (dbinspect `eventCount` — exact, not a tstats sum) |
| `earliest` | Bucket time-range start (epoch) |
| `latest` | Bucket time-range end (epoch). **Directory convention is latest-FIRST:** `db_<latest>_<earliest>_<localid>[_<guid>]` (live-verified 9.2.1) — the fields here are normalized, not raw name order |
| `migrated` | 1/0 — the shared legacy predicate: name matches `^(db\|rb\|tb)_` and ends with `_<uuid>` (8-4-4-4-12 hex) |
| `run_id` | The run that emitted the record — correlates to the full audit stream in `bucket_roller` |

Query idiom: if the inventory record arrives inside a JSON `event` envelope
(like the audit stream), extract explicit keys
(`| spath output=name path=event{}.name`, …) — bare `| spath` does not flatten
on 9.2.x. Flat `collect`-style records expose the fields directly. Ready-made
SPL: [cluster-durability.md § SPL](cluster-durability.md#spl--query-the-durable-store).

### 2b. Replication-trend aggregates (shipped since v2.2.0)

- **sourcetype:** `bucket_roller:snapshot`, written by the scheduled search
  `bucket_roller_replication_snapshot` (`default/savedsearches.conf`,
  `*/10 * * * *`, window −15m…now) via
  `| dbinspect … | collect index=bucket_roller_snapshot sourcetype=bucket_roller:snapshot`.
- Field set (flat, directly usable in SPL): `index`, `peers`
  (`dc(splunk_server)` per bucket, grouped), `buckets`, `migrated`, `size_mb`.
- Two-pass aggregation on purpose: clustered dbinspect returns one row per
  bucket **per replica copy**, so size is `max()` per bucketId (never summed
  across copies) before grouping by `(index, peers)`.
- `collect` requires the target index to **pre-exist** (it is not
  auto-created); until it exists the schedule errors harmlessly. A non-`stash`
  sourcetype counts against license usage
  (<https://docs.splunk.com/Documentation/Splunk/8.2.12/SearchReference/Collect>).

---

## 3. Cross-index correlation

- `run_id` is the join key: audit events, `event_count` verdicts, and
  per-bucket inventory records of one run all carry it.
- `name` (snapshot) ↔ `bucket` / `old_name` / `new_name` (audit) ties a bucket's
  state inventory to its rename evidence.
- `job_id` ties worker job events to the CLI run they invoked
  (`requested_via=app`).

Operator queries (audit trail, bucket state, run history reconstructed purely
from the indexes): [cluster-durability.md](cluster-durability.md).
Install / guard / auth procedures: [runbook.md](runbook.md).
Event pipeline internals (spool, drain, delivery guarantees):
[architecture.md](architecture.md).
