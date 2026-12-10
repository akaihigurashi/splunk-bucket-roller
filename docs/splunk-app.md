# Splunk app: Bucket Roller

The `splunk-app/` directory installs as a Splunk app and provides the
dashboards (including the **Start Migration** queue bridge), the
`bucket_roller_queue` custom search command, setup helpers, and Calaguard
branding for the `bucket-roller` CLI's HEC logging.

**Privilege model:** the app, its search command, and `bin/setup_hec.sh` all
run as the **splunk user — no sudo in the standard case**. The job-queue
worker (`bin/bucket-roller-worker`, installed via `packaging/`) also runs as
the splunk user. Root is only ever the CLI's optional `--as-root` edge-case
path (see repository README).

## Install

1. Copy the app directory to your search head (or deploy via bundle/restart):

   ```bash
   sudo cp -r splunk-app "$SPLUNK_HOME/etc/apps/bucket_roller"
   sudo chown -R splunk:splunk "$SPLUNK_HOME/etc/apps/bucket_roller"
   ```

2. Restart Splunk (or wait for the app to be picked up). The app appears in
   the Apps list as **Bucket Roller** (`[ui] is_visible = true`,
   `label = Bucket Roller` — stanza/property usage verified against Splunk's
   "Create a Splunk app" docs:
   <https://dev.splunk.com/enterprise/docs/developapps/createapps> and the
   app.conf reference:
   <https://help.splunk.com/en/splunk-enterprise/administer/admin-manual/9.4/configuration-file-reference/9.4.18-configuration-file-reference/app.conf>).

3. Navigation: Home → the five views below
   (`default/data/ui/nav/default.xml`).

4. **Queue bridge (optional):** install the worker on each instance you want
   to migrate from the UI — it runs as the **splunk** user, no root:

   ```bash
   # systemd (User=splunk), or the cron fallback - see packaging/
   sudo systemctl enable --now bucket-roller-worker.service
   # queue dir must be writable by splunk (the app writes job files):
   sudo install -d -o splunk -g splunk -m 0750 /var/lib/bucket-roller
   ```

   The worker is a separate process from splunkd, so it **survives the
   `splunk stop` phase** of a migration. Security posture: file-based only on
   localhost — no network listener, no HTTP service, no tunnel/port-forward;
   the worker re-validates every job file (index allowlist) before running it.

## `bin/setup_hec.sh` — index + HEC token setup

Idempotent, bash + curl only (no python/jq). Run it as the splunk user with
admin credentials on the instance that will receive events:

```bash
sudo -u splunk "$SPLUNK_HOME/etc/apps/bucket_roller/bin/setup_hec.sh" \
  --uri https://localhost:8089 \
  --credentials admin:CHANGE_ME \
  [-k]            # skip TLS verification (self-signed certs)
```

What it does:

1. **Index** — checks `GET /data/indexes` for `bucket_roller`; if missing,
   creates it with `POST /data/indexes/bucket_roller` (data/indexes POST is
   documented under introspection endpoints:
   <https://docs.splunk.com/Documentation/Splunk/9.2.1/RESTREF/RESTintrospect>).
2. **HEC token** — checks `GET /services/data/inputs/http` for a token named
   `bucket_roller`; if missing, creates it with
   `POST /services/data/inputs/http -d name=... -d index=... -d indexes=...`
   (creation via cURL is documented:
   <https://docs.splunk.com/Documentation/Splunk/9.3.0/Data/HTTPEventCollectortokenmanagement>;
   the response contains the generated token value). It then prints the token
   and the exact `--hec-url/--hec-token/--hec-index` flags to use (HEC
   normally listens on **8088**, management on 8089).

   Caveats (labeled as inference in the script header): whether an *existing*
   token's value is readable back via REST varies by version (fallback: check
   `$SPLUNK_HOME/etc/apps/splunk_httpinput/local/inputs.conf`); the exact
   index-scoping parameter names on the token-creation endpoint should be
   verified in Splunk Web (Settings → Data → HTTP Event Collector).

Options/env: `-u/--uri` (`BUCKET_ROLLER_MGMT_URI`), `-c/--credentials`
(`BUCKET_ROLLER_ADMIN_CREDENTIALS`), `-i/--index`, `-n/--token-name`,
`-k/--insecure`, `-h/--help`. Credentials are prompted (hidden) if not given.

## Views

All views are classic SimpleXML dashboards reading
`index=bucket_roller sourcetype=bucket_roller:cli`. The CLI sends its payload
as a nested JSON `event` object (schema in
[architecture.md](architecture.md)); the views extract keys with `| spath`,
so no index-time configuration is needed.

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

### Migration Progress (`migration_progress.xml`)

- **Per-index progress via `dbinspect`** — bucket dirs are "migrated" when
  `path` ends with `_<uuid>` (same predicate as the CLI):

  ```spl
  | dbinspect
  | eval migrated=if(match(path, "_[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"), 1, 0)
  | stats sum(migrated) as migrated, count as total by index
  | eval pct=round(migrated*100/total, 1)
  ```

  rendered as a bar chart + table. `dbinspect` field names (`path`, `index`,
  `bucketId`, `splunk_server`) confirmed in the search reference:
  <https://docs.splunk.com/Documentation/Splunk/9.4.2/SearchReference/Dbinspect>.
- **Cluster-peer replication monitor** — static panel with the v1 SPL snippet
  (`dc(splunk_server) ... BY bucketId | where indexer_count = 2`) for tracking
  non-replicated buckets on the search head.

  Note: `dbinspect` reflects what Splunk currently sees; numbers update after
  the CLI has restarted Splunk.

### Setup (`setup.xml`)

Static instructions: install the app, run `setup_hec.sh`, install the CLI on
each instance, configure `/etc/bucket-roller.conf`, plus the safety reminders
(stop Splunk, backup first, one instance at a time, dry-run first).

### Start Migration (`start_migration.xml`) — queue bridge UI

- Index multi-select populated from `| dbinspect` (via splunkjs SearchManager),
  dry-run checkbox (default on), and ONE accent-red **Queue Migration** CTA
  (brand rule: a single CTA per view) that dispatches
  `| bucket_roller_queue -index ... [-dry_run true]`.
- Shows the returned `job_id` + links to Run History / Migration Progress, and
  a "job status" panel reading recent `bucket_roller:cli` events for the
  `job_id` (worker emits `job_start`/`job_step`/`job_end`).
- Branding: Calaguard logo header, ridge-contour hero band (decoration only,
  never behind running text), snow ground / granite ink / aubergine headers,
  Archivo UI + JetBrains Mono for SPL blocks, hairline cards.

> **⚠️ Validate on a live Splunk instance.** The Splunk Web Framework JS
> (`appserver/static/js/start_migration.js`) and dashboard XML **cannot be
> runtime-tested** outside a live Splunk Web instance — verify the view
> renders, the dbinspect population works, and the CTA dispatches the search
> on your target version. The **bash layers ARE tested** (`tests/run-tests.sh`):
> enqueue job JSON + allowlist, the search command's argv parsing (delegates
> to the single `bin/bucket-roller-enqueue`), the worker end-to-end dry-run,
> and queue/state transitions.

