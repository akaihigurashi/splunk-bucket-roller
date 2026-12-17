# bucket_roller

**Version 1.0.1** — Splunk hot-to-warm bucket roll + GUID-append utility for standalone indexer preparation ahead of an indexer-cluster migration, extended with three customer-deliverable proofs (audit log, eventcount parity, replication proof).

## Purpose

On a standalone Splunk indexer, `bucket_roller.sh`:

1. interactively lists indexes that still have non-clustered (GUID-less) buckets,
2. rolls hot buckets to warm via REST (`/data/indexes/<idx>/roll-hot-buckets`),
3. microwaves cold buckets (`colddb/db_*` → `db/`),
4. stops Splunk, appends the server GUID to every `db_*`/`rb_*`/`tb_*` bucket directory name, fixes ownership,
5. starts Splunk and prints a replication-monitor command.

Version 1.0.0 adds, without changing that flow:

- **Feature A — audit log**: one structured line per mutation in `/var/log/bucket_roller_audit.log`.
- **Feature B — eventcount parity**: dbinspect snapshots before shutdown and after restart; PASS/FAIL comparison; exit code 2 on mismatch (after everything else completed).
- **Feature C — replication proof**: verify every GUID bucket exists on ≥ 2 indexers via the cluster manager (`--verify` mode, plus an optional post-restart check during migration).

## Usage

```bash
sudo ./bucket_roller.sh            # normal migration run (prompts as before)
sudo ./bucket_roller.sh -m         # multi-index selection mode (unchanged)
sudo ./bucket_roller.sh --verify   # re-runnable replication proof only; NO migration
./bucket_roller.sh --version       # prints 1.0.1
./bucket_roller.sh --help          # full option list
```

### Flags

| Flag | Env fallback | Meaning |
|---|---|---|
| `-m`, `--multi` | — | process multiple indexes |
| `--verify` | — | replication-proof mode (no migration, no prompts) |
| `--mgmt-user USER` / `--mgmt-pass PASS` | `SPLUNK_MGMT_USER` / `SPLUNK_MGMT_PASS` | credentials for local dbinspect REST (Feature B). Never hardcoded; without them Feature B writes PENDING snapshots and the migration proceeds |
| `--cm-host HOST` | `CM_HOST` | cluster-manager / search-head host for Feature C |
| `--cm-port PORT` | `CM_PORT` (default 8089) | its management port |
| `--cm-user USER` / `--cm-pass PASS` | `CM_USER` / `CM_PASS` | cluster-manager credentials |
| `-h`, `--help` | — | usage |
| `-V`, `--version` | — | print version, exit |

Flags accept `--flag value` and `--flag=value` forms. Passwords starting with `-` should use the `=` form.

### Environment overrides (mainly for testing)

| Variable | Default |
|---|---|
| `SPLUNK_HOME` | `/opt/splunk` |
| `BUCKET_ROLLER_LOG_DIR` | `/var/log` (base directory for all reports) |
| `BUCKET_ROLLER_LOG` | `$BUCKET_ROLLER_LOG_DIR/bucket_roller.log` |
| `BUCKET_ROLLER_AUDIT_LOG` | `$BUCKET_ROLLER_LOG_DIR/bucket_roller_audit.log` |
| `SPLUNK_MGMT_HOST` / `SPLUNK_MGMT_PORT` | `localhost` / `8089` (Feature B endpoint) |

## The three proofs

### A — Audit log (`bucket_roller_audit.log`)

One line per mutation, format:

```
epoch|ISO-timestamp|ACTION|index|detail
```

Actions: `RUN` (first line of every run, carries `version=`), `SNAPSHOT` (pre/post), `ROLL_HOT`, `COLD_TO_WARM` (`oldname -> newpath` per moved bucket), `SPLUNK_STOP`, `GUID_RENAME` (`oldname -> newname` per renamed bucket), `CHOWN`, `SPLUNK_START`, `PARITY`, `REPLICATION_CHECK`, `REPLICATION`. A failed mutating command never writes a success line: it logs `ERROR` to console+log and audits `<ACTION>_ERROR` (`ROLL_HOT_ERROR`, `COLD_TO_WARM_ERROR`, `GUID_RENAME_ERROR`, `CHOWN_ERROR`) instead.

### B — Eventcount parity (`bucket_roller_eventcount_pre.tsv` / `_post.tsv`)

Per-index event counts are captured via dbinspect over the local management REST endpoint (default `https://localhost:8089`) **before** shutdown and again **after** Splunk is back up. Files contain `index<TAB>bucketId<TAB>eventCount` rows plus a `TOTAL` line. Per-index totals and the grand total are compared; a mismatch prints a loud FAIL and the script exits **2 after everything else completed** (all report files are still written). The grand-total comparison is pending-aware: if any index query failed (PENDING) on either side, the grand comparison is restricted to indexes present-and-numeric on both sides; if nothing remains comparable, parity is reported **PENDING** — never a spurious FAIL.

Requirements/quirks handled:
- dbinspect must be scoped (`index=<idx>`) and searched all-time; the REST call passes `earliest_time=0` (REST searches default to all time anyway).
- No credentials → both snapshots are written as `PENDING` with an explanatory comment; the migration is never blocked or failed by this.

### C — Replication proof (`bucket_roller_replication.tsv`)

For each migrated index, every GUID bucket (name ends `_<guid>`) is checked against the cluster manager via dbinspect: `dc(splunk_server)` per bucket must be ≥ 2. Rows: `index, guid, bucketId, hosts, host_list, verdict` plus a `# summary` line.

- During a migration run this check only happens if a cluster manager is configured (`CM_HOST`/`CM_USER`/`CM_PASS` or `--cm-*` flags). It can never fail the migration run (exit code stays 0 unless parity fails).
- No CM configured/reachable → `PENDING` report written; the original monitor-command output remains as fallback.
- `--verify` re-runs just this check (no migration): it discovers all locally GUID-renamed buckets, exits 0 if all pass, 1 if any fail or if no CM is available/configured. If the CM is reachable but has zero GUID buckets to check, it reports "nothing to check" and exits 0.

## Report file locations (defaults)

| File | Content |
|---|---|
| `/var/log/bucket_roller.log` | classic console log (unchanged) |
| `/var/log/bucket_roller_audit.log` | Feature A audit trail |
| `/var/log/bucket_roller_eventcount_pre.tsv` | Feature B pre snapshot |
| `/var/log/bucket_roller_eventcount_post.tsv` | Feature B post snapshot |
| `/var/log/bucket_roller_replication.tsv` | Feature C replication report |

## Exit codes

| Code | Meaning |
|---|---|
| 0 | success (also: no indexes selected, `--verify` with nothing to check) |
| 1 | error (not root, unwritable log, bad option, unknown GUID, aborted at prompt, `--verify` failure/PENDING) |
| 2 | eventcount parity FAIL — migration completed, report files written |

## Dependencies

bash, coreutils (find/mv/chown/date/sed/grep/awk), Splunk (`bin/splunk` via `su - splunk`), curl. Nothing else (no jq).
