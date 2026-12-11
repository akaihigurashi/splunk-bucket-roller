# Splunk app: Bucket Roller

The `bucket_roller/` folder installs as a Splunk app and provides the
dashboards (including the **Start Migration** queue bridge), the
`brqueue` custom search command, and Calaguard branding for the
`bucket-roller` CLI's HEC logging.

**Positioning:** the app is the PRIMARY way to start and monitor migrations;
the CLI is its engine (the worker invokes it per job) and the fallback/legacy
interface for headless instances or troubleshooting.

**Privilege model:** the app and its search command run as the **splunk user —
no sudo in the standard case**. The job-queue worker (`bin/bucket-roller-worker`)
is **auto-spawned** by the enqueue as a detached one-shot drain (setsid +
nohup) — also splunk user, nothing stays resident, no systemd/cron install.
Root is only ever needed for the CLI's optional `--as-root`
edge-case path (see repository README). Since v2.4.0, running the CLI or the
worker under sudo (euid 0) additionally triggers an **auto-chown net**: every
artifact the run creates or renames (log file, HEC spool, renamed bucket dirs,
worker state files) ends up `splunk:splunk`-owned — best effort, never fatal.

## Install

1. Copy the app folder to your search head (or deploy via bundle/restart).
   The repo folder is named exactly what it becomes under `etc/apps/`:

   ```bash
   sudo cp -r bucket_roller "$SPLUNK_HOME/etc/apps/"
   sudo chown -R splunk:splunk "$SPLUNK_HOME/etc/apps/bucket_roller"
   ```

