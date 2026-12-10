<p align="center">
  <img src="brand/Logos/calaguard-logo-horizontal.svg" alt="calaguard" width="220" />
</p>

# splunk-bucket-roller

*Informationssicherheit aus Graubünden. · Information security from the Swiss Alps.*

Splunk Hot-to-Warm & GUID Append Utility — migrates **standalone (non-clustered)**
Splunk index buckets to **indexer-cluster-compatible naming** by appending the
instance GUID to bucket directories. Runs as the `splunk` user — **no sudo
required in the standard case**.

## What & why

On an indexer cluster, every bucket directory carries the originating peer's
GUID as a suffix (`db_<times>_<localid>_<guid>`), which lets the cluster
identify and replicate bucket copies. A standalone instance writes buckets
*without* that suffix (`db_<times>_<localid>`). When you move standalone data
into (or align it with) a clustered environment, buckets must be renamed to
carry the GUID or the cluster will not recognize them.

This tool, run **as the `splunk` user on the standalone instance**:

1. rolls hot buckets to warm (`POST /data/indexes/<index>/roll-hot-buckets`),
2. promotes non-GUID cold buckets from `colddb/` into `db/`,
3. counts the legacy (non-GUID) buckets,
4. **stops Splunk** (splunk can stop its own instance — no elevation needed),
5. appends `_<guid>` (from `$SPLUNK_HOME/etc/instance.cfg`) to every
   `db_*` / `rb_*` / `tb_*` bucket directory in `db/` that lacks it
   (renames preserve splunk ownership),
6. checks for stray non-splunk-owned bucket dirs — warns and skips them in the
   standard mode; only the optional root path (`--as-root`) fixes them,
7. starts Splunk (and **always** restarts it even if the run fails),
8. prints a replication progress-monitor one-liner and a `dbinspect` SPL.

A bucket is considered **legacy** iff its name matches `^(db|rb|tb)_` and does
**not** end with `_<uuid>` (8-4-4-4-12 hex digits). This single predicate
(`is_legacy_bucket`) is used everywhere — listing, counting, promoting, renaming.

Bucket naming conventions are documented by Splunk here:
<https://docs.splunk.com/Documentation/Splunk/8.2.12/Indexer/HowSplunkstoresindexes#Bucket_names>

## Privileges

**Standard case: `splunk` user, no sudo.** Splunk runs as (and owns) its
instance, so splunk can stop/start it and rename its own buckets; renames keep
splunk ownership. The CLI verifies exactly this before doing anything
(`check_capabilities`): write+exec on the index `db/`+`colddb/` dirs, and who
owns the Splunkd process.

**Optional root path (`--as-root`) — edge cases only:**

- Splunk is managed by a **root systemd unit** (splunk cannot stop/start it),
- an aggressive **`Restart=always`** would restart Splunk mid-migration (the
  root path masks the policy at runtime and restores it afterwards),
- **stray root-owned bucket files** need the chown safety net.

Exact checks to decide which path you need:

```bash
ps -o user= -p "$(pgrep -f Splunkd | head -1)"        # who owns Splunkd?
systemctl cat Splunkd 2>/dev/null | grep -iE 'User=|Restart='
ls -ld /opt/splunk/var/lib/splunk/<index>/db          # bucket dir ownership
```

If Splunkd is owned by `splunk` → standard path. If it is owned by root /
another user → `sudo bucket-roller --as-root ...` (see `--help`).

**Auto-chown under sudo (v2.4.0).** Whenever a tool runs as **root (euid 0 —
with or without `--as-root`)**, everything the run *creates or renames* ends
up owned by `splunk:splunk`: the log file + its dir, the HEC spool
dir/file, the bucket dirs renamed during the run (exactly those paths — no
recursive sweeps of untouched trees), and the state files the worker creates
or moves. Best effort: a failed chown WARNs and never aborts the migration;
if the `splunk` user/group does not exist, the tool WARNs once and skips.
Non-root runs never chown anything. The recursive **stray-dir** sweep stays
`--as-root`-only on purpose (it touches dirs the run did not create).

## ⚠️ SAFETY

- **This tool stops Splunk on the instance** during the rename phase. Indexing
  and searches are unavailable for that window.
