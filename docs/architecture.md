# Architecture

## Privilege model

Standard case: **everything runs as the `splunk` user, no sudo** — the app
folder IS the product (deploy = copy it to `$SPLUNK_HOME/etc/apps/`; runtime
`conf/ log/ state/` live inside it), so nothing needs elevation and there is
no OS integration (no systemd unit, no cron, no package install). Root is
only used via the CLI's optional `--as-root` edge-case path (root-managed
Splunk service unit, aggressive `Restart=always`, stray root-owned bucket
files — see README "Privileges" for the exact check commands). Since v2.4.0,
IF the CLI or the worker runs under sudo (euid 0), an auto-chown net makes
every artifact the run creates or renames splunk-owned again (best effort;
details under Security posture).

**App-first:** the Splunk app (Start Migration view → CSC → enqueue → file
queue → worker → CLI) is the primary interface; the CLI is the engine and
the fallback/legacy path for headless instances or troubleshooting.

- app (`bucket_roller/`) + `bucket_roller_queue` search command + `bin/bucket-roller-enqueue`:
  unprivileged (splunk), write job files only.
- `bin/bucket-roller-worker`: unprivileged (splunk), **auto-spawned** by the
  enqueue as a detached one-shot drain (setsid + nohup), invokes the CLI,
  exits when the queue is quiet. Nothing stays resident; no systemd/cron.
- `bin/bucket-roller` (CLI): splunk user by default; `check_capabilities`
  verifies rename permissions + Splunkd ownership instead of a blanket root
  check; `--as-root` is the optional root path (systemctl stop/start, runtime
  `Restart=` masking + restore, chown safety net).

## Data flow (text diagram)

```
                 bucket-roller (splunk user on the standalone Splunk instance;
                 |              --as-root optional edge-case path)
    +------------+-----------------------------------------------------------+
    |             v                                                      |
    |  1. parse args / config / env  (flag > env > config > default)     |
    |  2. log file, RUN_ID (uuidgen | fallback)                         |
    |  3. flock(lock file) -- held? --> fail fast                        |
    |  4. confirm ("type yes" | --yes)                                   |
    |  5. index selection (--index | interactive loop, -m multi)         |
    |     always-exclude: _internaldb audit _metrics _introspection      |
    |                    _configtracker _telemetry (+ --exclude)         |
    |     check_capabilities: rename perms on db/colddb + Splunkd owner  |
    |  6. per index:                                                     |
    |     a. roll hot buckets: splunk _internal call                     |
    |        /data/indexes/<idx>/roll-hot-buckets -method POST           |
    |        then poll <= --roll-wait for hot_v1_* to disappear          |
    |        (timeout -> WARN + proceed)                                 |
    |     b. promote cold: legacy db_/rb_/tb_ dirs colddb/ --mv--> db/   |
    |     c. count legacy buckets (shared is_legacy_bucket predicate)    |
    |  7. splunk stop (splunk user; --as-root: systemctl stop)           |
    |  8. guid = grep guid= etc/instance.cfg                             |
    |  9. per index: rename db_/rb_/tb_ dirs lacking _<guid> --> +_<guid>|
    |     chown only on --as-root AND stray non-splunk dirs detected;    |
    |     standard mode: WARN + skip (renames keep splunk ownership)     |
    | 10. splunk start (--as-root: restore Restart= then systemctl start)|
    | 11. print monitor one-liner + dbinspect SPL; run_end summary       |
    +-------------------------------------------------------------------+
         | every step also writes:
         +---> console   [ts] [LEVEL] msg   (colors on TTY only)
         +---> log file  [ts] [LEVEL] msg   (plain; SOURCE OF TRUTH)
         +---> ingestion (best-effort, never fails the run):
              DEFAULT: splunk add oneshot <tmpfile> -index bucket_roller
                       -sourcetype bucket_roller:cli   (splunk user, no auth)
              OPTIONAL (HEC configured/discovered):
              POST <hec-url>/services/collector/event
              Authorization: Splunk <token>  (3 tries, backoff 1s/2s)
              on failure: spool (<state>/spool/) + WARN + continue

    SAFETY NET: the EXIT trap tracks SPLUNK_STOPPED/SPLUNK_STARTED - any exit
    path after a stop ends with splunk start (systemctl start under --as-root);
    if even that fails, the log says exactly how to start Splunk manually.

    --dry-run short-circuits 6a/6b/7/9/10/11 side effects: only the plan is
    printed; nothing on disk changes and Splunk is never stopped.
```