## Custom search command: `bucket_roller_queue`

- Executable: `splunk-app/bin/bucket_roller_queue` (bash; Splunk runs
  `bin/<cmd>` with the command's arguments as argv, as the splunk user).
  Registered in `default/commands.conf` (`filename` is looked up in the app's
  `bin/` and cannot reference files outside it; `maxinputs=0`,
  `run_in_preview=false` — queueing is a side effect and must not run during
  preview; `outputheaders = job_id, status`) and documented for the Search
  Assistant in `default/searchbnf.conf`.
- Stanza/attribute shapes verified against the references:
  - commands.conf: <https://docs.splunk.com/Documentation/Splunk/8.2.12/Admin/Commandsconf>
    and <https://help.splunk.com/en/splunk-enterprise/administer/admin-manual/10.6/configuration-file-reference/10.6.0-configuration-file-reference/commands.conf>
  - searchbnf.conf: <https://help.splunk.com/en/splunk-enterprise/administer/admin-manual/9.1/configuration-file-reference/9.1.0-configuration-file-reference/searchbnf.conf>
  - custom search commands (developer guide): <https://dev.splunk.com/enterprise/docs/devtools/customsearchcommands>
- Usage: `| bucket_roller_queue -index main [-index web] [-dry_run true] [-roll_wait 15] [-splunk_home /opt/splunk]`.
  It parses `-index` (repeatable) / `-dry_run` / `-roll_wait` / `-splunk_home`
  and delegates to `bin/bucket-roller-enqueue` (ONE enqueue implementation —
  validation, job schema, queue writing). Output rows: `job_id <TAB> status`
  (header comes from commands.conf `outputheaders`).
- **No `-hec_token` option, by design:** a token typed into a search would
  land in Splunk search history; HEC tokens come from the worker's env/config
  only. Job files in `queue/` may carry `options.hec_token` until processed
  (the worker blanks it before filing into `done/`+`failed/`); keep the state
  dir 0700/0750 splunk-owned (job files are written 0600).
- It never runs root and never touches Splunk internals: it only writes a job
  file into the state/queue directory (`--state-dir` / `BUCKET_ROLLER_STATE_DIR`,
  default `/var/lib/bucket-roller`; subdirs `queue/ inprogress/ done/ failed/`).

## appserver/static

Calaguard brand kit, vendored into the repo (no absolute paths):

- `img/` — app icon (`calaguard-app-icon.svg`), horizontal logos (light +
  on-dark), ridge-contour pattern (hero decoration only).
- `fonts/` — Archivo + JetBrains Mono (latin, woff2) + SIL OFL 1.1 LICENSE.
- `css/calaguard.css` — brand tokens + @font-face (paths rewritten for the
  app layout); `application.css` — Splunk auto-loads this for the app's pages
  (dashboard theme: snow ground, granite ink, aubergine brand moments, ONE
  accent-red CTA per view, hairlines, modest radii).
- `js/start_migration.js` — the Start Migration view logic (see the live-
  validation note above).

Full brand rules: see the Calaguard Brand Book (wordmark always lowercase
`calaguard`; never recolour the ring/mountains; warnings pair icon + word,
never red alone).

