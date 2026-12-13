<p align="center">
  <img src="brand/Logos/calaguard-logo-horizontal.svg" alt="calaguard" width="220" />
</p>

# splunk-bucket-roller

Splunk Hot-to-Warm & GUID Append Utility — migrates **standalone (non-clustered)**
Splunk index buckets to **indexer-cluster-compatible naming** by appending the
instance GUID to bucket directories. Runs as the `splunk` user — **no sudo
required in the standard case**.

## Two app variants, one source tree (v3.0.0)

`tools/package-variants.sh` turns the single repo tree into TWO install trees
that both occupy the app slot `bucket_roller/` (a customer installs exactly
ONE; top level is `bucket_roller/` in both):

| variant | contents | served as |
|---|---|---|
| `dist/bucket_roller-classic/` | CLI + the six Simple-XML dashboards; NO webapp statics, NO webapp anchors | `splunk-bucket-roller.zip` |
| `dist/bucket_roller-webapp/` | same backend + webapp statics + ONE minimal launcher view (wordmark + out-link to the SPA) | `splunk-bucket-roller-webapp.zip` |

The webapp (repo `webapp/`, mirrored to `appserver/static/webapp/` by
`tools/sync-webapp.sh`) is vanilla HTML/CSS/JS: hash-routed six screens over
one authenticated same-origin REST endpoint (real numbers since v2.9.1;
executing action buttons since v3.0.0 — see docs/app.md). Harness test 54
gates both variants (classic tree must not mention the webapp; webapp variant
ships exactly one view; xml + version lockstep in both).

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

**Deployment is adding an app — nothing else.** The app folder IS the whole
product: CLI, queue and worker ship inside it. No `/opt` tool dir, no
systemd unit, no cron, no apt-style OS integration.

1. **Copy the app folder to `$SPLUNK_HOME/etc/apps/`** (on each standalone
   instance you want to migrate):

   ```bash
   sudo cp -r bucket_roller "$SPLUNK_HOME/etc/apps/"
   ```

   The repo folder is named exactly what it becomes under `etc/apps/`
   (`$SPLUNK_HOME/etc/apps/bucket_roller`). Restart Splunk. The app ships
   **no index definitions** — see step 2.

2. **Create the indexes — from the app (UI-only, zero file edits).** Open
   **Bucket Roller → Setup** and press *Create bucket_roller +
   bucket_roller_snapshot indexes* (idempotent; on an indexer cluster use
   your cluster process so the definition reaches all peers). No-JS/CLI
   equivalent, same actions as the splunk user on the instance:
   `| brsetup -action create_indexes`. The app ships **no index
   definitions** and no retention guess — retention is operator policy.

3. **Optional: local HEC input for remote forwarding.** Also from the Setup
   view (*Create local HEC token*) or `| brsetup -action
   create_hec`: creates the input `bucket_roller_app` scoped to
   `bucket_roller`; the CLI/worker **auto-discover** its token — nothing to
   copy, no config file. NOT required: event ingestion defaults to
   on-instance `splunk add oneshot` (zero configuration). Advanced only:
   `hec_url`/`hec_token` may still be set via `<app>/conf/bucket-roller.conf`
   or `--hec-url`/`--hec-token` for a DIFFERENT remote collector.

### Indexer cluster: where the app actually runs (read before installing)

Step-by-step procedures (install paths, guard bypass, service-user/auth
unblock, verification): **[docs/runbook.md](docs/runbook.md)**.

The migration renames **local** bucket directories, so the app belongs on the
**indexer peers** - the machines whose `var/lib/splunk/<index>/db/` hold the
legacy buckets. The cluster **manager has no local buckets to migrate**;
installing the app only under the manager's `etc/apps/` does **NOT** distribute
it to the peers, and a manager-side run migrates nothing.

Two supported deployment paths (pick one, per cluster):