- **A failed run always ends with Splunk restarted.** The EXIT trap restarts
  Splunk on every exit path after a stop; the worker double-checks on failed
  jobs. If even that fails, the log says exactly how to start it manually.
- **Take a backup or VM/snapshot first.** The renames are `mv` operations on
  live index data; there is no undo built in.
- **One instance at a time.** The lock file only guards a single host.
- **Run `--dry-run` first.** It prints the full plan (rolls, promotions,
  renames, stop/start) and changes nothing — no Splunk stop, no renames, no
  `colddb` moves.
- Internal/system indexes are always excluded: `_internaldb audit _metrics
  _introspection _configtracker _telemetry` (add more with `--exclude`).

## Requirements

- bash 4.4+ (the scripts use defensive empty-array idioms so older bash may
  work, but 4.4+ is the supported baseline), coreutils, findutils, grep/sed/awk;
  `flock` (util-linux) for the concurrency lock.
- Run as the **`splunk` user** on the target instance (standard case, no sudo).
- `curl` — **optional**, only for HEC event logging (feature below). Everything
  else works without it.
- `uuidgen` — optional (fallback run-id generator if missing).

## Install & setup

**Primary interface: the Splunk app.** Start and monitor migrations from
**Bucket Roller → Start Migration**; the CLI ships in `bin/` and is the
engine the worker invokes. Direct CLI invocation is the **fallback/legacy**
path (headless instances, troubleshooting).

The pieces, in the order a stranger needs them:

1. **Deploy the app folder to the search head** (primary interface):

   ```bash
   sudo cp -r bucket_roller "$SPLUNK_HOME/etc/apps/"
   ```

   The repo folder is named exactly what it becomes under `etc/apps/`
   (`$SPLUNK_HOME/etc/apps/bucket_roller`). Restart Splunk. The app ships
   **no index definitions** — see step 2.

2. **Create the indexes cluster-wide** (operator task; the app implies
   nothing): `bucket_roller` (audit-log/HEC target — required for the views)
   and, only if you use the replication-trend feature,
   `bucket_roller_snapshot`. Create them in Splunk Web (Settings → Indexes —
   via the search head/cluster manager so the definition reaches all peers) or
   via REST `POST /data/indexes/<name>` per your cluster process. Exact
   stanzas + citations: [docs/app.md](docs/app.md).

3. **HEC token (manual, for HEC logging):** Splunk Web → Settings → Data →
   HTTP Event Collector → New, scoped to `bucket_roller`; put the token in
   the tool's config file `<tool dir>/conf/bucket-roller.conf`
   (`hec_url`/`hec_token`) or pass `--hec-url`/`--hec-token`.

4. **Install the tool on each standalone instance** — ONE self-contained
   folder (default `/opt/splunk-bucket-roller`, override `BUCKET_ROLLER_HOME`;
   all three scripts derive it from their own location):

   ```bash
   sudo install -d -o splunk -g splunk /opt/splunk-bucket-roller \
       /opt/splunk-bucket-roller/bin /opt/splunk-bucket-roller/conf \
       /opt/splunk-bucket-roller/log /opt/splunk-bucket-roller/state
   sudo install -m 0755 bin/bucket-roller bin/bucket-roller-enqueue bin/bucket-roller-worker \
       /opt/splunk-bucket-roller/bin/
   sudo install -m 0644 conf/bucket-roller.conf.example /opt/splunk-bucket-roller/conf/bucket-roller.conf
   sudo chown -R splunk:splunk /opt/splunk-bucket-roller
   ```

   Layout: `bin/` (scripts) · `conf/` (bucket-roller.conf — the default
   config read path) · `log/` (`bucket_roller.log`, `worker.log`,
   `bucket_roller.hec-spool/`) · `state/` (`queue/`, `inprogress/`, `done/`,
   `failed/`, lock file, `<job_id>.state.json`). Splunk-owned ⇒ the standard
   run needs **zero sudo**; runs under sudo auto-chown their touched artifacts
   back to splunk (see Privileges).

