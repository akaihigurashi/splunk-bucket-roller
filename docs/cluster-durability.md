# Cluster durability runbook — the indexes are the durable store

**Scope:** indexer-cluster deployments, v3.0.6 (index persistence). What is
durable, what is ephemeral, what survives an app replacement / bundle push /
peer restart, and how to query the audit trail, bucket state, and run history
**purely from the two indexes**. Schema: [index-schema.md](index-schema.md).
Install and repair procedures: [runbook.md](runbook.md).

## 1. Why app-local state is ephemeral

Everything the tool writes at runtime lives **inside the app folder**
(`$SPLUNK_HOME/etc/apps/bucket_roller/`):

```
conf/bucket-roller.conf      operator config overrides
log/bucket_roller.log        local file log (local source of truth)
log/worker.log               auto-spawned worker log
log/bucket_roller.hec-spool/ undelivered HEC events (NDJSON)
state/queue|inprogress|done|failed/   job files
state/<job_id>.state.json    per-job terminal state (incl. event_audit)
state/runs/…                 PRE/POST count artifacts (runtime only)
state/spool/oneshot.ndjson   undelivered oneshot events
state/bucket-roller.lock     concurrency lock
```

On an indexer cluster that folder is **deployment-managed territory**:

- **Bundle push overwrites it.** In the manager-apps path, `splunk apply
  cluster-bundle` distributes the manager's app copy to every peer and the
  peers restart to load it — the bundled tree replaces what is under
  `etc/apps/`, runtime dirs included. (README "Self-contained caveat";
  bundle mechanics per Splunk's cluster-configuration docs:
  <https://docs.splunk.com/Documentation/Splunk/latest/Indexer/Updateclustermanager>.)
- **Reinstall/upgrade wipes it.** Copying a fresh app folder over the old one
  removes anything the runtime created. Since **v3.0.5** the shipped zips
  contain **no** `state/` or `log/` at all (hygiene fix: lab-run artifacts had
  leaked into customer packages), so a fresh install always starts with an
  empty local history — `state/` is recreated at runtime, nothing is restored.
- Search-head-cluster app deployment has the same propagate/clobber character
  for the UI side.

Consequence: **never treat `conf/ log/ state/` as the record.** They are
working files. The durable record is what reached the indexes.

## 2. The indexes are the durable, replicated store

`bucket_roller` (full audit/event stream) and `bucket_roller_snapshot`
(per-bucket state inventory + trend aggregates) are ordinary Splunk indexes,
created **cluster-wide** through your cluster process. That gives them, for
free, everything the app folder lacks:

- **Replication:** bucket copies live on `replication_factor` peers; a single
  peer loss does not lose the trail (within RF).
- **Searchability:** any search head in the cluster queries them; no access to
  the migrating peer's filesystem is needed.
- **Deployment independence:** bundle pushes, app reinstalls, and peer
  restarts do not touch indexed data (`var/lib/splunk/…`, not `etc/apps/…`).
- **Retention control:** standard index retention policy applies (below).

This is the v3.0.6 design point: **run history and bucket state are
reconstructible from the indexes alone** — the app-local files are a cache and
a delivery buffer, not the archive.

### What survives what

| Artifact | App reinstall / bundle push | Peer restart | Peer loss (within RF) |
|---|---|---|---|
| Delivered audit events (`index=bucket_roller`) | ✅ survives | ✅ | ✅ replicated copies |
| Per-bucket inventory + trend rows (`index=bucket_roller_snapshot`) | ✅ | ✅ | ✅ |
| Run history reconstructed from `run_start`/`run_end` events | ✅ | ✅ | ✅ |
| Local file log, `worker.log` | ❌ wiped | ✅ | ❌ |
| Queue / job files / `<job_id>.state.json` | ❌ wiped | ✅ | ❌ |
| `conf/` overrides | ❌ wiped | ✅ | ❌ |
| **Spools (undelivered events)** | ❌ **lost if wiped before drain** | ✅ | ❌ |

**The spool window is the one real gap.** Events emitted while Splunk is
stopped (the rename phase) or on delivery failure are spooled locally and
re-delivered after the next successful start. If the app folder is replaced
**before** that drain, those events exist only in the (also wiped) local log.
Therefore, before ANY app replacement or bundle push:

```bash
# as the splunk service user, on the peer — back up the working files FIRST
cd "$SPLUNK_HOME/etc/apps"
tar czf ~/bucket_roller-runtime-$(date +%Y%m%d%H%M%S).tgz \
    bucket_roller/conf bucket_roller/log bucket_roller/state
```

and prefer to replace the app only when no run is in flight and the spools
are drained (`state/spool/oneshot.ndjson` and
`log/bucket_roller.hec-spool/events.ndjson` empty or absent).

## 3. Retention & replication considerations

- **Retention is operator policy — the app ships no guess.** Set
  `frozenTimePeriodInSecs` (and `maxTotalDataSizeMB` if volume-capped) on both
  indexes to match your audit requirements; on a cluster, push the definition
  through the manager so every peer agrees. The audit stream is small (text
  events); the snapshot index grows with bucket count × schedule frequency —
  size it accordingly.
- **Create both indexes cluster-wide before the first run.** `| brsetup
  -action create_indexes` acts on the instance it runs on; on a cluster use
  your cluster process (manager `indexes.conf` bundle or per your policy) so
  the definition reaches all peers. Until `bucket_roller_snapshot` exists, the
  shipped 10-minute trend schedule errors harmlessly (documented behavior).
- **Replication/search factor:** the two indexes inherit your cluster defaults
  unless overridden. For an audit trail you typically want at least the
  cluster-standard RF; a searchable trail needs SF ≥ 1 on surviving peers.
  Verify actual copy counts with the dbinspect SPL below.
- **Delivery path on a clustered peer:** default ingestion is on-instance
  `splunk add oneshot` into the local peer — the events then ride the normal
  cluster indexing/replication pipeline like any other data. Optional HEC
  forwarding can target a different collector; the durability argument then
  depends on that collector's cluster, not this one.
- **License:** trend rows use `collect` with a non-`stash` sourcetype and count
  against license usage (documented `collect` behavior, cited in
  `default/savedsearches.conf`).

## 4. SPL — query the durable store

Extraction rule for the audit stream: the payload is a nested JSON `event`
object and **bare `| spath` does not flatten it on 9.2.x** (live-reproduced) —
use explicit `| spath output=<f> path=event{}.<key>` (the idiom the shipped
views use). Snapshot trend rows are flat fields.

### Audit trail (full event stream)

```spl
index=bucket_roller sourcetype=bucket_roller:cli
| spath output=run_id path=event{}.run_id
| spath output=level path=event{}.level
| spath output=action path=event{}.action
| spath output=ev_index path=event{}.index
| spath output=bucket path=event{}.bucket
| spath output=old_name path=event{}.old_name
| spath output=new_name path=event{}.new_name
| spath output=message path=event{}.message
| table _time run_id level action ev_index bucket old_name new_name message
| sort - _time
```

Every rename of one run (the index alone is the complete rename record):

```spl
index=bucket_roller sourcetype=bucket_roller:cli action=guid_append run_id="<RUN_ID>"
| spath output=ev_index path=event{}.index
| spath output=old_name path=event{}.old_name
| spath output=new_name path=event{}.new_name
| table _time ev_index old_name new_name
```

(`action=…`/`run_id=…` as bare terms work because Splunk indexes the raw JSON
text; the explicit `spath` extractions make them usable as fields.)

### Run history — reconstructed from the index (no app-local files)

```spl
index=bucket_roller sourcetype=bucket_roller:cli (action=run_start OR action=run_end)
| spath output=run_id path=event{}.run_id
| spath output=action path=event{}.action
| spath output=operator path=event{}.operator
| spath output=requested_via path=event{}.requested_via
| spath output=job_id path=event{}.job_id
| spath output=tool_version path=event{}.tool_version
| spath output=message path=event{}.message
| stats min(_time) AS started max(_time) AS ended
        values(operator) AS operator values(requested_via) AS via
        values(job_id) AS job_id values(tool_version) AS version
        latest(message) AS run_end_message
  BY run_id
| sort - started
```

`run_end` is the last event of a run, so `run_end_message` carries the
`outcome=`, `total_legacy_buckets=`, `renamed=`, `skipped=` tokens (rex them
if you need columns). Runs whose `run_end` never arrived (killed worker,
wiped spool) show no `outcome` — an honest gap, not a fabricated success.

### Event-count audit (PRE/POST proof per run)

```spl
index=bucket_roller sourcetype=bucket_roller:cli action=event_count
| spath output=run_id path=event{}.run_id
| spath output=ev_index path=event{}.index
| spath output=events_before path=event{}.events_before
| spath output=events_after path=event{}.events_after
| spath output=event_delta path=event{}.event_delta
| spath output=event_verdict path=event{}.event_verdict
| table _time run_id ev_index events_before events_after event_delta event_verdict
| sort - _time
```

`event_verdict=unavailable` means the count could not be determined — never
read it as zero loss.

### Bucket state — per-bucket inventory (v3.0.6)

Latest inventory record per bucket, with the emitting run:

```spl
index=bucket_roller_snapshot name=*
| fields _time name guid_suffix state size eventCount earliest latest migrated run_id
| sort - _time
| dedup name
| table name state migrated guid_suffix eventCount size earliest latest run_id _time
```

If the inventory records arrive inside a JSON `event` envelope (audit-stream
style), extract first — bare `| spath` does not flatten on 9.2.x:

```spl
index=bucket_roller_snapshot
| spath output=name path=event{}.name
| spath output=state path=event{}.state
| spath output=migrated path=event{}.migrated
| spath output=run_id path=event{}.run_id
| search name=*
| table _time run_id name state migrated
```

Still-legacy buckets as of the latest inventory:

```spl
index=bucket_roller_snapshot name=* migrated=0
| dedup name
| table name state eventCount size run_id
```

### Bucket state — live cross-check (dbinspect) and replication completeness

The inventory is what the run recorded; `dbinspect` is what Splunk sees NOW.
Buckets not yet on all expected peers (run on the search head;
`$expected_peers$` = your RF):

```spl
| dbinspect index=<index>
| stats dc(splunk_server) AS indexer_count values(splunk_server) AS indexers
        values(index) AS indexes values(path) AS paths BY bucketId
| where indexer_count < <expected_peers>
```

(dbinspect fields confirmed against
<https://docs.splunk.com/Documentation/Splunk/9.4.2/SearchReference/Dbinspect>.)

### Replication trend (shipped 10-minute snapshots)

```spl
index=bucket_roller_snapshot sourcetype=bucket_roller:snapshot
| eval replicated=if(peers>=1, migrated, 0)
| eval pending=buckets-replicated
| bin _time span=10m
| stats sum(buckets) AS buckets sum(replicated) AS replicated sum(pending) AS pending
        sum(size_mb) AS size_mb_total BY _time
| eval pct=if(buckets=0, 100, round(replicated*100/buckets, 1))
| sort _time
```

## 5. Operator checklist (durability)

1. Both indexes created **cluster-wide**, retention set per policy.
2. Before any app replacement / bundle push: back up `conf/ log/ state/`
   (§2 tar), confirm no run in flight, spools drained.
3. After a replacement: verify the trail is queryable (§4) — the indexes, not
   the fresh empty `state/`, are your history.
4. After a migration: `event_verdict=pass` per index (§4) + replication
   completeness via dbinspect; peer receipt beyond this member's view is
   labelled honestly by the tooling ("not verifiable from this member" — see
   [eventcount-integration.md §8](eventcount-integration.md)).