1. **Per-peer direct install** - on EVERY peer that holds legacy buckets:
   remove any old copy first (`$SPLUNK_HOME/etc/apps/bucket_roller` AND the
   peer-app copies under the cluster peer-app dirs - a dual copy shadows the
   direct one), then unzip/copy the app to `$SPLUNK_HOME/etc/apps/`,
   `chown -R splunk:splunk`, and **restart that peer's splunkd** (the app's
   statics and views load at startup).
2. **Manager app + cluster bundle** - install under the manager's
   `manager-apps/` (or deploy via your config-provider path) and run
   `splunk apply cluster-bundle`: peers pick the app up and restart. In this
   path REMOVE any direct per-peer copies first - a peer holding both a
   bundled and a direct copy can load the stale one.

Then run the migration **per peer that holds legacy buckets** (the queue /
CLI on that peer renames that peer's dirs). On clustered peers the guard
verdict is `clustered` = REAL runs allowed by default; if detection lands on
`unknown` (e.g. an auth-walled REST probe - see the evidence chain from
`brsetup -action cluster_check`), the operator bypass is `--force` (CLI) or
`force=true` (queue/API/UI, audited loudly) - never a silent override.

That is the whole install. The worker is **auto-spawned**: every time a job
is queued (Start Migration view, the `brqueue` search command, or
a manual enqueue), `bucket_roller-enqueue` launches a detached one-shot
worker that drains the queue and exits — nothing stays resident. Runtime
files are created under the app folder on first run: `conf/` (config) ·
`log/` (`bucket_roller.log`, `worker.log`, `bucket_roller.hec-spool/`) ·
`state/` (`queue/`, `inprogress/`, `done/`, `failed/`, lock file,
`<job_id>.state.json`). Everything runs as the splunk user ⇒ **zero sudo**;
runs under sudo auto-chown their touched artifacts back to splunk (see
Privileges).

**Self-contained caveat (read once):** runtime files (`conf/`, `log/`,
`state/`) live INSIDE `$SPLUNK_HOME/etc/apps/bucket_roller/`. Replacing or
reinstalling the app folder wipes them, and bundle / search-head-cluster
deployment may propagate or clobber them. Treat the app folder as
immutable-after-deploy, or back up `conf/` + `state/` before any app
replacement. The **durable** record is the two indexes (v3.0.6 index
persistence) — what survives what, retention/replication considerations, and
SPL to query audit + bucket state + run history from the indexes alone:
**[docs/cluster-durability.md](docs/cluster-durability.md)**.

### Placement proof & cluster topology (v3.1.0)

Verification has two legs: **counts** (post-replication event count == pre-rename
count, via dbinspect) and **placement** (where the replica copies live). The counts
leg runs identically everywhere. The placement leg is **role-aware**: only the cluster
MASTER can answer "which indexers hold copies" (`/services/cluster/master/buckets`), and
a member node querying it gets 503 — so the app probes the node's role and self-configures
instead of running a stanza that can only fail:

| Node role (probe verdict) | Placement evidence | How it is produced |
|---|---|---|
| **master** (app on the CM: localhost `cluster/master/buckets` serves 200) | hard `peers_total` per bucket ("found on N indexer replica(s)") + `ok` threshold ≥2 | the `bucket_roller_verification_placement` stanza |
| **member** (localhost `cluster/peer/buckets` serves 200) | **cluster-ack**: the local peer view lists the bucket (`cluster_ack`, `search_state`, `status`); `indexers_count`/`ok` are honestly NULL | the `bucket_roller_verification_placement_ack` stanza (registrations JOIN the local peer/buckets map) |
| **standalone** (neither endpoint serves) | placement N/A — the UI says "no cluster detected"; the counts leg is unaffected | both placement stanzas stay disabled |

Both placement stanzas ship **disabled** in the default conf; a role probe
(`bin/br-cluster-guard.sh`, called by every CLI command, every worker drain round and
the UI's "Run verification now") enables exactly the right variant through a managed
block in `local/savedsearches.conf`. The probe re-runs on every call (self-healing —
it survives bundle redistribution) and an inconclusive probe (auth wall, splunkd down)
never touches the overlay and never guesses.

What a **member-node install** shows in the Proofs screen: counts-match verdicts,
per-bucket CLUSTER-ACKED state with the peer-view `search_state`/`status`, and the
honest note that per-indexer replica counts are master-side only. The local
replication factor is readable on every cluster node with ZERO credentials —
`/services/cluster/config` (`replication_factor`, `search_factor`, `master_uri`);
the ack record deliberately carries no rf field because attaching a second REST
subsearch would reintroduce the very failure mode this design removes (a failing
subsearch kills the whole search).

**Optional CM install** for hard `peers_total` numbers: install the app under the
manager's `etc/apps/` (or `manager-apps/` + bundle) as well. The placement records
then land in the CM's own `bucket_roller_snapshot` — a CM-side audit trail. Splunk
search topology means peer UIs do **not** see CM-local records; query them from the
CM (`index=bucket_roller_snapshot sourcetype=bucket_roller:verify_placement`).

**Zero-credential statement:** the member-side probe and the ack stanza read only
localhost cluster endpoints that peers serve without authentication (lab-proved
2026-12-13); the app stores no credentials. Cross-node master queries are dead even
with identical passwords (lab-proved) — that is a Splunk topology fact, not a product
limitation you can configure around.

**Cluster-wide index definitions (TM6):** as everywhere in this app, the operator
creates `bucket_roller` + `bucket_roller_snapshot` CLUSTER-WIDE (manager app / your
cluster process) before the first run — a peer-local definition is invisible to the
rest of the cluster, and the snapshot stanzas error until the index exists (expected,
harmless; see the savedsearches.conf header).

## Usage

**Start it from the app:** Bucket Roller → **Start Migration** (index
multi-select, dry-run by default, fat warning modal, one-click queue). Watch
progress in Migration Progress / Run History / Audit Trail. Details:
[docs/app.md](docs/app.md).

**CLI (fallback/legacy)** — ships in the app's `bin/`; the auto-spawned
worker uses it as its engine:

```bash
BR="$SPLUNK_HOME/etc/apps/bucket_roller/bin"
su - splunk -c "$BR/bucket-roller --dry-run"              # preview, changes nothing
su - splunk -c "$BR/bucket-roller"                        # interactive index selection
su - splunk -c "$BR/bucket-roller -m"                     # multi-select mode
su - splunk -c "$BR/bucket-roller --index main --yes"     # non-interactive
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

- Ingestion is on-instance `splunk add oneshot` by DEFAULT (zero config);
  HEC (`hec_url`+`hec_token`) is the OPTIONAL remote path — if configured,
  your token must allow the target index.
- The index must exist already; a missing selection is a usage error.
- Loud banner + `type yes` confirmation before any write (`--yes` skips the
  prompt, the banner stays).
- Test data is identifiable via `sourcetype=bucket_roller:testdata`.
- **Cluster members (v3.1.0):** splunkd natively writes GUID-suffixed warm
  buckets for clustered indexes, so online seeding can never produce a
  legacy-format fixture there. On a member, `--test-mode` switches to the
  **M3 copy-during-verified-stop** path instead: it chooses (or seeds) source
  bucket(s) with a known event count captured in an authenticated window
  FIRST (no session = loud failure, never a fabricated count), stops splunk
  briefly — the same verified-stop machinery REAL runs use — copies the
  source(s) to fresh no-GUID legacy names with out-of-band localids, starts
  splunk again, and verifies the dirs exist. Every fixture is recorded as a
  `fixture_bucket` audit event plus a local manifest
  (`<app>/state/fixtures/manifest.ndjson`). Fixtures WILL replicate to peers
  after the REAL migration renames them — that is the rehearsal (≥2 indexers
  + count match, proven in the indexes). `--as-root` is allowed on members
  (the stop window needs the same privileges as REAL runs); on non-clustered
  instances the test-mode/`--as-root` mutex is unchanged.
- Nice demo of the app-first flow: seed via CLI, then start the migration
  **from the app** (Bucket Roller → Start Migration).

### Cleanup (`--cleanup-fixtures`) — remove recorded test fixtures

`--cleanup-fixtures` deletes the fixture dirs recorded in the local fixture
manifest via a verified stop window (brief splunkd stop; loud banner +
`type yes`; `--yes` skips the prompt). Optional `-i` scoping — no selection
means every recorded fixture. Safety filter: only legacy-named `db_*` dirs
that actually exist under an existing index's `db/` are ever deleted; dirs a
rehearsal already renamed are reported and kept (they are migrated buckets
now); `--dry-run` prints the deletion plan only. The tool NEVER creates or
removes indexes. Fixture *events* (testdata) age out with the index like any
other data — cleanup deletes bucket dirs, not indexed events.

### Flags

| Flag | Env var | Config key | Default | Description |
|---|---|---|---|---|
| `-n, --dry-run` | `BUCKET_ROLLER_DRY_RUN` | `dry_run` | off | Print plan, change nothing |
| `-i, --index NAME` (repeatable) | `BUCKET_ROLLER_INDEX` | `index=` | — | Non-interactive index selection (repeatable; combines with `-m`) |
| `-y, --yes` | `BUCKET_ROLLER_YES` | `yes` | off | Skip confirmation |
| `-x, --exclude NAME` (repeatable) | `BUCKET_ROLLER_EXCLUDE` | `exclude=` | — | Extra always-excluded index |
| `--splunk-home PATH` | `BUCKET_ROLLER_SPLUNK_HOME` | `splunk_home` | `/opt/splunk` | Splunk installation path |
| `--splunk-user USER` | `BUCKET_ROLLER_SPLUNK_USER` | `splunk_user` | auto-detected¹ | OS user owning Splunk |
| `--splunk-group GRP` | `BUCKET_ROLLER_SPLUNK_GROUP` | `splunk_group` | auto-detected¹ | OS group owning Splunk |
| `--auth KEY` | `BUCKET_ROLLER_AUTH` | — | — | Operator Splunk session key for authenticated local management REST (enterprise roll-hot-buckets; the app queue path threads it automatically)² |
| `--log-file PATH` | `BUCKET_ROLLER_LOG_FILE` | `log_file` | `<app dir>/log/bucket_roller.log` | Log file |
| `--lock-file PATH` | `BUCKET_ROLLER_LOCK_FILE` | `lock_file` | `<app dir>/state/bucket-roller.lock` | Concurrency lock |

¹ **v3.0.4:** the Splunk service identity is AUTO-DETECTED from the running
`splunkd` process owner (`br_splunkd_owner`) when no flag/env/config pins it —
corporate deployments where the service user is not literally `splunk` (e.g.
`rcas`) work without configuration. Falls back to `splunk` only when no
`splunkd` is found; the detected identity + its source are logged at INFO.

² **v3.0.4 enterprise auth wall:** on enterprise instances `splunk _internal
call` and unauthenticated local management REST demand auth, so the
roll-hot-buckets step uses a fallback chain: unauthenticated local REST →
operator session key (`--auth`/`BUCKET_ROLLER_AUTH`; the app queue path threads
the operator's session automatically, never stored/logged) → `_internal call`.
A failure names the command + auth reason and aborts cleanly (nothing renamed).
Management base override: `BUCKET_ROLLER_MGMT_REST_BASE` (default
`https://127.0.0.1:8089`).
| `--config FILE` | — | — | `<app dir>/conf/bucket-roller.conf` (optional) | Config file (safe `key=value` parse, never eval'd) |
| *(app dir)* | `BUCKET_ROLLER_HOME` | — | the app folder (`$SPLUNK_HOME/etc/apps/bucket_roller`) | App root; all scripts derive it from their own location (`bin/..`) — everything tool-written lives under it (`conf/ log/ state/`) |
| `--hec-url URL` | `BUCKET_ROLLER_HEC_URL` | `hec_url` | — | OPTIONAL remote HEC endpoint (default ingestion is on-instance `splunk add oneshot`; auto-discovery fills token+URL from the `bucket_roller_app` input) |
| `--hec-token TOKEN` | `BUCKET_ROLLER_HEC_TOKEN` | `hec_token` | — | OPTIONAL HEC token (auto-discovered from the Setup-view-created input) |
| `--hec-index NAME` | `BUCKET_ROLLER_HEC_INDEX` | `hec_index` | `bucket_roller` | Index for ingested events (also the oneshot target) |
| `--roll-wait SECONDS` | `BUCKET_ROLLER_ROLL_WAIT` | `roll_wait` | `10` | Max wait for hot buckets to roll (polls) |
| `--requested-via V` | `BUCKET_ROLLER_REQUESTED_VIA` | — | `cli` | Audit provenance tag (`cli`/`app`; the app's worker passes the job's value) |
| `--job-id ID` | `BUCKET_ROLLER_JOB_ID` | — | — | Queue job id stamped on audit events (app-triggered runs) |
| `--hec-spool-dir DIR` | `BUCKET_ROLLER_HEC_SPOOL_DIR` | — | `<log-file dir>/bucket_roller.hec-spool` | Spool dir for undeliverable HEC events; an explicitly empty value disables spooling |
| `--as-root` | `BUCKET_ROLLER_AS_ROOT` | `as_root` | off | OPTIONAL root edge-case path (systemctl stop/start, Restart= masking, chown safety net). Requires sudo. |
| `--splunk-service UNIT` | `BUCKET_ROLLER_SPLUNK_SERVICE` | `splunk_service` | `Splunk` | systemd unit used by `--as-root` |
| `--test-mode` | `BUCKET_ROLLER_TEST_MODE` | `test_mode` | off | Seed synthetic legacy buckets into an explicitly selected, EXISTING index (online; never creates indexes; oneshot default / HEC optional). Cluster members use the M3 copy-during-verified-stop path instead (brief splunkd stop; `--as-root` allowed there, mutex unchanged elsewhere) |
| `--test-buckets N` | `BUCKET_ROLLER_TEST_BUCKETS` | `test_buckets` | `3` | Warm-bucket cycles to produce in test mode |
| `--test-events M` | `BUCKET_ROLLER_TEST_EVENTS` | `test_events` | `200` | Synthetic events per cycle (`sourcetype=bucket_roller:testdata`) |
| `--cleanup-fixtures` | `BUCKET_ROLLER_CLEANUP_FIXTURES` | `cleanup_fixtures` | off | Delete the recorded test-mode fixture dirs (local manifest) via a verified stop window; optional `-i` scoping; loud banner + `type yes`; never creates/removes indexes; mutually exclusive with `--test-mode` |
| `--drain-spool` | — | — | off | v3.1.0 delivery-only maintenance path: re-deliver the records stuck in the durable spool (audit + snapshot streams) through the in-run drain chain (confirm-before-truncate; no migration, no splunkd restart, no renames); takes the migration lock (fails fast if a live run holds it); prints an honest delivered/kept tally. Recovery after a restart killed the cached session: `splunk login` as the service user, then this |
| `-m, --multi` | `BUCKET_ROLLER_MULTI` | `multi` | off | Multi-select mode |
| `--no-color` | — (`NO_COLOR` honored) | — | off | Disable colored console output |
| `--print-app-dir` | — | — | — | Print the resolved app dir (APP_ROOT) and exit (`--print-tool-dir` alias kept; support/debug) |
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

## Event ingestion (default: on-instance authenticated REST / oneshot; optional: HEC)

**Default (v3.0.6, zero configuration):** every event is delivered
on-instance. With an operator session key threaded (`--auth` /
`BUCKET_ROLLER_AUTH`; the app queue path rides it automatically) the primary
channel is authenticated raw ingest — `POST /services/receivers/simple` with
`Authorization: Splunk <key>` — which works on auth-enforcing instances with
no token to configure. Without a key (or when REST fails) delivery falls
through to `splunk add oneshot <file> -index bucket_roller -sourcetype
bucket_roller:cli` under the auto-detected effective splunk service identity
(v3.0.4). Undeliverable events (Splunk stopped, CLI missing, refused) are
spooled to the **durable** root `$SPLUNK_HOME/var/lib/bucket_roller/spool/
oneshot.ndjson` (v3.0.6 — see below) and re-delivered on a later successful
run.

**Optional remote forwarding (HEC):** when `--hec-url` + `--hec-token` are set
(or configured / auto-discovered from the `bucket_roller_app` input), events
go to `<url>/services/collector/event` with `Authorization: Splunk <token>`
instead (3 attempts with short backoff, then spool + WARN):

```json
{"time":1733800000,"host":"indexer-01","index":"bucket_roller",
 "source":"bucket-roller","sourcetype":"bucket_roller:cli",
 "event":{"run_id":"...","level":"INFO","action":"guid_append",
          "index":"main","bucket":"db_...","guid":"...","message":"..."}}
```

One `run_id` (uuidgen, or a timestamp/pid/random fallback) correlates all
events of a single run; it is printed at start and included in every event.

**Best-effort delivery, never best-effort persistence:** 3 attempts with short
backoff, then a WARN and continue — the migration is never failed or delayed by
ingestion. **v3.0.6: the INDEXES are the durable store, the app dir is only a
cache.** On an indexer cluster `splunk apply cluster-bundle` OVERWRITES the app
dir (etc/peer-apps), wiping app-local state/log/spool — so every run record is
delivered to an index (replicated; survives bundle pushes and peer rebuilds),
and the spool lives under `$SPLUNK_HOME/var/lib/bucket_roller/spool` (var/ is
never bundled) with re-delivery on every later run until it lands. Every
`run_end` carries the accounting tokens `index_delivered=N index_spooled=M`:
a record is delivered or durably spooled — never silently dropped.

### The two indexes (v3.0.6) — durable audit stores

`brsetup -action create_indexes` provisions both, cluster-wide:

1. **`bucket_roller`** — the FULL audit log stream: every log line is an event
   (run_start/run_end, renames old+new+guid, chown, splunk stop/start,
   capabilities, cluster check/force, event-count PRE/POST records,
   errors/warnings), sourcetype `bucket_roller:cli`.
2. **`bucket_roller_snapshot`** — per-bucket STATE inventory + change pairs:
   one event per bucket dir (name, migrated/GUID-suffix, state hot/warm/cold,
   sizeOnDiskMB, eventCount, earliest/latest — dbinspect-enriched with the
   operator session key; honest filesystem-only degradation when REST is
   unavailable, never fabricated values), plus `snapshot_rename` before/after
   pairs and cold-promotion pairs, run-linked via `run_id`, sourcetype
   `bucket_roller:snapshot`. The scheduled saved search
   `bucket_roller_replication_snapshot` (*/10, `collect`) keeps landing
   per-index aggregates in the same index — it is an internal search, always
   authenticated.

Delivery channels, in order: **HEC** when `hec_url`+`hec_token` are configured
(token-authenticated — the enterprise-proven channel; scope the token to BOTH
indexes); else **authenticated raw ingest via `POST /services/receivers/simple`
with `Authorization: Splunk <operator session key>`** — the zero-config primary
on auth-enforcing instances (no token to configure; a 401/403 retries once in
the namespaced `/servicesNS/<user>/bucket_roller/` context; the key rides curl
`--config` stdin, never the process argv); else **oneshot** under the effective
service identity. Whatever the channel, the same NDJSON event line is carried,
and failure of one falls through to the next — with the durable spool as the
last stop. The operator session key (threaded app→job→worker→CLI env) also
authenticates the management-REST layers (roll, dbinspect counts, inventory
enrichment).

### Audit trail (v2.2.0)

Two complementary trails, by design:

1. **Local file log** (`--log-file`, default `<app dir>/log/bucket_roller.log`) —
   always written; a CACHE, not the durable store (v3.0.6: cluster-bundle
   pushes wipe the app dir — the index streams below are what survive).
2. **Ingested events** (`index=bucket_roller`, sourcetype `bucket_roller:cli`;
   oneshot by default, HEC when configured) —
   the searchable trail in Splunk, surfaced by the app's Overview / Run
   History / **Audit Trail** views. Events are audit-rich since v2.2.0:
   `run_start` carries `operator` (effective user, `SUDO_USER` under sudo),
   `hostname`, `splunk_home`, `tool_version`, `requested_via` (+ `job_id` on
   app-triggered runs); every `guid_append` rename carries `old_name` +
   `new_name`; `run_end` carries the counted/renamed/skipped totals. All keys
   are additive — the schema never renames or removes. Full field reference
   for both indexes (audit stream + per-bucket snapshot inventory):
   **[docs/index-schema.md](docs/index-schema.md)**.

**Spool guarantees (v3.0.6):** HEC lives on the instance being migrated, so
events emitted while Splunk is stopped (the rename phase) or on delivery
failure are appended to the DURABLE spool root
`$SPLUNK_HOME/var/lib/bucket_roller/spool/` (HEC: `hec/events.ndjson`, dir
0700 / file 0600, NDJSON; oneshot: `oneshot.ndjson` + `oneshot_snapshot.ndjson`
for the inventory index) and re-delivered after the next successful
`splunk start`. var/ is never bundle-managed, so the spool survives
`apply cluster-bundle`; pre-v3.0.6 app-dir spools are migrated there on
startup. A failed drain keeps the spool for the next run (WARN with its
path); a >10 MB spool WARNs once. The spooled payload never contains the HEC
token or the session key. Worst case (spool disabled or unwritable): an ERROR
names the risk — fix spool writability (`BUCKET_ROLLER_ONESHOT_SPOOL_DIR` /
`BUCKET_ROLLER_HEC_SPOOL_DIR`); that is the documented fallback, not a loss.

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

The **Start Migration** view and the `brqueue` search command let
the app queue migrations without any sudo: they run as the splunk user and
write a job file into a local state/queue directory
(`--state-dir`, default `<app dir>/state`; subdirs `queue/ inprogress/
done/ failed/`). The enqueue then **auto-spawns the worker** —
`bin/bucket-roller-worker`, detached one-shot, also running as the **splunk**
user: it drains the queue, invokes the CLI non-interactively, writes per-job
state files + HEC events (`job_start` / `job_step` / `job_end`, carrying
`job_id` + `requested_via`), and exits. No systemd/cron, nothing resident.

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

- **Upgrading from < v2.5.0** — the app folder is now the whole product
  (no `/opt/splunk-bucket-roller` tool dir, no systemd/cron: the worker is
  auto-spawned). Old locations are **not moved or deleted**; the first run
  prints a one-line hint for each that still exists: the old tool dir
  (`/opt/splunk-bucket-roller` — move your `conf/bucket-roller.conf` into
  `<app dir>/conf/`, then remove it yourself), the old log
  (`/var/log/bucket_roller.log`), the old state/queue root
  (`/var/lib/bucket-roller`) and the old config (`/etc/bucket-roller.conf`).
- **"another bucket-roller run holds the lock"** — a run is in progress (or a
  stale lock). Check `ps`; the lock is released on exit. The default is
  `<app dir>/state/bucket-roller.lock`; override with `--lock-file` if needed.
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
- **Queue job never processed** — check `<app dir>/log/worker.log` (the
  auto-spawned one-shot worker logs there; a failed spawn leaves the job in
  `queue/`), that `<app dir>/state/queue` is owned by splunk, and re-drain
  manually: `$SPLUNK_HOME/etc/apps/bucket_roller/bin/bucket-roller-worker
  --once`. Failed jobs land in `failed/` with a `<job_id>.state.json` next
  to them.

## Development

```bash
tests/run-tests.sh   # plain bash harness (fixtures built in-test)
shellcheck bucket_roller/bin/bucket-roller bucket_roller/bin/bucket-roller-enqueue \
    bucket_roller/bin/bucket-roller-worker bucket_roller/bin/bucket_roller_queue \
    bucket_roller/bin/bucket_roller_setup tests/run-tests.sh
# (bin/brqueue.py + bin/brsetup.py are Python launchers - shellcheck is
#  shell-only; they are covered by `python3 -m py_compile`.)
```

## License

Apache License 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
Copyright 2026 Calaguard.

---

<p>© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a></p>