5. **Start the worker on each instance — REQUIRED for app-triggered
   migrations.** Jobs queued from the UI are file-queue jobs; **without the
   worker they never run.** Install it as a systemd unit (`User=splunk`) or
   the cron fallback — see `packaging/`.

6. **CLI:** ships in `bin/`; the worker uses it as its engine. Direct
   invocation is the fallback/legacy path:

   ```bash
   su - splunk -c '/opt/splunk-bucket-roller/bin/bucket-roller --dry-run'
   ```

## Usage

**Start it from the app:** Bucket Roller → **Start Migration** (index
multi-select, dry-run by default, fat warning modal, one-click queue). Watch
progress in Migration Progress / Run History / Audit Trail. Details:
[docs/app.md](docs/app.md).

**CLI (fallback/legacy):**

```bash
su - splunk -c '/opt/splunk-bucket-roller/bin/bucket-roller --dry-run'   # preview, changes nothing
su - splunk -c '/opt/splunk-bucket-roller/bin/bucket-roller'             # interactive index selection
su - splunk -c '/opt/splunk-bucket-roller/bin/bucket-roller -m'          # multi-select mode
su - splunk -c '/opt/splunk-bucket-roller/bin/bucket-roller --index main --yes'  # non-interactive
```

(Or run directly if you are already the `splunk` user. Edge cases only:
`sudo bucket-roller --as-root --index main`.)

Interactive flow (v1 preserved): warning + `type yes` confirmation, then a
numbered list of non-clustered indexes; enter a **number or full name** to add
it, `0` or `accept` to proceed. `-m/--multi` lets you keep adding indexes;
without it the first selection is processed immediately.

### Test mode (`--test-mode`) — seed legacy buckets on a real instance

No test data yet? `--test-mode` **seeds synthetic legacy buckets into an
index you explicitly select** — on a REAL (test) Splunk instance, online
(ingest + roll-hot-buckets; Splunk is never stopped or started), and the tool
**never creates indexes**. Mechanism: on a standalone instance, buckets
Splunk writes have no GUID suffix — that *is* the legacy format — so seeding
produces genuine warm legacy dirs that the app views and the migrator see.

```bash
# plan only (prints the seed plan, changes nothing):
bucket-roller --test-mode --dry-run --index mytestindex

# seed: 3 warm buckets x 200 synthetic events each, into an existing index:
bucket-roller --test-mode --index mytestindex            # defaults: 3 x 200
bucket-roller --test-mode -i mytestindex --test-buckets 5 --test-events 500
```

- Requires HEC (`hec_url`+`hec_token`) — the ingest transport; your token
  must allow the target index.
- The index must exist already; a missing selection is a usage error.
- Loud banner + `type yes` confirmation before any write (`--yes` skips the
  prompt, the banner stays).
- Test data is identifiable via `sourcetype=bucket_roller:testdata`.
  **Cleanup is an operator action** — the tool never deletes anything: remove
  the test index's data via Splunk's normal index management, or drop/recreate
  the throwaway index manually.
- Nice demo of the app-first flow: seed via CLI, then start the migration
  **from the app** (Bucket Roller → Start Migration).

### Flags

