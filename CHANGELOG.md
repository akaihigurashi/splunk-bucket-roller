# Changelog

## 1.0.0 — 2026-12-17

First versioned release. Adds three customer-deliverable proof features plus versioning
to the user's original working base script (315-line `bucket_roller-ORIGINAL-base.sh`);
the no-flag flow, prompts, WARNING block, colors and monitor-command output are unchanged.

### Added
- **Feature A — audit log**: dedicated `/var/log/bucket_roller_audit.log`
  (override: `BUCKET_ROLLER_AUDIT_LOG`). Structured line per mutation
  `epoch|ISO-timestamp|ACTION|index|detail` for `RUN`, `SNAPSHOT`, `ROLL_HOT`,
  `COLD_TO_WARM`, `SPLUNK_STOP`, `GUID_RENAME`, `CHOWN`, `SPLUNK_START`,
  `PARITY`, `REPLICATION_CHECK`, `REPLICATION`. Every `mv` is logged;
  `microwave_cold` converted from `find -exec mv` to an explicit loop with
  identical filtering/move semantics so each move is auditable.
- **Feature B — eventcount parity**: dbinspect snapshots via local management REST
  (default `https://localhost:8089`; creds from `SPLUNK_MGMT_USER`/`SPLUNK_MGMT_PASS`
  or `--mgmt-user`/`--mgmt-pass`, never hardcoded) captured before shutdown and after
  restart+ready. Written to `bucket_roller_eventcount_pre.tsv` / `_post.tsv`
  (`index<TAB>bucketId<TAB>eventCount` + TOTAL line). Per-index and grand-total
  comparison with console PASS/FAIL summary + audit entries; mismatch exits **2**
  after everything else completed. No credentials → snapshots written as PENDING,
  migration never blocked.
- **Feature C — replication proof**: `--verify` re-runnable mode (no migration) plus an
  optional post-restart check during migration. Queries a configurable cluster-manager /
  search-head endpoint (`--cm-host/--cm-port/--cm-user/--cm-pass` or `CM_HOST` etc.)
  with dbinspect; every GUID bucket must be present on ≥ 2 indexers. Report:
  `bucket_roller_replication.tsv`. No CM configured/reachable → PENDING report;
  the original monitor-command output stays as fallback; the migration run can never
  fail because of this check.
- **Versioning**: `VERSION="1.0.0"` single source of truth; printed in the header banner,
  in every run's audit `RUN` line, and via `--version` (works without root).
- Option parsing (`-m/--multi` behavior preserved), `--help`, and test-friendly overrides:
  `SPLUNK_HOME`, `BUCKET_ROLLER_LOG_DIR`, `BUCKET_ROLLER_LOG`, `SPLUNK_MGMT_HOST/PORT`.

### Notes
- dbinspect quirks (live-verified on Splunk 9.2/9.4 lab boxes): queries must be
  index-scoped and all-time; REST calls pass `earliest_time=0`.
- Dependencies unchanged: bash/coreutils/splunk/curl/awk/grep/sed/find (no jq).