## Queue + worker bridge (Splunk app)

```
 splunk user (unprivileged)                    splunk user (unprivileged worker)
 +------------------------------+              +---------------------------------+
 | Start Migration view (SWF)   |              | bucket-roller-worker            |
 |   | bucket_roller_queue ...  |   queue/     |   AUTO-SPAWNED one-shot --once  |
 | bucket_roller_queue (CSC)    |--job JSON-->|   (setsid+nohup by enqueue;      |
 | bucket-roller-enqueue        |--spawn----->|    drains, then exits)           |
 |   (ONE enqueue implementation)|             |   1. re-validate job file        |
 +------------------------------+              |   2. flock -> queue->inprogress |
                                               |   3. invoke CLI (--yes, options)|
 state dir (--state-dir,                        |   4. done/|failed/ + state file |
 default <app dir>/state):                      |      + HEC job_start/job_step/  |
   queue/ inprogress/ done/ failed/             |        job_end (job_id +        |
   <job_id>.state.json  (worker.log lives in    |        requested_via)           |
   <app dir>/log/)                              +---------------------------------+
```

- Job schema: `{job_id, created_at, created_by, requested_via: "app"|"cli",
  indexes[], options{dry_run, roll_wait, test_mode, test_buckets,
  test_events, hec_url, hec_token, hec_index, log_file, splunk_home},
  status}`; `job_id = <epoch>-<pid>-<random hex>`
  (no uuidgen). `splunk_home` lets the UI/CLI choose the Splunk base dir per
  job (empty = worker default); `test_mode` queues a seeding job instead of
  a migration (worker re-validates the knobs: bool truthy + 1..50 / 1..10000;
  test-mode job events are tagged `test_mode:true`).
- The worker **re-validates** every job (allowlist: no `_`-prefixed names, no
  system indexes, charset `^[A-Za-z0-9_.\-]+$`; `splunk_home`/`hec_token`
  charset-checked too) — the queue is never trusted blindly. Nothing is
  eval'd; values are JSON-escaped / passed as argv arrays.
- **Token hygiene:** `options.hec_token` may exist in `queue/` files until
  processed (job files are written 0600; keep the state dir 0700/0750
  splunk-owned). The worker BLANKS it before filing into `done/`+`failed/`.
  The CSC deliberately has no `-hec_token` (search history would capture it);
  tokens reach the worker via env/config/auto-discovery only. Ingestion
  itself defaults to on-instance `splunk add oneshot` (no token involved).
- **Overlapping-worker safety:** the worker re-checks the job file under the
  pickup lock (a concurrent worker may have taken it -> skip), and on a
  failed job it probes the migration lock before touching Splunk — if
  another run holds it (possibly mid-rename), Splunk is left alone; that run
  restores it via its own EXIT trap.
- The worker takes the **same flock** as the CLI, but only for the
  queue->inprogress move (the CLI takes the lock itself for the migration).
- The worker is **auto-spawned** by the enqueue (detached: setsid = own
  session/process group + nohup, output to `<app dir>/log/worker.log`) and is
  ONE-SHOT: bounded lock-held retries (`--lock-wait-max` rounds), a quiet-
  period recheck (`--quiet-secs`, two empty rounds => exit), then it exits.
  Nothing stays resident; no systemd/cron.
- **Survival across `splunk stop`** (analysis): setsid means anything
  signalled at splunkd's process group misses the worker, and `splunk stop`
  only shuts down splunkd (Splunk admin manual). CAVEAT (inference + live-
  validation item, docs/app.md): under systemd boot-start, Splunkd.service
  is believed to use `KillMode=mixed` (inference — verify on your instance) —
  once splunkd exits, systemd SIGKILLs ALL remaining processes in the unit's
  CGROUP, and a CSC-spawned worker INHERITS splunkd's cgroup (setsid does not
  move cgroups). If migration + drain outlive `TimeoutStopSec` (the ~360 s
  figure is unverified for a given distro — systemd's own default is 90 s
  unless overridden), the worker CAN die with splunkd.