| Flag | Env var | Config key | Default | Description |
|---|---|---|---|---|
| `-n, --dry-run` | `BUCKET_ROLLER_DRY_RUN` | `dry_run` | off | Print plan, change nothing |
| `-i, --index NAME` (repeatable) | `BUCKET_ROLLER_INDEX` | `index=` | — | Non-interactive index selection (repeatable; combines with `-m`) |
| `-y, --yes` | `BUCKET_ROLLER_YES` | `yes` | off | Skip confirmation |
| `-x, --exclude NAME` (repeatable) | `BUCKET_ROLLER_EXCLUDE` | `exclude=` | — | Extra always-excluded index |
| `--splunk-home PATH` | `BUCKET_ROLLER_SPLUNK_HOME` | `splunk_home` | `/opt/splunk` | Splunk installation path |
| `--splunk-user USER` | `BUCKET_ROLLER_SPLUNK_USER` | `splunk_user` | `splunk` | OS user owning Splunk |
| `--splunk-group GRP` | `BUCKET_ROLLER_SPLUNK_GROUP` | `splunk_group` | `splunk` | OS group owning Splunk |
| `--log-file PATH` | `BUCKET_ROLLER_LOG_FILE` | `log_file` | `<tool dir>/log/bucket_roller.log` | Log file |
| `--lock-file PATH` | `BUCKET_ROLLER_LOCK_FILE` | `lock_file` | `<tool dir>/state/bucket-roller.lock` | Concurrency lock |
| `--config FILE` | — | — | `<tool dir>/conf/bucket-roller.conf` (optional) | Config file (safe `key=value` parse, never eval'd) |
| *(tool dir)* | `BUCKET_ROLLER_HOME` | — | `/opt/splunk-bucket-roller` | Tool install root; all scripts derive it from their own location (`bin/..`) — everything tool-written lives under it (`conf/ log/ state/`) |
| `--hec-url URL` | `BUCKET_ROLLER_HEC_URL` | `hec_url` | — | HEC endpoint (enables JSON event logging) |
| `--hec-token TOKEN` | `BUCKET_ROLLER_HEC_TOKEN` | `hec_token` | — | HEC token |
| `--hec-index NAME` | `BUCKET_ROLLER_HEC_INDEX` | `hec_index` | `bucket_roller` | Index for HEC events |
| `--roll-wait SECONDS` | `BUCKET_ROLLER_ROLL_WAIT` | `roll_wait` | `10` | Max wait for hot buckets to roll (polls) |
| `--requested-via V` | `BUCKET_ROLLER_REQUESTED_VIA` | — | `cli` | Audit provenance tag (`cli`/`app`; the app's worker passes the job's value) |
| `--job-id ID` | `BUCKET_ROLLER_JOB_ID` | — | — | Queue job id stamped on audit events (app-triggered runs) |
| `--hec-spool-dir DIR` | `BUCKET_ROLLER_HEC_SPOOL_DIR` | — | `<log-file dir>/bucket_roller.hec-spool` | Spool dir for undeliverable HEC events; an explicitly empty value disables spooling |
| `--as-root` | `BUCKET_ROLLER_AS_ROOT` | `as_root` | off | OPTIONAL root edge-case path (systemctl stop/start, Restart= masking, chown safety net). Requires sudo. |
| `--splunk-service UNIT` | `BUCKET_ROLLER_SPLUNK_SERVICE` | `splunk_service` | `Splunk` | systemd unit used by `--as-root` |
| `--test-mode` | `BUCKET_ROLLER_TEST_MODE` | `test_mode` | off | Seed synthetic legacy buckets into an explicitly selected, EXISTING index (online; never creates indexes; requires HEC; mutually exclusive with `--as-root`) |
| `--test-buckets N` | `BUCKET_ROLLER_TEST_BUCKETS` | `test_buckets` | `3` | Warm-bucket cycles to produce in test mode |
| `--test-events M` | `BUCKET_ROLLER_TEST_EVENTS` | `test_events` | `200` | Synthetic events per cycle (`sourcetype=bucket_roller:testdata`) |
| `-m, --multi` | `BUCKET_ROLLER_MULTI` | `multi` | off | Multi-select mode |
| `--no-color` | — (`NO_COLOR` honored) | — | off | Disable colored console output |
| `--print-tool-dir` | — | — | — | Print the resolved tool dir and exit (support/debug) |
| `-h, --help` | — | — | — | Full usage |
| `-V, --version` | — | — | — | Version |

**Precedence: flag > env var > config file > default.**

### Roll-wait behavior

After the roll-hot-buckets REST call the tool **polls** for up to `--roll-wait`
seconds until no `hot_v1_*` directories remain in the index's `db/` (the
documented non-clustered hot-bucket name — see the naming-convention link
above; the polling technique itself is an inference from that naming, labeled
as such in the code). If hot buckets are still present after the timeout, it
proceeds with a warning rather than blocking.

## HEC logging (optional)

When `--hec-url` + `--hec-token` are set (or configured), every log line is
also emitted as a JSON event to `<url>/services/collector/event` with
`Authorization: Splunk <token>`:

