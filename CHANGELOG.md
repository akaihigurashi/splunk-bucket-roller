# Changelog

## 1.0.1 — 2026-12-17

Post-review fixes on top of 1.0.0. No changes to the no-flag migration flow, prompts or
report file formats.

### Fixed
- **MAJOR — pending-aware grand-total parity comparison**: a failed dbinspect query drops
  that index's events from one side's `TOTAL` line, so the unconditional grand-total compare
  could report FAIL (exit 2) on a fully successful migration whenever any index was PENDING
  on either side. Now, when any index is PENDING on either side, the grand comparison is
  restricted to indexes present-and-numeric on BOTH sides; if no index remains comparable,
  parity is reported PENDING (never FAIL, never exit 2). A true mismatch (both sides numeric,
  unequal) still fails with exit 2.
- **Audit honesty**: `ROLL_HOT`, `GUID_RENAME`, `COLD_TO_WARM` and `CHOWN` audit lines are
  written only when the mutating command succeeded. On failure the script logs `ERROR`
  (console + main log) and audits a `<ACTION>_ERROR` line instead — the customer-facing
  proof artifact can no longer contain false success entries.
- **Replication proof with zero buckets**: `--verify` (and the migration-run check) against a
  reachable CM with zero GUID buckets found now reports "nothing to check" and exits 0,
  instead of "FAIL — 0 of 0 checked".
- **Readiness budgets are honest and tighter**: the dbinspect job-ready poll capped at
  ~180s per query (30 tries x <=6s; was up to ~16min while claiming 60s) and the post-restart
  splunkd readiness poll at ~420s (60 tries x <=7s; was up to ~14min while claiming 240s).
  The PRE poll runs before any mutation, so the run is no longer stalled excessively.
- **README exit-code table**: "aborted at prompt" moved from exit 0 to exit 1 (the code has
  always exited 1 there); the `--help` exit-code line corrected the same way.
- **Dead code removed**: the unreachable `rc_post -eq 2` branch after the POST snapshot
  (snapshot returns 2 only on missing credentials, already gated out) — comparison now always
  runs and handles partial-pending states itself.

### Changed (intentional deviation from the original script)
- **Unknown options are rejected**: the original base script silently ignored any argument
  that was not `-m`-like; this versioned line exits 1 with `ERROR: unknown option` + usage
  on an unrecognized `-x` flag. Kept deliberately (better UX — a typo'd flag no longer runs
  a migration while looking like it was honoured). Documented here as the intentional
  deviation.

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