- **Recovery after such a kill is MANUAL** (nothing self-heals): the CLI
  EXIT trap (Splunk restart) does NOT fire under SIGKILL (untrappable) — it
  does fire for trappable deaths (SIGTERM/SIGHUP/SIGINT etc.) — and NO
  `<job_id>.state.json` exists for the killed job (state files are written
  only at finalization). The job file persists in `inprogress/`:
  requeue + drain manually:
  `mv <app>/state/inprogress/<job>.json <app>/state/queue/ && .../bucket_roller/bin/bucket-roller-worker --once`
  (or re-run the CLI with the job's indexes). SIGKILL mid-rename can leave
  Splunk DOWN until that recovery (the re-drain, or `splunk start`); a
  re-run's `splunk stop` on an already-stopped instance is covered by the
  worker's `ensure_splunk_up` net (live-validation item).
- **No network listener / HTTP service / tunnel / port-forward** anywhere —
  everything is file-based on localhost.

## Test mode (`--test-mode`, v2.4.0)

Seeding-only branch of the CLI for generating legacy-format buckets on a REAL
(test) instance: ingest synthetic events via HEC (`sourcetype=bucket_roller:
testdata`) into an explicitly selected, EXISTING index + `roll-hot-buckets`
per cycle. On a standalone instance Splunk-written buckets have no GUID
suffix — that *is* the legacy format — so the seeded warm dirs are visible to
dbinspect, the app views and the migrator. Online only (no splunk stop/
start), never creates indexes, dry-run prints the plan. The data-flow diagram
above is unchanged: test mode is a CLI-side path that ends after seeding —
the migration itself stays a separate explicit run (app or CLI).

## Event schema (HEC)

One JSON object per log event:

```json
{
  "time": 1733800000,
  "host": "indexer-01",
  "index": "bucket_roller",
  "source": "bucket-roller",
  "sourcetype": "bucket_roller:cli",
  "event": {
    "run_id": "8f1c...uuid...",
    "level": "INFO|WARN|ERROR",
    "action": "run_start|index_selected|roll_hot_buckets|promote_cold|legacy_count|splunk_stop|splunk_start|guid_append|chown|run_end|error|job_start|job_step|job_end|test_seed",
    "index": "<index name or empty>",
    "bucket": "<bucket dir name or empty>",
    "guid": "<instance guid or empty>",
    "message": "human-readable text",
    "job_id": "<queue job id - worker job events; CLI events of app-triggered runs (v2.2.0); omitted otherwise>",
    "requested_via": "app|cli - worker job events; CLI run_start of app-triggered runs (v2.2.0); omitted otherwise"
  }
}
```

v2.2.0 **additive** event keys (older events simply lack them — dashboards
extract with `| spath`, so nothing breaks):

- `run_start`: `operator` (effective user; `SUDO_USER` under sudo),
  `hostname`, `splunk_home`, `tool_version`, `requested_via`, and `job_id`
  on app-triggered runs.
- `guid_append` (per rename): `old_name`, `new_name` (in addition to the
  existing `index`/`bucket`/`guid` keys) — the index alone is then a complete
  record of every bucket rename.
- `run_end`: `legacy_counted`, `renamed`, `skipped` (stringified integers),
  plus a message note that the expected fully-replicated count equals the
  renamed total. The v1 `total_legacy_buckets=` token in the message is kept
  (overview.xml's `rex` depends on it).

Notes:

- Top-level metadata keys (`time`, `host`, `source`, `sourcetype`, `index`)
  are documented HEC event metadata; `index` routes the event into the named
  index **if it is within the token's allowed indexes** (see
  <https://docs.splunk.com/Documentation/Splunk/8.2.12/Data/FormateventsforHTTPEventCollector>).
  Scope the HEC token to the logging index when creating it (Splunk Web →
  Settings → Data → HTTP Event Collector), and the default works without extra
  configuration.
- `event` is a JSON object; the dashboards extract its keys with `| spath`
  (search-time), so no index-time props/transforms are required.
- All string values are JSON-escaped by `json_escape` (backslash, quote, tab,
  CR, LF); index/bucket names cannot inject structure into the payload.
- Events are emitted for: `run_start`, each `index_selected`, every major
  action (`roll_hot_buckets`, `promote_cold`, per-index and total
  `legacy_count`, `splunk_stop`, `guid_append` per rename, `chown`,
  `splunk_start`), a final per-run summary `run_end` (outcome + totals), and
  every `error`.
- The **worker** additionally emits `job_start` / `job_step` / `job_end`
  carrying `job_id` + `requested_via` (keeping `run_id` correlation) for each
  queued job, including a final ERROR `job_end` on failure.

## run_id correlation

- Generated once per run: `uuidgen` when available, else
  `<epoch>-<pid>-<random>-<4 hex bytes>` fallback.
- Printed at start (`run id: ...`) and attached to **every** event of the run,
  so a single Splunk search (`run_id=<id>`) reconstructs the full timeline;
  the Run History dashboard groups events by `run_id`.

## HEC spool & replay (v2.2.0)

HEC lives on the same Splunk instance being migrated, so during the rename
phase (Splunk stopped) delivery *cannot* succeed. Audit events must not
vanish in that window — nor on any delivery failure:

1. **Capture.** While `SPLUNK_STOPPED=1 && SPLUNK_STARTED=0`, events go
   straight to the spool (no delivery attempt, no retry sleeps). Outside the
   stopped window, delivery keeps its 3-attempt policy; after the final
   failure the event is spooled too.
2. **Spool file.** `<log-dir>/bucket_roller.hec-spool/events.ndjson` —
   NDJSON (one JSON object per line), append-only, dir mode 0700 / file mode
   0600 (perms re-tightened on every append; root runs also chown dir/file to
   splunk). `<log-dir>` is the log file's directory — since v2.4.0 the log
   default is `<app dir>/log/bucket_roller.log` (ONE self-contained tool
   folder), so the spool lives at `<app dir>/log/bucket_roller.hec-spool/`.
   The payload never contains the HEC token (the token rides in curl's
   `--config` on stdin, never in the payload). Above 10 MB the CLI WARNs once
   per run. Location: `--hec-spool-dir` / `BUCKET_ROLLER_HEC_SPOOL_DIR`;
   default anchored next to the log file; passing an explicitly empty value
   disables spooling (the file log then stays the only trail).
3. **Drain.** After `splunk start` succeeds on the **normal** path (never
   inside the failure trap's fast path, where HEC must not delay the exit or
   the Splunk restart), every spooled line is re-POSTed; on full success the
   file is truncated. Any failure keeps the file for the next run and WARNs
   with its path. The local file log remains the source of truth in all cases.

Failure modes: spool dir/file not creatable → WARN, event stays in the file
log only; drain with HEC unconfigured on this run → spool kept, WARN with
path; drain partially failing → spool kept (self-heals next run), WARN.

## Failure modes

| Failure | Behavior |
|---|---|
| HEC unreachable / Splunk down | 3 delivery attempts with backoff, then the event is **spooled** (`<log-dir>/bucket_roller.hec-spool/`, see above) and a WARN follows locally; re-POSTed after the next successful `splunk start`. Stopped-window events spool immediately (no retries). The migration never fails because logging is down; the local log file remains the source of truth. |
| Spool undrainable (HEC unconfigured / still failing) | Spool file kept for the next run, WARN with its path; events also remain in the file log. A >10 MB spool WARNs once per run. |
| Partial drain failure | A drain failing part-way keeps the WHOLE spool, so already-accepted events are re-POSTed on the next run (audit duplication). Tolerable by design: spooled events are append-only observations, the local log stays the source of truth. Spool perms (dir 0700 / file 0600) are re-tightened on every append, not just at creation. |
| `curl` not installed | HEC silently skipped (transport is optional); console + file logging unaffected. |
| Lock held by another run | CLI: fail fast before confirmation, clear message, exit 1. Worker (`--once`): a non-blocking migration-lock probe BEFORE pickup (and a post-CLI contention probe that requeues instead of mislabeling) keeps jobs out of `inprogress/` while another run is mid-flight; bounded retry rounds so a job enqueued mid-migration is still drained; if the cap is reached the jobs stay in `queue/` (never lost — a later enqueue or a manual `--once` run drains them). |
| Worker spawn fails / worker killed mid-migration | The job file is already safely in `queue/`/`inprogress/`; the enqueue never fails over a spawn. If the worker dies mid-migration (e.g. systemd cgroup cleanup after `splunk stop` — see bridge section): under SIGKILL the CLI EXIT trap CANNOT fire (it fires for trappable deaths — SIGTERM/SIGHUP/SIGINT etc.) and no state JSON exists — Splunk can stay DOWN until recovery is manual: `mv state/inprogress/<job>.json state/queue/ && bucket-roller-worker --once` (or `splunk start`). |
| Capability check fails (no rename perms, or `--as-root` without actual root) | ERROR event + guidance (run as splunk user / use `sudo --as-root`), exit 1 — before any side effects. |
| GUID missing from instance.cfg | ERROR event + exit 1. The EXIT safety net restarts Splunk (it is stopped before the GUID is read, v1 order preserved), so no renames have occurred yet and the instance comes back up automatically. |
| Command fails mid-run | ERR trap logs ERROR with line + command; EXIT trap **restarts Splunk if a stop happened without a start**, releases the lock, and logs the final summary; exit status propagated. The worker additionally verifies Splunk is up on failed non-dry-run jobs and starts it if not. |
| Hot buckets still present after `--roll-wait` | WARN + proceed (Splunk rolls them on its own schedule; a later run picks them up because the legacy predicate skips suffixed dirs). |
| Stray non-splunk-owned bucket dirs | Standard mode: WARN naming the dirs + skip (renames preserve splunk ownership; migration continues). `--as-root`: chown safety net fixes them. A failed chown never fails the migration. |

Note on the GUID-failure row: v1 stopped Splunk before reading the GUID too;
v2 keeps that order but fails loudly — and the EXIT trap now restores the
service automatically (manual fallback:
`su - splunk /opt/splunk/bin/splunk start`, or `systemctl start` under
`--as-root`). No renames have occurred yet.

## Concurrency

`flock` (non-blocking) on `--lock-file` (default `<app dir>/state/bucket-roller.lock` — a SINGLE location since v2.4.0; the old `/run/lock` +
`/var/lock` fallback pair is gone, and a held lock always fails fast rather
than silently switching files, so mutual exclusion is never dropped). The fd is held for the whole CLI run and released in
the EXIT trap. The worker uses the **same lock file** but holds it only for
the queue→inprogress move (with a bounded `--lock-timeout` wait), so worker
pickup and manual CLI runs serialize without blocking the migration itself.

## Security posture

- **Unprivileged by default:** app, search command, enqueue, worker, and CLI
  all run as the splunk user. Root exists only as the optional `--as-root`
  CLI path for documented edge cases.
- **Root-run auto-chown (v2.4.0):** whenever CLI or worker runs with euid 0
  (sudo, with or without `--as-root`), every artifact the run *creates or
  renames* — log file + dir, HEC spool dir/file, renamed bucket dirs (exactly
  those paths, tracked in `RENAMED_PATHS`), worker state files — is chowned
  to `splunk:splunk`. Best effort: failed chown WARNs, never aborts; missing
  splunk user/group → WARN once + skip. Non-root runs never chown. The
  recursive stray-dir sweep stays `--as-root`-only (untouched trees).
- **No network exposure:** app → queue → worker is file-based on localhost.
  No listener, no HTTP service, no tunnel/port-forward anywhere in the design.
- **Input handling:** index names validated against an allowlist (charset +
  no `_` prefix + no system indexes) at enqueue time and **re-validated by the
  worker**; all values JSON-escaped; argv arrays instead of shell strings;
  nothing is ever eval'd. Config parsing is safe key=value.
- **Defense in depth on failure:** CLI EXIT-trap restart guarantee + worker
  Splunk-up check + per-job state files + best-effort ERROR HEC events.

## Testing strategy

`tests/run-tests.sh` builds a fixture SPLUNK_HOME (instance.cfg with a fixed
GUID; db/colddb trees with legacy, migrated, hot-looking, and non-bucket
entries plus an excludable `_internal`) and verifies: predicate correctness,
listing/exclusion, counting, dry-run immutability (tree diff) + plan output,
rename exactness + idempotence, HEC JSON validity (python3 round-trip of
nasty values), enqueue job-JSON round-trip + allowlist rejection, worker
end-to-end dry-run job (queue→done + state file) and allowlist re-validation,
chown-skip behavior in splunk mode, the EXIT-trap Splunk-restart safety net
(unit level), brand assets + NOTICE presence, shellcheck gate on every shell
script, and XML/conf well-formedness of the app views and command stanzas.

Not runtime-testable here (labeled in docs/app.md): the Splunk Web
dashboard JS (SWF/splunkjs) and the custom search command's behavior *inside*
Splunk — validate those on a live Splunk instance. The bash layers (enqueue,
search-command argv parsing, worker, queue/state files) are fully covered.