```json
{"time":1733800000,"host":"indexer-01","index":"bucket_roller",
 "source":"bucket-roller","sourcetype":"bucket_roller:cli",
 "event":{"run_id":"...","level":"INFO","action":"guid_append",
          "index":"main","bucket":"db_...","guid":"...","message":"..."}}
```

One `run_id` (uuidgen, or a timestamp/pid/random fallback) correlates all
events of a single run; it is printed at start and included in every event.

**Best-effort delivery:** 3 attempts with short backoff, then a WARN and
continue. **The local log file is always the source of truth** — a down Splunk
or HEC never fails or delays the migration.

### Audit trail (v2.2.0)

Two complementary trails, by design:

1. **Local file log** (`--log-file`, default `<tool dir>/log/bucket_roller.log`) —
   always written, never lost. Source of truth.
2. **HEC events** (`index=bucket_roller`, sourcetype `bucket_roller:cli`) —
   the searchable trail in Splunk, surfaced by the app's Overview / Run
   History / **Audit Trail** views. Events are audit-rich since v2.2.0:
   `run_start` carries `operator` (effective user, `SUDO_USER` under sudo),
   `hostname`, `splunk_home`, `tool_version`, `requested_via` (+ `job_id` on
   app-triggered runs); every `guid_append` rename carries `old_name` +
   `new_name`; `run_end` carries the counted/renamed/skipped totals. All keys
   are additive — the schema never renames or removes.

**Spool guarantees:** HEC lives on the instance being migrated, so events
emitted while Splunk is stopped (the rename phase) or on delivery failure are
appended to a local spool (`<log-dir>/bucket_roller.hec-spool/events.ndjson`,
dir 0700 / file 0600, NDJSON) and re-POSTed after the next successful
`splunk start`. A failed drain keeps the spool for the next run (WARN with
its path); a >10 MB spool WARNs once. The spooled payload never contains the
HEC token. Worst case (spool disabled or unwritable): events exist only in
the file log — that is the documented fallback, not a loss.

**Retention:** the tool ships **no retention guess** for the Splunk-side
trail. How long `index=bucket_roller` (and the trend-snapshot index
`bucket_roller_snapshot`) keep events is an operator decision — set the
retention of those indexes per your policy (e.g. `frozenTimePeriodInSecs` in
your index configuration) to match your audit requirements. The local spool
file is drained-and-truncated, not a retention store; prune it only after
confirming delivery.