2. Restart Splunk (or wait for the app to be picked up). The app appears in
   the Apps list as **Bucket Roller** (`[ui] is_visible = true`,
   `label = Bucket Roller` — stanza/property usage verified against Splunk's
   "Create a Splunk app" docs:
   <https://dev.splunk.com/enterprise/docs/developapps/createapps> and the
   app.conf reference:
   <https://help.splunk.com/en/splunk-enterprise/administer/admin-manual/9.4/configuration-file-reference/9.4.18-configuration-file-reference/app.conf>).

3. Navigation: Home → the views below
   (`default/data/ui/nav/default.xml`).

4. **Queue bridge: automatic.** Queuing a job from the view (or via the CSC,
   or a manual enqueue) writes the job file into `<app dir>/state/queue/` and
   **auto-spawns the worker**: `bucket_roller/bin/bucket-roller-enqueue`
   launches `bucket-roller-worker --once` detached (setsid + nohup, output to
   `<app dir>/log/worker.log`); it drains the queue and exits — nothing stays
   resident, no systemd/cron, no OS integration. The app folder must be
   splunk-writable for `log/` + `state/` (the standard etc/apps ownership
   already is). Security posture: file-based only on localhost — no network
   listener, no HTTP service, no tunnel/port-forward; the worker re-validates
   every job file (index allowlist) before running it.

   **Survival across `splunk stop` (caveat):** setsid gives the worker its own
   session/process group, so signals aimed at splunkd's group miss it, and
   `splunk stop` only shuts down splunkd (Splunk admin manual). But under
   systemd boot-start, Splunkd.service is believed to use `KillMode=mixed`
   (inference — verify on your instance): once splunkd exits, systemd SIGKILLs
   all remaining processes in the unit's cgroup, and a CSC-spawned worker
   inherits splunkd's cgroup (setsid does not move cgroups). If a migration
   outlives `TimeoutStopSec`, the worker can die with splunkd. The ~360 s
   figure often quoted is **unverified** for your distro — systemd's own
   default is 90 s unless overridden; check `systemctl cat Splunkd.service`.

   **Recovery after such a kill (manual — nothing self-heals):** SIGKILL is
   untrappable, so the CLI's EXIT trap (Splunk restart) does **not** fire
   under it — the trap does fire for trappable deaths (SIGTERM/SIGHUP/SIGINT
   etc.). And **no `<job_id>.state.json` exists** for a killed job (state
   files are written only at job finalization). The job file persists in
   `state/inprogress/` — requeue it and drain:

   ```bash
   mv $SPLUNK_HOME/etc/apps/bucket_roller/state/inprogress/<job>.json \
      $SPLUNK_HOME/etc/apps/bucket_roller/state/queue/
   $SPLUNK_HOME/etc/apps/bucket_roller/bin/bucket-roller-worker --once
   ```

   (or re-run the CLI directly with the job's indexes). SIGKILL mid-rename
   can leave Splunk **DOWN** until that recovery (the re-drain above, or
   `splunk start`); a re-run's `splunk stop` on an already-stopped instance
   is covered by the worker's `ensure_splunk_up` net — all flagged
   LIVE-VALIDATION on your instance (see below).

## Cluster guard (v2.7.1)

A GUID-suffix migration exists to give **indexer-cluster peers** a replication
target — on a non-clustered instance there is nothing to replicate to. The
guard therefore refuses **REAL** runs (dry run off) unless the instance is
detected as clustered:

- Detection (shared lib `bin/br-cluster-guard.sh`, sourced by CLI + queue +
  `brsetup -action cluster_check`): REST `/services/cluster/master/info` —
  the clustering license-gate ERROR is a definitive standalone signal; a
  cluster identity (`cluster_name`/`master_guid`) is the positive signal;
  `server.conf [clustering]` with an operative key counts too. Anything else
  = `unknown`, which **fails safe** (refused like standalone).
- **Unaffected:** test mode (rehearsal) and `--dry-run` previews (the CLI
  WARNs), plus the whole queue path for dry-run/test-mode jobs.
- **The queue path refuses REAL jobs with NO override** — the UI stays clean.
- **Documented CLI-only escape hatch:** `--i-know-standalone` (no env var, no
  UI path; logged loudly on every use).
- The Start Migration view carries the policy as a big brand-red banner plus
  a live verdict table (`| brsetup -action cluster_check`:
  clustered = green, standalone/unknown = red).

## Index + optional HEC setup (UI-only, zero file edits)

The app ships **no index definitions** — create them from the app itself
(**Setup view** buttons, or the `brsetup` search command as the
splunk user on the instance; both idempotent):

| Index | Purpose | When |
|---|---|---|
| `bucket_roller` | CLI/worker event ingestion target (the dashboards read it) | required for the app views + dashboards |
| `bucket_roller_snapshot` | replication-trend snapshots written by the scheduled search `bucket_roller_replication_snapshot` | only if you use the trend feature; until it exists that schedule errors harmlessly |

Setup actions (SPL below; the Setup view offers status/create_indexes/
detect - `create_hec` is SPL/CLI-only since v2.7.0; no config files, no
tokens to copy):

```
| brsetup -action status
| brsetup -action create_indexes
| brsetup -action create_hec     (OPTIONAL)
```

On an indexer cluster, create indexes via your cluster process so the
definition reaches all peers (the Setup view says so; the SPL command acts on
the instance it runs on). Reference stanzas (adjust to your environment; the
tool ships **no retention guess**, retention is operator policy):

```
[bucket_roller]
homePath = $SPLUNK_DB/bucket_roller/db
coldPath = $SPLUNK_DB/bucket_roller/colddb

[bucket_roller_snapshot]
homePath = $SPLUNK_DB/bucket_roller_snapshot/db
coldPath = $SPLUNK_DB/bucket_roller_snapshot/colddb
```

**Event ingestion needs no setup at all:** the default is on-instance
`splunk add oneshot` (splunk user, no auth — verified on Splunk 9.2). The
optional `create_hec` action creates the HEC input `bucket_roller_app`
(scoped to `bucket_roller`) for **remote forwarding**; the CLI/worker
auto-discover its token from `splunk_httpinput/local/inputs.conf` — nothing
to copy. Advanced only: `hec_url`/`hec_token` via `<app dir>/conf/bucket-roller.conf`,
env vars, or `--hec-url`/`--hec-token` for a DIFFERENT remote collector.

> HEC remote forwarding remains fully available via CLI/SPL (advanced);
> removed from the UI for now per user decision 2026-12-10 (the Setup view
> no longer offers `create_hec`; the command still works from a search).

## Webapp (dual UI, v2.9.0)

The app ships TWO UIs: the classic Simple-XML views (above) and a static
webapp (`bucket_roller/appserver/static/webapp/index.html`, opened from the
`open webapp` anchor in every view's nav band). The webapp is vanilla
HTML/CSS/JS with hash routing over six screens (overview art + five boxed ops
screens); its source lives in the repo at `webapp/` and is mirrored into the
app by `tools/sync-webapp.sh` (harness test 50 enforces sync). Since v2.9.1 the
webapp shows REAL data: one authenticated same-origin REST endpoint
(`default/restmap.conf` -> `bin/br_api.py`) over the local log
(`<app>/log/bucket_roller.log`, source of truth) + a filesystem scan of the
index var dirs; an expired session bounces to login with `return_to`, and any
endpoint failure renders an error panel — there is no mock-data fallback. The
Simple-XML views keep working untouched.

## Views

All views are classic SimpleXML dashboards reading
`index=bucket_roller sourcetype=bucket_roller:cli`. The CLI sends its payload
as a nested JSON `event` object (schema in
[architecture.md](architecture.md)); the views extract keys with `| spath`,
so no index-time configuration is needed.

Navigation is a custom Calaguard bar rendered inside each view (logo, view
pills, version + Splunk-home) — the app behaves like a standalone webapp and
Splunk's app-nav dropdown / global top bar are hidden inside the app. To keep
Splunk's chrome instead (e.g. if its selectors change in a future version),
delete the single `@import url("css/splunk-web-chrome.css");` line in
`appserver/static/application.css`; the custom nav keeps working either way.
`nav/default.xml` remains valid so deep links and the app launcher keep
working.

### Overview (`overview.xml`)

- **Latest run outcome** — last `run_end` event's outcome (rex-extracted from
  the message).
- **Runs (last 24h)** — distinct `run_id` count of `run_start` events.
- **Legacy buckets remaining** — `total_legacy_buckets=` from the most recent
  `run_end` message.
- **Recent events** — last 50 events table (`_time run_id level action
  index bucket guid message`).

### Run History (`run_history.xml`)

- **Events by action over time** — `| spath action | timechart count by action`
  column chart.
- **Runs grouped by run_id** — per-run table: first/last event time,
  index-selection count, outcome. This is the run_id correlation view.
- **Skipped indexes per run (v2.7.1)** — the `skipped_indexes=` token from
  every `run_end` audit event (reason vocabulary: `nothing_to_migrate`);
  pre-v2.7.1 events show an honest "(not recorded)" marker.

### Migration Progress (`migration_progress.xml`)

Rebuilt in v2.2.0 around the question an operator actually asks after a run:
**have ALL buckets arrived on ALL expected peers — complete or not, and what
is still missing?** Row order: verdict → pending list → per-index detail →
trend → (demoted) rename-% + history.

- **Verdict row (top, single values)** — status word+icon (`(✓) COMPLETE` /
  `(…) IN PROGRESS`), % complete, total, migrated, fully-replicated, pending
  counts, and remaining pending volume in human-readable GB/MB. The formula
  is stated in the panel titles: a bucket is *complete* when its `path` ends
  with `_<uuid>` (migrated) **and** `dc(splunk_server) >= $expected_peers$`
  (a search on an indexer cluster returns results from primary buckets and
  their replicated copies — same dbinspect reference). Colors: SimpleXML
  `rangeColors`/`rangeValues` are numeric-only, so the success/warning
  tokens (`#1d7348` / `#94530a`) ride the % panel via a threshold at 100;
  the status panel carries icon + word (brand rule: never color alone).
- **Buckets not yet replicated** — table of every bucket with
  `peers < $expected_peers$` or not migrated: index, bucketId, status
  (`not migrated` / `partial (n/m)`), peers n/m, server list, sizeOnDiskMB,
  path; sorted by size desc; capped at the first 1000 rows (visible
  truncation note in the title).
- **Per-index replication summary** — table + bar chart (buckets vs
  migrated vs replicated per index). The chart keeps the view's ONE red
  accent on the key `replicated` series (brand: red is accent-only).
- **Trend** — two timecharts (complete % over time; pending buckets/volume
  over time) reading a scheduled snapshot:
  `default/savedsearches.conf` runs `| dbinspect … | stats … by index, peers
  | collect index=bucket_roller_snapshot sourcetype=bucket_roller:snapshot`
  every 10 minutes; the target index `bucket_roller_snapshot` is **not**
  shipped with the app — create it cluster-wide (see "Index + HEC token setup"
  above). Until it exists the scheduled search errors, harmlessly.
  Mechanism verified against official docs:
  - `collect` requires a **pre-existing** index (it is not auto-created);
    a non-`stash` sourcetype counts against license usage —
    <https://docs.splunk.com/Documentation/Splunk/8.2.12/SearchReference/Collect>,
    <https://help.splunk.com/splunk-enterprise/spl-search-reference/9.4/search-commands/collect>
  - scheduled-search stanza shape (`enableSched`, `cron_schedule`,
    `dispatch.earliest_time`, `dispatch.latest_time`) —
    <https://docs.splunk.com/Documentation/Splunk/latest/Admin/Savedsearchesconf>
  The snapshot stores per-(index, peers) counts + volume; the chart-time SPL
  applies the view's `$expected_peers$` token (a saved search cannot see
  view tokens).
- **Rename-% chart (demoted)** — kept but labeled informational: the rename
  phase completes in seconds; replication is the long pole.
- **v1-compatible snippet** — the historical-tracking SPL snippet panel is
  kept next to the trend explanation.

  Note: `dbinspect` reflects what Splunk currently sees; numbers update after
  the CLI has restarted Splunk and peers have replicated. Verdict-row
  refresh is 120 s (each refresh costs a dbinspect sweep); detail panels 60 s.

### Audit Trail (`audit.xml`)

- **Audit events (last 7 days)** — every `bucket_roller:cli` event:
  `_time run_id job_id level action operator index bucket message`. The
  `operator` key is stamped on `run_start` only (v2.2.0), so the table
  resolves it per `run_id` with a left `join` against the run_start events
  and falls back to an explicit `(no run_start in window)` marker.
- **Actions over time** — small column chart (`timechart count by action`);
  no red in this view (the one-red budget belongs to the dashboard views).
- Provenance keys (`operator`, `requested_via`, `job_id`) are additive:
  events from CLI versions < 2.2.0 simply lack them.

### Setup (`setup.xml`)

Static instructions: install the app, create the indexes cluster-wide + the
HEC token manually (Settings → Indexes / Settings → Data → HTTP Event
Collector), install the tool folder on each instance and start the worker
(required for app-triggered runs), plus the safety reminders (stop Splunk,
backup first, one instance at a time, dry-run first). The CLI is the
fallback/legacy interface; the app starts migrations.

### Start Migration (`start_migration.xml`) — queue bridge UI (v2.7.0)

- Migration-candidate list populated server-side from `dbinspect` (all-time,
  system indexes excluded): ONLY indexes carrying stray legacy-format bucket
  dirs (path-pattern match — `bucketId` is `index~gen~GUID`, not the dir
  name), with a per-index count and an honest empty state ("nothing to
  migrate"). Rows are INFORMATIONAL: 9.2.1 renders per-row links inert
  (probe-verified 2026-12-10), so there is no selection control and no
  "pick/select" copy.
- ONE accent-red CTA (brand rule: a single CTA per view): a static anchor
  opening the Search app preloaded with `| brqueue -index -dry_run true`;
  the operator types/pastes one index name after `-index`, reviews, presses
  Run. The view links to Run History / Migration Progress.
- **Cluster guard surface (v2.7.1):** big brand-red policy banner + live
  `| brsetup -action cluster_check` verdict table (green clustered / red
  standalone-unknown) + a note that zero-legacy indexes are reported as
  `skipped_indexes=<index>:nothing_to_migrate` in the run_end audit.
- Branding: Calaguard logo header, ridge-contour hero band (decoration only,
  never behind running text), v2.7.2 dark ground (aubergine-800 → granite-950
  gradient + ridge watermark), snow / granite-300 type, Archivo UI +
  JetBrains Mono for SPL blocks, hairline cards.

> **⚠️ Validate on a live Splunk instance.** The Splunk Web Framework JS
> (`appserver/static/js/start_migration.js`) and dashboard XML **cannot be
> runtime-tested** outside a live Splunk Web instance — verify the view
> renders, the dbinspect population works, and the CTA dispatches the search
> on your target version. The **bash layers ARE tested** (`tests/run-tests.sh`):
> enqueue job JSON + allowlist, the search command's argv parsing (delegates
> to the single `bin/bucket-roller-enqueue`), the worker end-to-end dry-run,
> and queue/state transitions. LIVE-VALIDATION items for the v2.5.0
> auto-spawn worker: (1) the CSC-triggered spawn actually runs on your
> Splunkd version (setsid/nohup availability under the splunkd service
> environment); (2) worker survival across the `splunk stop` phase on a
> systemd-managed instance (KillMode=mixed cgroup cleanup — see the queue
> bridge section; recovery = manual requeue `mv state/inprogress/<job>.json
> state/queue/` then `bucket-roller-worker --once` — NOT a bare re-drain);
> (3) a job enqueued DURING a long migration is drained by the spawned
> worker's bounded lock-wait rather than orphaned; (4) a SIGKILL mid-rename
> leaves Splunk DOWN until recovery (re-drain or `splunk start`), and a
> re-run's `splunk stop` on an already-stopped instance is covered by the
> worker's `ensure_splunk_up` net.

## Custom search command: `brqueue`

- Entry point (v2.6.3): Splunk runs the Python launcher
  `bucket_roller/bin/brqueue.py` (`type = python`; 9.2.1 will not exec an
  extension-less bash CSC from an app's bin/), which execs the bash adapter
  `bucket_roller/bin/bucket_roller_queue` with argv unchanged, as the splunk
  user. Registered in `default/commands.conf` (`filename` is looked up in the
  app's `bin/` and cannot reference files outside it; `maxinputs=0`,
  `run_in_preview=false` — queueing is a side effect and must not run during
  preview; the adapter emits its own CSV header line - splunkd takes the first
  line as column names) and documented for the Search Assistant in `default/searchbnf.conf`.
- **bin/ safety (v2.5.0):** the app's `bin/` also carries the CLI, enqueue
  and worker executables. They are INERT as search commands: registration is
  stanza-driven — only stanzas in `commands.conf` become commands, and this
  app declares exactly TWO (`[brqueue]`, `[brsetup]`, explicit `filename`s).
  Verified against the commands.conf spec ("Each stanza represents a search
  command"; `filename` is looked for in the app's `bin/`):
  <https://docs.splunk.com/Documentation/Splunk/latest/Admin/Commandsconf>.
- Stanza/attribute shapes verified against the references:
  - commands.conf: <https://docs.splunk.com/Documentation/Splunk/8.2.12/Admin/Commandsconf>
    and <https://help.splunk.com/en/splunk-enterprise/administer/admin-manual/10.6/configuration-file-reference/10.6.0-configuration-file-reference/commands.conf>
  - searchbnf.conf: <https://help.splunk.com/en/splunk-enterprise/administer/admin-manual/9.1/configuration-file-reference/9.1.0-configuration-file-reference/searchbnf.conf>
  - custom search commands (developer guide): <https://dev.splunk.com/enterprise/docs/devtools/customsearchcommands>
- Usage: `| brqueue -index main [-index web] [-dry_run true] [-roll_wait 15] [-splunk_home /opt/splunk]`.
  It parses `-index` (repeatable) / `-dry_run` / `-roll_wait` / `-splunk_home`
  and delegates to `bin/bucket-roller-enqueue` (ONE enqueue implementation —
  validation, job schema, queue writing). Output (v2.6.3 legacy-CSC protocol):
  CSV rows under the adapter-emitted `job_id,status` header line (no blank
  line; splunkd uses the first line as column names - do NOT add
  `outputheader = true`, it swallows single-row output on 9.2.1).
- **No `-hec_token` option, by design:** a token typed into a search would
  land in Splunk search history; HEC tokens come from the worker's env/config
  only. Job files in `queue/` may carry `options.hec_token` until processed
  (the worker blanks it before filing into `done/`+`failed/`); keep the state
  dir 0700/0750 splunk-owned (job files are written 0600).
- It never runs root and never touches Splunk internals: it only writes a job
  file into the state/queue directory (`--state-dir` / `BUCKET_ROLLER_STATE_DIR`,
  default `<app dir>/state`; subdirs `queue/ inprogress/ done/ failed/`).

## appserver/static

Calaguard brand kit, vendored into the repo (no absolute paths):

- `img/` — app icon (`calaguard-app-icon.svg`), horizontal logos (light +
  on-dark), ridge-contour pattern (hero decoration only).
- `fonts/` — Archivo + JetBrains Mono (latin, woff2) + SIL OFL 1.1 LICENSE.
- `css/calaguard.css` — brand tokens + @font-face (paths rewritten for the
  app layout); `application.css` — Splunk auto-loads this for the app's pages
  (dashboard theme: v2.7.2 dark ground - aubergine-800 → granite-950 gradient
  with ridge watermark - snow/granite-300 type, aubergine brand moments, ONE
  accent-red CTA per view, hairlines, modest radii).
- `js/start_migration.js` — the Start Migration view logic (see the live-
  validation note above).

Full brand rules: see the Calaguard Brand Book (wordmark always lowercase
`calaguard`; never recolour the ring/mountains; warnings pair icon + word,
never red alone).