Prerequisites (manual, one-time — no setup script): create the
`bucket_roller` index **cluster-wide** (Splunk Web → Settings → Indexes, or
REST `POST /data/indexes/<name>` per your cluster process; the endpoint is
documented under introspection endpoints:
<https://docs.splunk.com/Documentation/Splunk/9.2.1/RESTREF/RESTintrospect>)
and create an HEC token scoped to it (Settings → Data → HTTP Event Collector
→ New; token management is documented at
<https://docs.splunk.com/Documentation/Splunk/9.3.0/Data/HTTPEventCollectortokenmanagement>).
Then point the CLI at your Splunk:

```bash
su - splunk -c 'bucket-roller --hec-url https://splunk.example.com:8088 \
    --hec-token <token> --index main --yes'
```

The top-level `"index"` field in the event is documented HEC behavior (the
event is indexed into that index if it is within the token's allowed indexes —
<https://docs.splunk.com/Documentation/Splunk/8.2.12/Data/FormateventsforHTTPEventCollector>);
scoping the token to `bucket_roller` when you create it makes this work out
of the box.

## Splunk app + queue bridge (optional)

The `bucket_roller/` folder deploys as ONE directory —
`sudo cp -r bucket_roller "$SPLUNK_HOME/etc/apps/"` — and installs as
`$SPLUNK_HOME/etc/apps/bucket_roller` ("Bucket
Roller") with six views: Overview, **Start Migration**, Run History,
Migration Progress (`dbinspect`-based, replication-complete verdict),
**Audit Trail**, and Setup. See
[docs/app.md](docs/app.md).

The **Start Migration** view and the `bucket_roller_queue` search command let
the app queue migrations without any sudo: they run as the splunk user and
write a job file into a local state/queue directory
(`--state-dir`, default `<tool dir>/state`; subdirs `queue/ inprogress/
done/ failed/`). An operator-installed worker — `bin/bucket-roller-worker`,
also running as the **splunk** user (systemd unit `User=splunk` or cron
fallback, see `packaging/`) — drains the queue, invokes the CLI
non-interactively, and writes per-job state files + HEC events
(`job_start` / `job_step` / `job_end`, carrying `job_id` + `requested_via`).

Queue manually from any shell (same single enqueue implementation):

```bash
su - splunk -c 'bucket-roller-enqueue --index main --dry-run'   # prints job_id
```

**Security posture:** app, enqueue, and worker are all unprivileged; the only
root component is the optional `--as-root` CLI path. Everything is file-based
on localhost — **no network listener, no HTTP service, no tunnel or
port-forward**. Index names are validated against an allowlist (no `_`-prefixed
names, no system indexes, strict charset), values are JSON-escaped, nothing is
`eval`'d, and the worker **re-validates every job file** before running it.
The worker is a separate process from splunkd, so it survives the `splunk stop`
phase of a migration.

## Monitoring after a run

The tool prints two things at the end:

1. A progress one-liner to run **on a cluster peer** that counts directories
   matching `*<guid>` against the pre-migration legacy total (bar + percent).
2. SPL for the search head to find buckets **not** replicated to both peers
   (v1 snippet, `dbinspect` fields confirmed:
   <https://docs.splunk.com/Documentation/Splunk/9.4.2/SearchReference/Dbinspect>):

```spl
| dbinspect index=<index>
| stats dc(splunk_server) AS indexer_count values(splunk_server) AS indexers values(index) AS indexes values(path) AS paths BY bucketId
| where indexer_count = 2
```

## Troubleshooting

- **Upgrading from < v2.4.0** — everything tool-written now lives under ONE
  tool dir (`/opt/splunk-bucket-roller` by default: `conf/ log/ state/`). The
  old locations are **not moved or deleted**; the first run prints a one-line
  hint for each that still exists: the old log (`/var/log/bucket_roller.log`),
  the old state/queue root (`/var/lib/bucket-roller`), and the old config
  (`/etc/bucket-roller.conf` — config is now read from
  `<tool dir>/conf/bucket-roller.conf`, so move it there or pass `--config`).
- **"another bucket-roller run holds the lock"** — a run is in progress (or a
  stale lock). Check `ps`; the lock is released on exit. The default is
  `<tool dir>/state/bucket-roller.lock`; override with `--lock-file` if needed.
- **capability check fails ("cannot rename inside ...")** — the effective user
  lacks write+exec on the index `db/`/`colddb/` dirs. Run as the `splunk`
  user, or inspect: `ls -ld $SPLUNK_HOME/var/lib/splunk/<index>/db`.
- **"could not determine Splunk server GUID"** — `$SPLUNK_HOME/etc/instance.cfg`
  is missing or has no `guid =` line.
- **Splunkd owned by root/another user** — the CLI warns that `splunk
  stop/start` may not work. Use the checks under "Privileges" above; if Splunk
  is root-managed, use `sudo bucket-roller --as-root`.
- **Hot buckets still present after roll-wait** — the tool warns and proceeds;
  Splunk rolls them on its own schedule and they will be picked up by a later
  run (the legacy predicate skips already-suffixed buckets).
- **HEC events missing** — check `--hec-url`/`--hec-token`, that the token is
  enabled and scoped to `--hec-index`, and port 8088 (not 8089). The local log
  file still has everything.
- **Queue job never processed** — check the worker is running as splunk
  (`systemctl status bucket-roller-worker`), that `<tool dir>/state/queue`
  is owned by splunk, and `worker.log` in `<tool dir>/log/`. Failed jobs land
  in `failed/` with a `<job_id>.state.json` next to them.

## Development

```bash
tests/run-tests.sh   # plain bash harness (fixtures built in-test)
shellcheck bin/bucket-roller bin/bucket-roller-enqueue bin/bucket-roller-worker \
    bucket_roller/bin/bucket_roller_queue tests/run-tests.sh
```

## License

Apache License 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
Copyright 2026 Calaguard.

---

<p>© 2026 Calaguard · Informationssicherheit aus Graubünden · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a></p>
