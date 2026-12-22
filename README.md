# bucket_roller

**Version 1.7.0** — Splunk hot-to-warm bucket roll + GUID-append utility for standalone indexer preparation ahead of an indexer-cluster migration, extended with three customer-deliverable proofs (audit log, eventcount parity, replication proof), packaged as a **Splunk app** that ingests the tool's logs/reports into the `bucket_roller` index — ships a **Calaguard-branded UI** that presents the proofs from that index. Since v1.7.0 the Start Migration view has **ONE button** (owner order: "I WANT ONLY ONE BUTTON, AND IT HAS TO DO ALL THE THINGS"): one click captures PRE as your session, renames (detached, survives the restart), and the POST verify runs **automatically** after the restart — parity evidence is **index-resident** (app replacement loses nothing) and **cross-peer replica parity** compares the origin count with each replica indexer's count. Full mode (hot roll + REST parity) is **CLI-only** and **refuses without management credentials** (parity guard). Since v1.4.0 the tool is **root-optional**: it runs with the full root posture as root, or in unprivileged customer mode as the `splunk` user (no sudoers entry required) — see "Running without root (customer mode)".

## Purpose

On a standalone Splunk indexer, `bucket_roller.sh`:

1. interactively lists indexes that still have non-clustered (GUID-less) buckets,
2. rolls hot buckets to warm via the management REST API (`POST /services/data/indexes/<idx>/roll-hot-buckets`; v1.3.2 — session-independent: uses the resolved `SPLUNK_MGMT_*` credentials instead of an interactive splunk CLI session, which a fresh host lacks and every splunkd restart invalidates),
3. microwaves cold buckets (`colddb/db_*` → `db/`),
4. stops Splunk, appends the server GUID to every `db_*`/`rb_*`/`tb_*` bucket directory name, fixes ownership,
5. starts Splunk and prints a replication-monitor command.

`<index>/thaweddb/` (Splunk's restore path for archived/frozen buckets) is **deliberately never touched** — since v1.4.0 the tool runs a detection-only pass there: legacy non-GUID bucket dirs are disclosed as an audit `THAWEDDB_NOTE` WARN (index + count + paths), never renamed or moved.

Version 1.0.0 adds, without changing that flow:

- **Feature A — audit log**: one structured line per mutation in `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller_audit.log` (runtime dir; see "Hardened or custom-SPLUNK_HOME hosts").
- **Feature B — eventcount parity**: dbinspect snapshots before shutdown and after restart; **since v1.4.0 scoped to legacy buckets at PRE** (the bucket directories the run renames — carrying no valid GUID anywhere in the name at PRE — matched POST by `(creationTime, localId)`, the identity that survives GUID rename, so parity is sound while an index stays live); PASS/FAIL comparison; exit code 2 on mismatch (after everything else completed).
- **Feature C — replication proof**: verify every GUID bucket exists on ≥ 2 indexers via the cluster manager (`--verify` mode, plus an optional post-restart check during migration).

## Splunk app packaging (since v1.1.0)

The repository root contains a standard Splunk app directory `bucket_roller/`:

```
bucket_roller/
├── appserver/
│   └── static/
│       ├── bucket_roller_start_migration-1.7.0.js  # Start Migration view logic (v1.7.0 one button)
│       ├── img/    # calaguard-logo-horizontal-on-dark.svg — official logo in the view header bands
│       └── fonts/    # Archivo + JetBrains Mono (SIL OFL) for the UI
├── default/
│   ├── app.conf          # [launcher] version = 1.4.0 (keep in sync with the script)
│   ├── commands.conf     # brstart/brcapture/brverify/brprobe/brpendingcount CSC registration
│   ├── savedsearches.conf # v1.7.0: bucket_roller_auto_verify (automatic post-restart verify) + bucket_roller_peer_eventcount (cross-peer collector)
│   ├── searchbnf.conf    # Search Assistant syntax for the CSC (v1.3.0)
│   ├── data/ui/
│   │   ├── nav/default.xml            # app nav: Overview / Start Migration / Movements / Parity / Replication
│   │   └── views/bucket_roller_*.xml   # the five Simple XML views (4 proofs + start migration)
│   ├── inputs.conf       # monitor inputs for the 5 log/report files -> index=bucket_roller
│   ├── props.conf        # field extraction per sourcetype (REPORT wiring) + TSV _time guard
│   ├── transforms.conf   # extraction regexes (PCRE)
│   └── indexes.conf      # [bucket_roller] index stanza (standalone auto-creates)
├── bin/
│   ├── bucket_roller.sh       # the tool itself (executable; root or unprivileged — v1.4.0)
│   └── bucket_roller_start.py # CSC launcher for the UI (v1.4.0; runs as splunk, direct detached spawn — no sudo)
├── metadata/
│   └── default.meta      # object ACLs (house rule: every app ships one)
└── static/
    ├── appIcon.png / appIcon_2x.png        # Splunk app-list icons, 36x36 / 72x72
    └── appIconAlt.png / appIconAlt_2x.png  # app-menu/nav-bar variant (same tile)
```

The repository root ships `LICENSE` (Apache-2.0, "Copyright 2026 Calaguard" —
identical to the public GitHub repo's license) and `NOTICE` (brand assets
© Calaguard, all rights reserved; fonts SIL OFL 1.1).

### Install

Copy the whole `bucket_roller/` directory to `$SPLUNK_HOME/etc/apps/` on **every
instance that runs the script** (normally the indexer being prepared):

```bash
cp -a bucket_roller /opt/splunk/etc/apps/
chown -R splunk:splunk /opt/splunk/etc/apps/bucket_roller   # if copied as root
```

**Mode bits (v1.5.5, extended v1.6.2).** If you extracted the zip on Windows
(or a macOS GUI unarchiver) or copied files without mode preservation, the
executable bit is lost — run `chmod 755 $SPLUNK_HOME/etc/apps/bucket_roller/bin/*`
before the first run: **both `*.sh` AND `*.py`** (scripted inputs — the
automatic CM poller — exec the `.py` directly via shebang; a flattened
poller never runs, which was a live customer root cause for scheduled
silence). `brstart` refuses non-executable scripts by design ("migration
script not found or not executable"); the ingestion self-test's `script_exec`
preflight row checks every `bin/*.py` and `*.sh` and names this case.

Restart Splunk (or trigger an app reload, e.g.
`POST /services/apps/local/bucket_roller/_reload` on the instance's management
port) so the monitor inputs and the `[bucket_roller]` index stanza take effect.
Lab-verified on Splunk 9.4.16: a freshly copied app dir is not always picked up
by the running splunkd on its own — use the reload endpoint or a restart. Then
run the migration — as root (full posture) or as the `splunk` user (v1.4.0
unprivileged customer mode, see "Running without root") — e.g. from the app's
own `bin/`:

```bash
sudo /opt/splunk/etc/apps/bucket_roller/bin/bucket_roller.sh   # root posture
/opt/splunk/etc/apps/bucket_roller/bin/bucket_roller.sh        # unprivileged (splunk user) — v1.4.0
```

### Log ingestion (no HEC)

Ingestion is by **monitor inputs** on the default file paths — not HEC. The script
stops Splunk mid-run; file-based monitoring buffers naturally and never loses events.
The app monitors:

| File | Sourcetype |
|---|---|
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller.log` | `bucket_roller:log` |
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller_audit.log` | `bucket_roller:audit` |
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller_eventcount_pre.tsv` | `bucket_roller:eventcount` |
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller_eventcount_post.tsv` | `bucket_roller:eventcount` |
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller_replication.tsv` | `bucket_roller:replication` |

All five land in `index=bucket_roller`. The packaged stanzas in
`default/inputs.conf` monitor the standard path (`/opt/splunk/var/log/bucket_roller`,
i.e. `$SPLUNK_HOME/var/log/bucket_roller` with a default install); a non-default
resolved log dir is covered automatically by the tool-generated `local/` override
(see below — nothing to edit by hand).

**Permissions.** Since v1.3.2 all runtime files live under Splunk's own var tree,
not a system log dir. The script (root) creates the dir `0755 splunk:splunk` on
every start and writes the report files `0644` (the lock file stays `0666`), so
the splunk user — which runs the monitor inputs — reads everything by
construction, on hardened hosts included.

### Hardened or custom-SPLUNK_HOME hosts

**Nothing to edit by hand.** Since v1.6.3 the packaged `default/inputs.conf`
monitors **`$SPLUNK_HOME` paths literally** — splunkd expands them per node at
watch time (lab-proven on Splunk 9.4.16 at `/u01/splunk`: a literal
`[monitor://$SPLUNK_HOME/var/log/...]` stanza ingested from the expanded path
with no restart; evidence `rehearsal-evidence/142-path-expansion-proof.txt`).
The old packaged-`/opt` trap class on custom homes is gone. The tool resolves
its log dir (env override `BUCKET_ROLLER_LOG_DIR`, else
`$SPLUNK_HOME/var/log/bucket_roller`) and regenerates
`$SPLUNK_HOME/etc/apps/bucket_roller/local/inputs.conf` **only when that
override moves the dir** — with the same 8 monitor stanzas pointed at the
resolved dir (same filenames, sourcetypes and index). The write is
**idempotent**: byte-identical content is skipped (mtime preserved), so the
probe's `monitor_runtime` staleness heuristic only WARNs on genuine changes
(it additionally tolerates mtime-only changes whose sha256 matches the
content-hash marker under `var/lib/bucket-roller/`). `BUCKET_ROLLER_LOG_DIR`
may point at any splunk-readable location (mounted volume etc.) and the
override follows it. The `local/` file is tool-managed; app redeploys may
safely wipe it (the next run recreates it). When the resolved dir IS the
node's own default, no `local/` file is written — and a stale tool-generated
one left over from an earlier run with a different dir is removed
automatically.

**Stray `/opt/splunk` dirs on non-default homes:** pre-v1.6.3 packaged stanzas
monitored hard-coded `/opt/splunk` paths, and splunkd auto-creates monitored
directories — an empty `/opt/splunk/var/log/bucket_roller` tree on a `/u01`
node is that artifact, harmless, and stops growing once v1.6.3 loads (the
probe's `monitor_stanza` row explains it).

**Why the runtime dir lives under `$SPLUNK_HOME/var/log`:** the monitor inputs
run as the splunk user, which on hardened hosts often cannot read system log
dirs — under Splunk's own var tree the dir is splunk-owned by construction. The
location also survives `etc/apps` redeploys (runtime files never live under
`etc/apps`), and because it is plain file-based monitoring the ingestion is
lossless across the splunkd-down window mid-run (monitor inputs buffer; no
events are dropped when the script stops Splunk).

**Indexer-cluster note.** Bundled distribution via the cluster manager is the
STANDARD post-join path for this app. Pre-join, the app is installed per-instance
on the indexer being prepared: the tool logs to `$SPLUNK_HOME/var/log/bucket_roller`
and the monitor stanzas come from the packaged app. Post-join, the CM distributes
the app as a bundle; on peers the bundle contents live in
`$SPLUNK_HOME/etc/peer-apps` and overwrite only the peer's previous bundle there —
`etc/apps` is untouched, so the tool's per-instance override at
`$SPLUNK_HOME/etc/apps/bucket_roller/local/inputs.conf` survives every bundle push.
Peer configuration-file precedence (admin manual: peer-apps/local > system/local >
apps/local > peer-apps/default > apps/default) puts the override above the bundled
defaults for identical keys; differently-named stanzas coexist, and the packaged
stanza is a no-op whenever an override is active (the tool writes to exactly one
resolved dir), so there is no duplicate ingestion in any combination. The bundled
app copy is the shipped repo tip, so `bin/`, the CSC and the views behave
identically from `peer-apps`.

### Version sync (house rule)

`bucket_roller/default/app.conf` `[launcher] version` and `VERSION=` in
`bucket_roller/bin/bucket_roller.sh` are the app-vs-tool version pair. **Bump both
together** on every change; the script's `VERSION` is the single source of truth for
the tool, and `app.conf` mirrors it for Splunk's app inventory. The running version
is answerable without digging through git:

- `app.conf [launcher] version` — served by `/services/apps/local/bucket_roller`
  (Splunk's app inventory; the "health/status endpoint" for this app).
- `VERSION=` in `bin/bucket_roller.sh`, `bin/bucket_roller_start.py`,
  `bin/bucket_roller_capture.py`, `bin/bucket_roller_verify.py` — every shipped
  component carries it; the RUN audit line reports it per run and the Overview
  view renders it ("tool version" column + latest-RUN panel).
- Every app view footer (`bucket_roller app vX.Y.Z`) — visible in the UI.
- The three view-JS filenames + their `script=` attributes
  (`bucket_roller_<view>-X.Y.Z.js`, v1.6.3 cache-bust): the browser URL is
  unique per app version, so a stale cached JS can never run against new
  markup. Query strings on `script=` are silently rejected by Splunk 9.4
  (lab-proven; evidence `rehearsal-evidence/143-cache-bust-proof.txt`) —
  bump the filename suffix with every release.

### Clustered environments (index creation)

On an indexer cluster, index configuration is owned by the **cluster manager** node;
a stanza placed only in this app on a peer is not the supported route. For clustered
environments:

1. On the CM, add the `[bucket_roller]` stanza to an indexes app that is deployed to
   peers (e.g. `manager-apps/<indexes-app>/default/indexes.conf`).
2. Apply: `splunk apply cluster-bundle` (as the Splunk admin user on the CM).
3. Wait for peers to pick up the bundle, then verify on each peer:
   `curl -k -u admin:<pass> https://<peer>:8089/services/data/indexes/bucket_roller`

This exact procedure is proven in the lab (indexes `bucket_roller`,
`bucket_roller_snapshot` and `br_fixtures` were created this way).

### Proof searches (index=bucket_roller)

```text
-- every bucket movement / change (audit trail), newest first
index=bucket_roller sourcetype=bucket_roller:audit
| eval when=strftime(audit_epoch,"%Y-%m-%d %H:%M:%S")
| table when action target_index detail

-- eventcount parity: pre vs post grand totals + per-index rows
index=bucket_roller sourcetype=bucket_roller:eventcount row_type=TOTAL
| table source ec_eventCount

-- replication verdicts (PASS/FAIL per GUID bucket) + summary line
index=bucket_roller sourcetype=bucket_roller:replication rp_verdict=*
| table rp_index rp_bucketId rp_hosts rp_host_list rp_verdict
```

## UI — customer proofs dashboard (v1.2.0)

The app ships five proof views + one action view (app nav → bucket_roller). The five
proof views read `index=bucket_roller` only, all scoped to the **latest run** (the
newest `RUN` audit line defines the boundary; TSV snapshots are scoped by their
newest header per side); v1.5.0 adds the **CM Proof** view (session-mode replication
proof — user-session queries, no credentials):

| View | Shows |
|---|---|
| **Overview** (`bucket_roller_overview`) | Three verdict tiles for the latest run — MOVEMENTS (count of `COLD_TO_WARM` + `GUID_RENAME` audit events), PARITY (worst of the run's `PARITY` audit verdicts: PASS / PENDING / FAIL), REPLICATION (summary line: checked / pass / fail, or PENDING) — every tile row-guaranteed (empty window renders an honest `NO DATA`, never a blank panel), plus a **Run summary** row (start/end + duration, mode, privilege posture, tool version, indexes, buckets moved, parity delta, replication, WARN+ERROR count) and the latest-run table (start time, **tool version from the audit RUN line**, mode). |
| **Movements** (`bucket_roller_movements`) | Every bucket movement of the latest run (`audit_iso`, action, target_index, detail), filterable by action and index. Since v1.4.0 it also lists the per-bucket `PARITY_DETAIL` audit statement rows (same filters; the Overview MOVEMENTS tile still counts `COLD_TO_WARM` + `GUID_RENAME` only — a movement counter, not a row count). |
| **Parity** (`bucket_roller_parity`) | Per-index PRE vs POST event counts + delta + verdict from the latest run's `bucket_roller:eventcount` rows (`ec_*` fields; PRE/POST told apart by `source`; `row_type` TOTAL/PENDING handled). **Scoped to legacy buckets at PRE (v1.4.0)**: the run renames exactly the bucket directories that carried NO valid GUID anywhere in the name at PRE (`ec_pre_legacy=1` on the PRE rows) and only those are compared — matched by `(ec_creationTime, ec_localId)`, hot-at-PRE and new POST buckets excluded, so the delta is sound on live indexes; pre-v1.4.0 rows (no `ec_pre_legacy`) fall back to whole-index comparison. A **per-bucket pairwise panel** lists every legacy bucket individually: PRE vs POST count + verdict MATCH / MISMATCH (delta) / MISSING@POST. A **per-bucket parity audit statement panel** (v1.4.0, after the pairwise panel) renders the tool's own `PARITY_DETAIL` audit rows — Time | Index | PRE bucket | PRE count | POST bucket | POST count | Verdict | Detail (verbatim): the detail string itself carries both directory names, so already-indexed data renders without re-ingestion (no `ec_*`/TSV parsing). A pending-aware **GRAND TOTAL** row compares only indexes numeric on both sides — the tool's own semantics. |
| **Replication** (`bucket_roller_replication`) | Summary (checked / pass / fail from the `# summary` line, or the PENDING reason) + per-bucket `rp_verdict` table (index, guid, bucketId, hosts, host_list). v1.5.0: a session-mode run audits `REPLICATION … SKIPPED session-mode` — the Overview tiles render it as SKIPPED and name this view as the proof path. v1.6.2: rows scope to the NEWEST proof evidence across sources (latest proof header — shell run or automatic CM poll — and the RUN boundary, whichever is newer), so an older shell PENDING can never mask newer poller verdicts. v1.6.4: rows filter on the `rp_scope` provenance field (pre-1.6.4 all-cluster rows can never render) AND intersect the audit-derived migrated-index set; the **Run dropdown** selects any recorded run. |
| **CM Proof** (`bucket_roller_cm_proof`, v1.5.0) | The session-mode replication proof: the exact user-session queries to run on the cluster MANAGER (`\| rest /services/cluster/master/buckets …` — one row per clustered bucket with replica count + ≥2 verdict) and on any cluster member (peer-side `\| rest /services/cluster/peer/buckets …` — cluster-ack semantics, honest about what members cannot measure), plus screenshot guidance and a panel rendering any census-style placement rows already present in index=bucket_roller. v1.6.0: a **live counter panel** over `bucket_roller:cm_counter` fills automatically every 5 minutes when a CM credential is stored (CM Setup); the paste queries remain the zero-credential fallback. v1.6.2: a **Poll CM now** button (one detached poll, watched verdict) and four distinct empty/pending states — NOT CONFIGURED / PENDING / WARN(+reason) / RESTART NEEDED — instead of an ambiguous "no automatic poll yet". v1.6.3: the counter is the **frozen PRE proof set** of this node's session runs (new buckets excluded; NO MIGRATION SCOPE state when empty) + a separate **Live cluster census (not a migration proof)** panel filled only with `br_scope=all`. v1.6.4: the counter covers the **audit-evidenced indexes** on this node (run files enrich the frozen PRE set; instance-GUID identity without them; NO MIGRATION EVIDENCE state when the audit is empty), filters on `cc_scope`, and carries the **Run dropdown**. |
| **CM Setup** (`bucket_roller_cm_setup`, v1.6.0) | Opt-in credential form: CM base URL (`https://host:8089`), username, password → saved through Splunk's native `storage/passwords` (encrypted by splunkd itself, `$7$` ciphertext at rest). The password is write-only — never displayed again, never logged, never in a URL. Save / masked status (`user@host`) / Clear; admin-only. Without a stored credential the app behaves exactly as before. v1.6.2: save reports storage AND an immediate live connection verdict; **Test connection** and **Poll CM now** buttons; four-state status (not-configured / pending / ok / warn-fail+reason, plus restart-needed when inputs.conf is newer than splunkd's start). |

**Run selector (v1.6.4, owner order "WHY IS EVERYTHING ONLY THE LATEST RUN?
GIVE ME THE CHOICE"):** Overview, Movements, Parity, Replication and CM Proof
carry a **Run dropdown** (`<form>` root + `<fieldset submitButton="false">`,
`searchWhenChanged=true`; lab-proven that `script=` JS still executes on a
form root WITH a fieldset — evidence
`rehearsal-evidence/165-form-vs-dashboard-verdict.txt`). Options: **Latest
run** (default — the unchanged newest-evidence window), **All runs** (union,
all time), and one option per run — audit `RUN`/`SESSION_RUN` boundaries
paired consecutively (the open last run ends at `now`; a shell RUN boundary
within 120 s before a session `run_id` is absorbed into it) UNION row-level
run provenance (`rp_run`/`cc_run`). The `<change>` handler sets
`run_earliest`/`run_latest` from `$row.*$`; `run_tok` is the dropdown's native
token; panels take their time window from the tokens. A concrete selection additionally filters rows
carrying `rp_run`/`cc_run` to that id — rows without a run id (old format,
`multi`, `-`) are scoped by the run's time window alone. A concrete selection
anchors the NEWEST scope-carrying proof header WITHIN the run's window (one
poll's report, never duplicate polls); All runs renders the deduped union
(latest verdict per bucket). The v1.6.4
scope-field filters stay under EVERY selection: old all-cluster rows never
render in the proof panels; the live census panel follows only the time
window. On Overview, All runs renders one run-summary row per run and the
Displayed run(s) panel becomes the run timeline.

Design rules baked in:

- **Honest empty states** — a proof with no data shows what is missing and exactly how
  to produce it (run `bucket_roller/bin/bucket_roller.sh` on the indexer — root or
  unprivileged, v1.4.0;
  `--mgmt-user/--mgmt-pass` for parity, `--cm-host/--cm-user/--cm-pass` for
  replication). Never a wall of zeros.
- **Brand** — Calaguard tokens only: aubergine `#3a1030` header bands, snow ground,
  granite `#1e0f1c`/`#5f5360` text, hairlines `#e3d8e0`, success green `#1d7348` for
  PASS, Swiss red `#d8232a` reserved for FAIL verdicts, grey for PENDING. Archivo +
  JetBrains Mono are embedded (`appserver/static/fonts/`, SIL OFL) with the brand's
  system-stack fallback. Every view carries the lowercase `calaguard` wordmark footer
  with the app version; the Overview additionally shows the tool version that produced
  the latest run (from audit data — they can differ, and that is visible on purpose).
  The header bands carry the official on-dark horizontal logo
  (`appserver/static/img/calaguard-logo-horizontal-on-dark.svg`, Brand Book: white
  ring + wordmark, red mountains — never recoloured); the Splunk app-list/menu icons
  are the `calaguard-app-icon` tile (`static/appIcon*.png`, aubergine tile, no
  recolouring).
- **Version visibility** — app version in every footer (`[launcher] version`, house-rule
  sync with `VERSION=` in the script); running-version question answerable from the UI.

The view SPLs are plain `index=bucket_roller` searches (no custom commands,
`earliest=-30d@d`); the examples in "Proof searches" above are their cores. The v1.3.0
**Start Migration** view is the app's one action view (custom command + live timeline) —
see the next section.

## Start migration from the UI (v1.3.0)

The app nav carries **Start Migration** (`bucket_roller_start_migration`) as the app's
action view: a **single-select** candidate list (radio inputs — v1.6.3, owner
order after the multi-index truncation incident: **one index per run by
design**; selecting a second index MOVES the selection) populated from a local
`| dbinspect` search (distinct indexes minus the always-exclude set; the count
per index is the legacy-bucket directories — `db_*`/`rb_*`/`tb_*` **without** a
GUID suffix — that is what a run would touch). Stage further indexes
sequentially by volume — proofs are frozen per-run sets, and the SERVER
enforces the rule too (`brstart mode=session` / `brcapture` refuse multi-index
argv), ONE red CTA, and a live audit timeline of the latest run below (auto-refresh
30 s; honest empty states: "no run yet" / actions appear as they happen — never a wall
of zeros). **v1.7.0 ONE BUTTON** (owner order: *"I WANT ONLY ONE BUTTON, AND IT
HAS TO DO ALL THE THINGS"*): the view has EXACTLY ONE action button —
*Migrate selected index — capture, rename, verify*. One click orchestrates the
whole zero-credential session flow: PRE capture as your session → detached
session rename (the server restarts ~a minute; the run survives it) → the POST
verify runs **AUTOMATICALLY** after the restart (saved search
`bucket_roller_auto_verify`, every 5 min, zero credentials) → verdict + proofs
render here while the page watches (honest window messaging: "server
restarting" → "server is back — verify runs on the next scheduler tick" →
verdict PASS/FAIL with tallies). No second click. The old full-mode dispatch
and the two session step buttons are GONE from the UI: full mode is CLI-only
(and refuses without management credentials — see "Full mode is CLI-only"
below); the session steps are SPL fallback TEXT. Brand rule kept: the red CTA
stays the view's ONE accent.

How it works (v1.7.0 one-button flow):

- The ONE CTA dispatches, in the logged-in user's session (same-origin Splunk
  REST: `POST /en-US/splunkd/__raw/servicesNS/nobody/bucket_roller/search/jobs`
  — `nobody` = the documented shared-app namespace; poll `dispatchState`, read
  `results`):
  1. **capture** — the v1.4.0 dbinspect pipeline → `brcapture indexes=<idx>
     run_id=<rid>` → `| collect index=bucket_roller sourcetype=bucket_roller:eventcount`
     (PRE rows are INDEX-RESIDENT: `phase=PRE`, `run_id`); the run file stays as
     the discovery cache. The page confirms the capture through the index when
     `collect` consumes the rows.
  2. **rename** — `| brstart indexes=<idx> mode=session`: the CSC validates,
     refuses on lock/prerequisite problems and spawns `bucket_roller.sh
     --session` detached (`setsid + nohup … >>bucket_roller_launcher.log 2>&1 &`),
     which survives the splunkd restart by design. The status line
     (`launched: …` / `refused: …`) is displayed; if splunkd is already in the
     restart window the status may be unavailable — the page says so honestly
     and keeps watching (the spawn survives it).
  3. **watch** — the page polls the audit index for THIS run_id's
     `SPLUNK_START` / `SESSION_VERIFY` / `AUTO_VERIFY_STALE` lines (15 s
     cadence, ~30 min budget) and renders the verdict when the automatic
     verify lands. A reload/reconnect during the restart window resumes the
     watch from sessionStorage — the transaction is never lost. Budget
     exhausted = an honest named timeout with the manual fallback, never a
     fake PASS.
- If JavaScript cannot run in the view, SPL fallback anchors/text below
  perform the same three steps (capture macro, rename anchor, automatic
  verify + manual fallback macro).

### Prerequisites (one-time, per instance)

1. **sudoers — OPTIONAL (v1.4.0).** The UI launcher spawns the script directly as
   the `splunk` user; no sudoers entry is required. Unprivileged mode downgrades
   root-posture steps with `CHOWN_WARN` audit lines (see "Running without root
   (customer mode)"). Only add a NOPASSWD line if you deliberately want the FULL
   root posture from the UI — then the script's root path runs exactly as before:

   ```
   splunk ALL=(root) NOPASSWD: /opt/splunk/etc/apps/bucket_roller/bin/bucket_roller.sh
   ```

   (v1.4.0 note: the launcher no longer uses `sudo -n` at all — this line alone
   does not switch the UI launch to root; run the CLI with `sudo` for root posture.)

2. **Launcher log** — the detached run's console output is appended to
   `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller_launcher.log`, OUTSIDE the app
   dir (house lesson: runtime files under `etc/apps` are wiped on redeploy) and
   under Splunk's own var tree so the splunk user can write it by construction.
   **No manual step (v1.3.2):** the runtime dir is splunk-owned (`0755`) and the
   tool creates it itself — the CSC creates the dir when missing, the script
   fixes ownership on every start (root posture) or warns with the fix command
   (unprivileged mode).

If a prerequisite is missing the CSC refuses with the exact reason — never silently.

### Safety notes

- **The script STOPS Splunk mid-run** (GUID-rename phase) and starts it again. The
  detached spawn is designed to survive that window: a lab rehearsal on this product's
  legacy line proved a UI-launched run survived the 42 s splunkd-down window.
  **Inference, not yet live-verified for this app:** whether the detached child also
  survives systemd-cgroup teardown when splunkd itself is restarted under systemd —
  verify on your install before relying on it there.
- **One run at a time.** The script holds a whole-run lock (`flock` on
  `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller.lock`, override `BUCKET_ROLLER_LOCK`) for its entire run; the
  CSC tests the same lock and refuses a second start. Overlapping starts are impossible:
  the script's own `flock -n` is the authority (a lost race exits 1 into the launcher log).
- **The CLI remains the fallback.** Everything the UI does is available from the
  shell: `<app>/bin/bucket_roller.sh --yes --indexes web,os` is the exact command
  the launcher spawns (v1.4.0: directly, as the current user — prefix with
  `sudo` only when the full root posture is wanted).
- Take a backup or snapshot first if the instance holds data you cannot recreate —
  bucket-directory renames have no built-in undo.

### Ingestion self-test (v1.5.0)

A migration's proofs (Movements / Parity / Replication) read the tool's
`bucket_roller_audit.log` through `index=bucket_roller`. That path has a classic
customer trap: on a peer whose `SPLUNK_HOME` is **not** `/opt/splunk` (e.g.
`/u01/splunk`), the shipped `default/inputs.conf` still monitors the packaged
`/opt/splunk/var/log/bucket_roller/*` — a path that does not exist there — so
audit lines are written but **never ingested**. The tool's self-heal regenerates
`local/inputs.conf` for the resolved dir, but only when the script RUNS; and it
is not even guaranteed the `bucket_roller` INDEX definition reached the peer via
the CM bundle.

`| brprobe` from any search proves and repairs the whole path with ZERO
credentials before you trust a run. (v1.7.0: the old **Test ingestion now**
button was REMOVED from the Start Migration view — the view has exactly ONE
action button; the self-test stays available as SPL.) It runs as the splunk
user under splunkd (no network call, no
credential, no sudo) and surfaces each preflight check as its own honest result
row (`check,status,detail`, with the exact fix command on FAIL):

| Check | What it proves / repairs |
|---|---|
| `log_dir` | the resolved `LOG_DIR` (`BUCKET_ROLLER_LOG_DIR` override or `$SPLUNK_HOME/var/log/bucket_roller`) exists and is writable by the splunk user — created if needed |
| `inputs_conf` | when the resolved dir ≠ the packaged default, regenerates `local/inputs.conf` through the tool's **shared** generation path (`bucket_roller.sh --write-inputs-only` → `write_inputs_override` — one copy of the logic, no divergent duplicate); mirrors the self-heal removal when resolved dir == default |
| `index_defined` | index `bucket_roller` is defined on THIS node (`splunk btool indexes list bucket_roller` — btool reads conf files, no auth); missing → the CM-bundle-propagation hint |
| `monitor_stanza` | the effective monitor config (`splunk btool inputs list`) points at the resolved dir; a stale `/opt/splunk` path while the resolved dir differs is named, with the lab-**VERIFIED** reload truth (p1, Splunk 9.4.16, gate G4: a running splunkd does **NOT** pick up regenerated monitor stanzas — the new path went un-ingested for 8+ min; **restart splunkd** to force the reload; after the restart, search visibility can lag the write by a variable amount on a sparse/idle index — hot-bucket flush cycling, observed up to ~300 s (window ~240 s) — wait and re-run) |

It then writes ONE `INGEST_PROBE` audit line through the EXACT `audit()` writer
path real runs use (same `bucket_roller_audit.log`, same
`epoch|ISO|ACTION|index|detail` format, sourcetype `bucket_roller:audit`) with a
unique marker (epoch + random + node GUID). The line can NEVER be confused with
a run: every view's run boundary is an EXACT `action=="RUN"` match (grep-verified
across all five views) and `INGEST_PROBE` contains no `RUN` substring — it
surfaces only via the dedicated self-test search. The UI then confirms, in the
LOGGED-IN USER'S SESSION, that the marker reached `index=bucket_roller`
(bounded ~240 s auto-rechecks for monitor latency — the window was 30 s until the
p1 lab (gate G3/G4, 2026-12-21) showed search visibility on a sparse/idle
index lags the write by a variable amount (hot-bucket flush cycling, observed
up to ~300 s), which made the short window false-alarm; the confirmation SPL
also names every field it consumes in a final `fields` clause — lab-verified:
Splunk's optimizer materializes an extracted field only where the SPL
references it, so an unnamed consumed field silently never matches): PASS shows
`_time`/`host`/`sourcetype`/`marker`; FAIL names the failing preflight check and
its fix. SPL fallback: `| brprobe`, then
`index=bucket_roller sourcetype=bucket_roller:audit action=INGEST_PROBE`.

## Running without root (customer mode) — v1.4.0

Customer constraint: the operator **cannot sudo / authenticate as root** on
customer indexers. v1.4.0 makes root OPTIONAL: the script auto-detects the mode
at startup (`EUID`).

- **Root mode (`EUID == 0`)** — EXACTLY the historical behavior: full root
  posture, ownership fixes applied, audit output byte-identical to v1.3.2.
- **Unprivileged mode (any other user, typically `splunk`)** — the run does NOT
  exit. Startup logs `running unprivileged as <user>; root-posture steps
  downgrade` and audits a `MODE` line (`unprivileged user=<u>`) right after the
  `RUN` line. Every ownership step downgrades (table below) with the exact admin
  fix command in a `WARNING` + `CHOWN_WARN` audit line — **a WARN never aborts
  the run**. The migration itself (roll-hot, cold-to-warm, GUID rename, stop/
  start, parity, replication proof) is unchanged and complete.

One hard exception: if the log dir **exists and is not writable** by the
unprivileged user, the run refuses with `exit 1` naming the fix command — the
app's monitor stanzas cannot index from a directory the splunk user cannot
write, so there is nothing honest to downgrade there.

Splunk control (`splunk stop` / `splunk start`) runs directly when the
unprivileged user IS `splunk` (the normal customer case); any other unprivileged
user keeps the historical `su - splunk` path, which fails honestly — such a user
cannot drive splunkd without root.

### Posture differences (root vs unprivileged)

| Step | Root mode (v1.3.2 behavior, unchanged) | Unprivileged mode (v1.4.0) |
|---|---|---|
| Log dir ownership (`$SPLUNK_HOME/var/log/bucket_roller`) | `chown splunk:splunk` on every start | owner already splunk → skip; else `CHOWN_WARN` + fix command, run continues; **not writable at all → ERROR exit 1** |
| Index dirs after GUID rename (`$SPLUNK_DB/<idx>`) | `chown -R splunk:splunk` + audit `CHOWN` / `CHOWN_ERROR` | owner already splunk → skip; else `CHOWN_WARN` + fix command, run continues |
| Self-heal `local/inputs.conf` override (non-default log dir only) | created `root:root` 0644 | created splunk-owned 0644 (downgrade noted in the same log line) |
| Credential file `/etc/bucket-roller.conf` | root-owned 0600 (classic posture) | may be unreadable → WARNING (path+owner+mode+fix) and fall through to `$SPLUNK_HOME/var/lib/bucket-roller/credentials.conf` (splunk-writable, 0700 dir / 0600 file, script-created) |
| Audit `RUN` line | `version=… mode=… pid=…` (unchanged) | identical format + a `MODE` line right after it |
| sudoers entry for the UI | optional, historical posture | **not required** — the launcher spawns directly as `splunk` |

### Setup checklist (customer mode, no root anywhere)

1. App installed as usual (whoever packaged/installed it — e.g. via CM bundle or
   an admin's deploy; the splunk user only needs to READ it).
2. Credentials (optional but recommended for the proofs): as the `splunk` user,
   `install -m 600 /dev/null $SPLUNK_HOME/var/lib/bucket-roller/credentials.conf`
   and add the keys (see "Credential file(s)" above).
3. Start from the UI (Start Migration view) or CLI:
   `$SPLUNK_HOME/etc/apps/bucket_roller/bin/bucket_roller.sh --yes --indexes web,os`.
4. When an admin with root becomes available, the fix commands in the
   `CHOWN_WARN` audit lines restore the full root posture (they are exact,
   copy-pasteable).

## Session mode — zero credentials (v1.5.0)

Customer hard constraint: **migration verification with ZERO credentials** — no
credential files, no password env vars, no password CLI flags in the UI flow.
v1.5.0 makes the whole PRE → rename → verify cycle run as the **logged-in Splunk
user's session**: every search step is a normal search pipeline (`| dbinspect`
executes server-side AS THAT USER), so nothing ever needs a password.

The three commands:

| Step | Command | What it does |
|---|---|---|
| PRE capture | `\| brcapture indexes=<idx> [run_id=<id>]` | consumes the dbinspect rows on stdin, writes them to the run file `$SPLUNK_HOME/var/lib/bucket-roller/runs/<run_id>.tsv` (0600, splunk-writable — the discovery cache), re-emits them enriched so a trailing `\| collect index=bucket_roller sourcetype=bucket_roller:eventcount` indexes them as **`phase=PRE` with `run_id`** (v1.7.0 index-resident parity; pre-1.7.0 rows used `session_snapshot` and still render — read-only back-compat). `run_id` is optional (generated `run_<UTCts>` when absent); the UI passes its own so the status poll can name it. **v1.6.3:** ONE index per run (multi-index argv refused); `maxinputs=0` (unlimited — the old 5000 cap silently truncated the pipeline); a requested index with 0 PRE rows emits a WARN row + `SESSION_CAPTURE_WARN` audit, and the run header records `captured_indexes=` |
| Rename | `\| brstart indexes=<idx> mode=session` | spawns `bucket_roller.sh --session` detached (v1.6.3: multi-index `mode=session` refused server-side — one index per run) — rename-only half: no REST, no credential resolution, no hot roll (`ROLL_HOT_SKIPPED_SESSION` audited), usual audited renames + splunkd stop/restart; discovers/marks the session run files (`# phase=RENAMED`) itself. **v1.7.0:** `mode=full` REFUSES before any spawn without local management credentials (parity guard — see "Full mode is CLI-only" below); `mode=session` is unchanged |
| POST verify | `\| brverify indexes=<csv> [run_id=<id>]` — or **`\| brverify indexes=auto`** (v1.7.0 automatic entry point) | consumes the POST dbinspect rows, auto-discovers the run to verify (`indexes=<csv>`: latest INCOMPLETE run for those indexes; `indexes=auto`: the latest RENAMED-unverified run — refuses cheaply, before reading stdin, when nothing is pending), compares PRE vs POST per bucket and writes `PARITY_DETAIL` lines in v1.4.0's exact format to the audit log (→ index=bucket_roller → the Movements/Parity views render them unchanged), per-index `PARITY` + `PARITY TOTAL` aggregates + a `SESSION_VERIFY` summary; marks the run `# phase=VERIFIED` (idempotent — a verified run is never re-verified). **v1.7.0 output contract (additive):** verdict rows keep the v1.4.0 8-column shape and gain TWO trailing columns — `run_id` + `phase=VERDICT`; AFTER them, the POST dbinspect rows of the run's indexes are re-emitted as `phase=POST` echo rows (identity in detail). The canonical tail collects BOTH into the index (`appendpipe [| where phase="POST" \| collect index=bucket_roller sourcetype=bucket_roller:eventcount] \| where phase="VERDICT" \| collect index=bucket_roller sourcetype=bucket_roller:parity`) — PRE/POST/verdicts are INDEX-RESIDENT. **v1.6.3:** a run whose requested indexes (header `indexes=`) include an index with ZERO PRE rows verdicts **FAIL with reason partial-capture** — never PASS on a captured subset |

Full pipelines (the exact v1.4.0 dbinspect query as a pipeline; `rec_index` rides
along because `collect` renames a result field named `index` on metadata collision).
v1.7.0: both tails collect the proofs into the index — PRE as
`bucket_roller:eventcount phase=PRE`, POST echoes as `phase=POST`, verdicts as
`bucket_roller:parity` (index-resident; the macros `` `br_capture(<idx>,<run_id>)` ``
/ `` `br_verify(<idx>)` `` expand to exactly these minus the leading `| `):

```
| dbinspect index=web
| eval local=replace(bucketId,"^[^~]+~([0-9]+)~.*","\\1")
| eval rec_index=mvindex(split(bucketId,"~"),0)
| table rec_index,bucketId,startEpoch,local,eventCount,state,path
| brcapture indexes=web
| collect index=bucket_roller sourcetype=bucket_roller:eventcount
```

```
| dbinspect index=web
| eval local=replace(bucketId,"^[^~]+~([0-9]+)~.*","\\1")
| eval rec_index=mvindex(split(bucketId,"~"),0)
| table rec_index,bucketId,startEpoch,local,eventCount,state,path
| brverify indexes=web
| appendpipe [| where phase="POST" | collect index=bucket_roller sourcetype=bucket_roller:eventcount]
| where phase="VERDICT" | collect index=bucket_roller sourcetype=bucket_roller:parity
```

(The automatic verify dispatches the same shape with `indexes=auto` over
`dbinspect index=*` — saved search `bucket_roller_auto_verify`, gated by the
cheap `brpendingcount` file scan.)

**Verdict rules.** Scope = legacy-at-PRE buckets (`pre_legacy=1`), matched POST by
`(creationTime, localId)` — the identity pair that survives GUID_RENAME. Warm/cold
legacy buckets: exact eventcount equality REQUIRED → `MATCH` / `MISMATCH` /
`MISSING`. Legacy **HOT** buckets (state hot/active at PRE): verdict `NOTE` with
pre/post/delta — **never FAIL** (their counts may legitimately grow between PRE
capture and the splunkd stop; session mode never rolls hot). **v1.6.3
partial-capture guard:** if the run file's requested indexes (header
`indexes=`) include an index with ZERO PRE rows, the verdict is **FAIL with
reason partial-capture** — the rename half is filesystem-per-index, so a
truncated capture (the pre-v1.6.3 `maxinputs=5000` incident) could rename an
index that had no proofs; a captured subset can never read as PASS.

**Run files.** `$SPLUNK_HOME/var/lib/bucket-roller/runs/<run_id>.tsv` — dir 0700,
files 0600, splunk-writable, OUTSIDE the app dir (runtime files under `etc/apps`
are wiped on redeploy). Layout: a `# bucket_roller session run v<ver> run_id=<R>
phase=PRE indexes=<csv> created=<iso> captured_indexes=<csv>` header
(v1.6.3: `captured_indexes` = the indexes that actually contributed rows), a
column-comment line, then 8-column
TSV rows (the v1.4.0 eventcount layout: index, bucketId, eventCount, creationTime,
localId, bucketState, pre_legacy, dirName). Phase markers are appended comment
lines: `# phase=RENAMED …` (the `--session` run) and `# phase=VERIFIED …`
(brverify — the run is then COMPLETE; discovery skips it). Override the directory
with `BUCKET_ROLLER_RUNS_DIR`.

**UI one-button transaction (v1.7.0).** The single red CTA remembers its
single-index selection + run_id (sessionStorage, surviving the restart-window
reconnect/reload) and then WATCHES for the automatic verdict — the verify that
used to be a manual step 2 is now the scheduler's job. The rename consumes the
selected index's legacy bucket dirs, so after the click the index legitimately
leaves the candidate list (p1 lab truth, gate G2) — expected, not data loss;
the watch names the run from its stored selection. v1.6.3: the list is
single-select (radio) — one index per run by design, enforced server-side as
well.

**CM replication proof.** Session mode ships zero credentials, so the in-run CM
proof (Feature C, which needs CM_* credentials) is **skipped by design** — the run
audits one `REPLICATION` line naming the path. The proof itself lives in the app's
**CM Proof** view: the exact user-session queries to run on the cluster MANAGER
(`| rest /services/cluster/master/buckets …`) and on any cluster member (peer-side
`| rest /services/cluster/peer/buckets …`), plus any census-style placement rows
already present in index=bucket_roller. No credentials anywhere.

**CLI parity.** The same flow from the CLI (no UI): run the `brcapture` pipeline in
any search, then `bucket_roller.sh --session --yes --indexes <csv>`, then the
`brverify` pipeline (or nothing at all — the automatic verify runs on its own;
manual fallback `| br_verify(<idx>)`). `--session` and `--verify` do NOT combine
(session verification is `| brverify`); the combination refuses with exit 1.
All v1.4.0 flags/audit shapes/exit codes are byte-identical when `--session` is
absent — EXCEPT the v1.7.0 full-mode parity guard: without `--session`, local
management credentials are REQUIRED (full mode without them refuses — see
"Full mode is CLI-only" below).

## v1.7.0 — one button, automatic verify, index-resident parity

Owner demands 2026-12-22 (verbatim) and what shipped:

### One button (owner: *"I WANT ONLY ONE BUTTON, AND IT HAS TO DO ALL THE THINGS"*)

The Start Migration view has **exactly one action button** — *Migrate selected
index — capture, rename, verify*. One click = PRE capture (your session) →
detached session rename + restart → **automatic** post-restart verify →
verdict + proofs, with the page watching (honest window messaging: restarting →
server back → verdict; reload/reconnect resumes the watch). The red full-mode
CTA and the two session step buttons were REMOVED from the UI; the session SPL
steps remain as fallback TEXT. Single-select is enforced in the DOM (radios)
AND server-side (`brstart mode=session` / `brcapture` refuse multi-index).

### Automatic verify — saved search `bucket_roller_auto_verify` (owner: the button "has to do ALL the things")

`default/savedsearches.conf [bucket_roller_auto_verify]` — cron `*/5`, runs as
its owner (the installing admin's session context): **ZERO credentials**, no
network beyond splunkd's own search plane. Every tick:

1. cheap gate — `| makeresults | eval pending=[| brpendingcount | return $pending] | where pending>0`:
   `brpendingcount` (`bin/bucket_roller_pending.py`, generating CSC) is a plain
   FILE SCAN of `$SPLUNK_HOME/var/lib/bucket-roller/runs/*.tsv` counting runs
   marked RENAMED but NOT VERIFIED. Idle cost = one makeresults + one file
   scan; the dbinspect pipeline is never dispatched when nothing is pending.
2. only when pending — `| map maxsearches=1 search="| dbinspect index=* | … |
   brverify indexes=auto | appendpipe [collect POST rows] | collect verdict rows"`
   (the canonical index-resident tail). `indexes=auto` discovers the latest
   RENAMED-unverified run, refuses cheaply (before reading stdin) when nothing
   is pending, verifies PRE vs POST, marks the run VERIFIED.

**Idempotent:** completed (VERIFIED) runs are never re-verified — the gate
closes and the map search never runs. **Honest staleness:** a RENAMED-unverified
run older than 30 minutes gets ONE `AUTO_VERIFY_STALE` audit WARN (once per
run, marker-guarded in the run file) naming the run + the scheduler to check.
Lab-proven on p1 (Splunk 9.4.16): the eval-subsearch gate + map shape dispatch
and gate correctly; idle ticks cost one file scan.

**Disable:** Settings → Searches, reports and alerts → `bucket_roller_auto_verify`
→ Disable, or set `enableSched = 0` in a `local/savedsearches.conf` override.
The one-button flow still migrates; verification then needs the manual SPL
fallback (`` `br_verify(<idx>)` `` — same zero-credential channel).

### Full mode is CLI-only + credential requirement (owner: *"ITS NOT TINY COSMETIC IF WHEN I USE THE BIG RED BUTTON I LOSE THE DATA I NEED = THE PARITY"*)

Full mode (hot roll + REST parity) produces parity ONLY via management-credential
REST snapshots. Since v1.7.0 it is **CLI-only** and **REFUSES before any spawn /
rename / roll / stop** when no local management credential is resolvable
(`SPLUNK_MGMT_USER`+`SPLUNK_MGMT_PASS` env, `--mgmt-user/--mgmt-pass` flags, or
the credential file — the script's own precedence; the app-stored CM credential
does NOT count for local parity). Refusal = `MODE_REFUSED` audit line + exit 1 +
zero mutations, with the honest reason and a pointer to the session flow. The
Start Migration view explains this in its UI note. **Credentialed CLI
behaviour is byte-identical to v1.4.0** (the guard is a no-op when credentials
are present; `--session` and `--verify` are out of scope).

### Index-resident parity (owner: *"PARITY DATA HAVE TO LIVE IN THE INDEX SO IT DOESNT MATTER IF THE APP GETS REPLACED"*)

- `brcapture` PRE rows collect as `bucket_roller:eventcount` **`phase=PRE`**
  with `run_id` (pre-1.7.0 `session_snapshot` rows keep rendering — read-only
  back-compat).
- `brverify` emits per-bucket verdict rows (`phase=VERDICT`, `run_id`, idx,
  bucket identity, pre, post, verdict, delta, detail) and POST echo rows
  (`phase=POST`); the canonical tail collects them into
  `bucket_roller:parity` + `bucket_roller:eventcount`. Auto-verify identical.
- The **Parity view reads the INDEX ONLY** — zero run-file / on-disk-TSV
  dependence for rendering; delete or lose the run files and the proof stays.
  The Run dropdown scopes session rows by `run_id`. props/transforms extract
  `phase`/`run_id`/`verdict`/`pre`/`post` from the collect raw format too
  (belt-and-braces).
- Run files = discovery cache / CLI-compat; TSVs = CLI-compat only.
- **Retention horizon:** the evidence lives exactly as long as
  `index=bucket_roller` — retention of that index IS the evidence horizon
  (operator policy; the app itself can be replaced/upgraded without losing a
  single proof).

### Generation semantics (proofs never double-count)

Each CM poll (and each shell replication run) writes ONE **generation** (its
header timestamp). The Replication summary AND the per-bucket table keep ONLY
the latest generation in the selected window (`_time >= latest_hdr - 5`,
belt-and-braces: per-bucket dedup keeps the newest `_time` row per bucket
identity) — multiple poll generations can never double-count buckets, and an
old FAIL generation can never mask a newer PASS. The summary names the
generation timestamp ("generation of <ts>"). The CM Proof frozen counter panel
applies the same latest-generation check.

### Cross-peer replica parity (owner: *"it should check the event count of the bucket on a DIFFERENT indexer and compare it with the original copy (the eventcount)"*)

- `default/savedsearches.conf [bucket_roller_peer_eventcount]` — cron `*/5`,
  scheduler-owned, ZERO credentials: `dbinspect index=*` scoped to
  GUID-carrying buckets (the cluster-relevant set; internal indexes excluded),
  collected as `bucket_roller:peer_eventcount` with a `gen_ts` generation —
  **runs on EVERY node with the app installed**.
- The Parity view's cross-peer panel compares, per migrated-scope bucket: the
  origin POST eventcount (`phase=POST`, host=origin; or CLI `_post.tsv`) vs
  each replica host's LATEST peer generation → `MATCH` / `MISMATCH(delta)` /
  `REPLICA-MISSING` (a replica host that reports other buckets but not this
  one) / `ORIGIN-MISSING`, plus a summary and the generation timestamp. Run
  selector + generation dedup apply; index-only rendering.
- **Absent state (never a fake PASS):** with no peer rows the panel names
  *"replica counts unavailable — install the app on the cluster peers"*.
- **Deployment prerequisite:** the app must be installed on the cluster peers
  (manager-apps bundle) and `index=bucket_roller` must be clustered
  (`repFactor = auto`) so peer-collected events replicate.

## CM credentials — automatic replication checks (v1.6.2)

**Setup (once, admin):** app nav → **CM Setup** → enter the CM base URL
(`https://<cm-host>:8089`), username and password → **Save credential**.
Save reports TWO facts immediately: storage (encrypted) and a live
connection verdict — ok ("reachable, authenticated as …, Splunk …") or a
masked reason code (`http-401`/`http-403`/`http-<code>`/`timeout`/`dns`/
`tls`/`conn-refused`), never the secret. The credential is ALWAYS stored
(the CM may be temporarily down); on a successful connection one immediate
poll is kicked off (views fill within ~a minute), then every 5 minutes.
**Test connection** re-runs the verdict on the stored credential at any
time; **Poll CM now** (CM Setup AND CM Proof) triggers one detached poll on
demand and watches for the verdict — no password re-entry. The credential
and the automatic checks are per-node: save on each indexer whose views
you want filled.

**States, never ambiguous (v1.6.2):** the poller writes
`$SPLUNK_HOME/var/lib/bucket-roller/cm_poll_status.json` on EVERY run
(including the quiet exit: `stored=false`/`not-configured`), and the CM
Setup status distinguishes not-configured / stored-pending-first-poll /
ok(+counts) / warn-fail+reason — plus `input-not-loaded`: when the app's
`inputs.conf` is newer than splunkd's last start, the UI and `brprobe`
(new `poller_loaded` preflight row) say "restart splunkd to load the
automatic poller/monitor inputs". SPLUNK_HOME is derived robustly (sane
env wins, else the app's own location — a wrong/absent env surfaces as
`wrong-home` with a note, never a silent "not configured"; the live
root cause on /u01-style nodes). The ciphertext is resolved app-local
`passwords.conf` FIRST, then `system/local/passwords.conf` (handler and
poller share the order; the save response names the actual path).

**Manual one-off check:** as the splunk user (paths for the standard
install — adjust to the node's actual home):

```bash
SPLUNK_HOME=/opt/splunk SPLUNK_DB=/opt/splunk/var/lib/splunk \
  LD_LIBRARY_PATH=/opt/splunk/lib /opt/splunk/bin/python3 \
  /opt/splunk/etc/apps/bucket_roller/bin/cm_replication_poll.py
```

Splunk's OWN python plus these three env vars are required — `clilib`
reads `SPLUNK_DB` at import time (KeyError without it) and needs
`LD_LIBRARY_PATH` for its crypto/ssl libs; plain system `python3` lacks
the Splunk modules entirely. The poller also self-heals (derives
SPLUNK_HOME from its own location, setdefaults SPLUNK_DB/LD_LIBRARY_PATH,
fixes sys.path) when the env is absent/wrong. The automatic cadence
requires splunkd to have loaded `inputs.conf` — restart splunkd once
after install/upgrade — and the executable bit on `bin/*.py`.

**Encryption (the facts):** Splunk's native `storage/passwords` encrypts the
password server-side (`$7$`, AES-GCM) — ciphertext only at rest in
`local/passwords.conf`, decrypted in memory by the poller via Splunk's own
`clilib` (lab-proved 9.4.16; `cred-proof` logs, 2026-12-22). The password is
write-only — never displayed after save, never logged, never in a URL;
save/test/clear/poll-trigger are audited as `CM_CREDS_SAVED` /
`CM_CREDS_TESTED` / `CM_CREDS_CLEARED` / `CM_POLL_TRIGGERED` with
`user@host` (plus ok/reason code for TESTED) only.

**Opt-in semantics:** without a stored credential the poller exits quietly
(no stdout, no network, no replication report — only the non-secret
not-configured state) and EVERYTHING behaves exactly as before — session
mode, the CLI credential paths (`--cm-*` flags, credential files) and all
views are untouched. Clearing the credential in CM Setup returns to that
state immediately. **v1.6.2 unification:** the CLI replication proof
(in-run and `--verify`) resolves the STORED credential when env/flags/file
credentials are absent — one credential channel, no more "not configured"
while CM Setup holds a working credential. Every automatic poll also
audits one `CM_POLL` line (ok/fail + counts or reason; never the secret).

**What runs automatically with a stored credential:** every 300 s
(`default/inputs.conf`, enabled by default) `bin/cm_replication_poll.py`
reads the CM's `/services/cluster/master/buckets?count=-1`, computes
per-bucket `peers_total` (the `peers.*.server_name` foreach idiom — replica
copies count regardless of status) and per-index
`total_buckets` / `replicated (>=2)` / `pct` + the lagging list, and writes:

- `bucket_roller_cm_replication.tsv` — the EXISTING
  `bucket_roller:replication` row contract, so the **Replication** view
  fills unchanged (monitored like the CLI's report);
- `bucket_roller_cm_counter.tsv` — sourcetype `bucket_roller:cm_counter`,
  the **CM Proof** proof counter panel (X of Y per index, latest poll).

**v1.6.4 audit-evidenced proof scope (owner requirement: "YOU GOTTE GET THE
INFOS FROM THE BUCKET_ROLLER INDEX"):** the PRIMARY scope is the
**migrated-index set derived from THIS NODE'S AUDIT** — `index=bucket_roller`
`sourcetype=bucket_roller:audit`, actions `GUID_RENAME` / `SESSION_RUN` /
`SESSION_CAPTURE` / `SESSION_VERIFY`, `target_index` (ERROR/WARN variants are
not evidence). Two agreeing sources: the UI proof panels derive the set via
SPL subsearch over the index; the poller (no session) reads the on-disk audit
log that feeds it (`var/log/bucket-roller/bucket_roller_audit.log`, resolved
home; `--resolve-migrated-indexes` prints the same set for shell consumers).
This is durable for **older-version / full-mode runs** that left audit events
but NO session run files. Session run files are **OPTIONAL enrichment**: when
present, per-bucket identities are the frozen PRE set intersected with the
audit set (new buckets excluded by construction, done=100% settles); when
absent, per-bucket proof = census buckets of audit-evidenced indexes whose CM
title GUID equals **this node's instance GUID** (`etc/instance.cfg` — renamed
here), deduped by (index, localId). Empty audit set = the named state
**no-migration-evidence** (no CM fetch, never a whole-cluster dump).

**v1.6.4 provenance markers:** EVERY line the poller/CLI writes carries a
scope token — data rows a trailing `rp_scope`/`cc_scope` column
(`frozen|audit`, live census `live`) plus a run-provenance column
`rp_run`/`cc_run` (single covered run_id, `multi` for a multi-run union, `-`
when no run file backs the row); comment lines a trailing ` scope=<s>`.
The proof panels FILTER on the scope field, so **pre-1.6.4 all-cluster rows
can never render in them, regardless of poll timing** (the v1.6.2/1.6.3
all-index flood root cause). **`br_scope = migrated|all`** on the poller's inputs
stanza (default `migrated`): `all` ADDITIONALLY writes
`bucket_roller_cm_counter_all.tsv` (sourcetype `bucket_roller:cm_counter_all`),
rendered in CM Proof under **"Live cluster census (not a migration proof)"** —
a live meter, never mixed into the proof panels; the paste queries remain the
full-cluster path.

TLS certificate verification is ON by default; for a self-signed CM cert set
`br_tls_verify = false` in the poller's inputs stanza (local override).
CM unreachable / credential refused → one honest WARN (app log + CM Proof
panel), never a crash loop, never the secret in an error. The endpoint is
admin-only (capability `bucket_roller_cm_creds`, `default/authorize.conf` +
`default/restmap.conf`); a splunkd restart is required once after install
for the REST endpoint + scripted input to register.

## Usage

The script ships inside the Splunk app at `bucket_roller/bin/bucket_roller.sh`
(v1.4.0: runs as root OR unprivileged — root is auto-detected; see "Running
without root (customer mode)"):

```bash
sudo ./bucket_roller/bin/bucket_roller.sh            # normal migration run (prompts as before) — root posture
./bucket_roller/bin/bucket_roller.sh                 # same, unprivileged (v1.4.0 customer mode)
sudo ./bucket_roller/bin/bucket_roller.sh -m         # multi-index selection mode (unchanged)
sudo ./bucket_roller/bin/bucket_roller.sh --verify   # re-runnable replication proof only; NO migration
sudo ./bucket_roller/bin/bucket_roller.sh --yes --indexes web,os   # non-interactive (v1.3.0; what the UI launcher spawns)
./bucket_roller/bin/bucket_roller.sh --session --yes --indexes web   # v1.5.0 session mode: rename-only half, zero credentials
./bucket_roller/bin/bucket_roller.sh --version       # prints 1.7.0
./bucket_roller/bin/bucket_roller.sh --help          # full option list
```

### Flags

| Flag | Env fallback | Meaning |
|---|---|---|
| `-m`, `--multi` | — | process multiple indexes |
| `--yes` | — | non-interactive: auto-confirm the "Type yes" prompt (v1.3.0) |
| `--indexes a,b,c` / `--index a` | — | non-interactive: process exactly these indexes — comma-separated and/or repeatable (v1.3.0). Every name is validated (`^[A-Za-z0-9_.-]+$`, no leading underscore, never an always-exclude index); invalid → exit 1 before anything is touched. Skips the interactive selection loop |
| `--verify` | — | replication-proof mode (no migration, no prompts). Does NOT combine with `--session` (session verification is `| brverify`); the combination refuses with exit 1 |
| `--session` | — | v1.5.0 SESSION MODE: the rename-only half of the zero-credential flow — no REST, no credential resolution, no hot roll (`ROLL_HOT_SKIPPED_SESSION` audit line; hot buckets reopen on splunkd restart, new buckets get the peer GUID natively), usual audited renames + splunkd stop/restart; CM replication proof SKIPPED by design (audit line names the CM Proof view). Pair with `--yes`/`--indexes` like the UI launcher does; the UI spawns this via `\| brstart … mode=session`. All v1.4.0 behaviour is unchanged when `--session` is absent |
| `--mgmt-user USER` / `--mgmt-pass PASS` | `SPLUNK_MGMT_USER` / `SPLUNK_MGMT_PASS` | credentials for the local management REST (Feature B dbinspect; v1.3.2+: also the roll-hot-buckets call). Never hardcoded; without them Feature B writes PENDING snapshots and roll-hot reports an honest named error — the migration proceeds |
| `--cm-host HOST` | `CM_HOST` | cluster-manager / search-head host for Feature C |
| `--cm-port PORT` | `CM_PORT` (default 8089) | its management port |
| `--cm-user USER` / `--cm-pass PASS` | `CM_USER` / `CM_PASS` | cluster-manager credentials |
| `-h`, `--help` | — | usage |
| `-V`, `--version` | — | print version, exit |

Flags accept `--flag value` and `--flag=value` forms. Passwords starting with `-` should use the `=` form.

### Environment overrides

| Variable | Default |
|---|---|
| `SPLUNK_HOME` | `/opt/splunk` |
| `BUCKET_ROLLER_LOG_DIR` | `$SPLUNK_HOME/var/log/bucket_roller` (base directory for all runtime files; v1.3.2 — may point at any splunk-readable location, the tool-generated `local/inputs.conf` override follows it) |
| `BUCKET_ROLLER_LOG` | `$BUCKET_ROLLER_LOG_DIR/bucket_roller.log` |
| `BUCKET_ROLLER_AUDIT_LOG` | `$BUCKET_ROLLER_LOG_DIR/bucket_roller_audit.log` |
| `BUCKET_ROLLER_LOCK` | `$BUCKET_ROLLER_LOG_DIR/bucket_roller.lock` (whole-run flock; v1.3.0) |
| `BUCKET_ROLLER_CONF` | `/etc/bucket-roller.conf` — credential file (v1.3.2; root-owned 0600 or readable by the run's user). v1.4.0 adds a second source: `$SPLUNK_HOME/var/lib/bucket-roller/credentials.conf` (splunk-writable) — see "Credential file(s)" below |
| `BUCKET_ROLLER_REPLICATION_TIMEOUT` | `300` — max seconds the in-run replication proof waits for every migrated bucket to be announced on ≥ 2 hosts after Splunk starts (v1.3.2) |
| `BUCKET_ROLLER_REPLICATION_INTERVAL` | `15` — seconds between in-run replication wait polls (v1.3.2) |
| `BUCKET_ROLLER_RUNS_DIR` | `$SPLUNK_HOME/var/lib/bucket-roller/runs` — v1.5.0 session-mode run-file directory (dir 0700, run files 0600, splunk-writable; OUTSIDE the app dir — runtime files under `etc/apps` are wiped on redeploy). Written by the `brcapture` custom search command, read/marked by `brverify` and the `--session` rename half |
| `SPLUNK_MGMT_HOST` / `SPLUNK_MGMT_PORT` | `localhost` / `8089` (Feature B endpoint; v1.3.2+: also the roll-hot-buckets REST target) |

### Credential file(s) — credentials for UI-launched runs (v1.3.2; v1.4.0: two sources)

The Start Migration CTA spawns the script detached; a UI-launched run never sees
`SPLUNK_MGMT_*` / `CM_*` environment variables, and eventcount parity +
replication proof would stay PENDING for every UI launch (CLI runs with env
credentials worked fine). Instead of loosening sudo policy with an `env_keep`,
the script reads an optional credential file. Since v1.4.0 there are TWO
sources, checked in this order:

1. **`/etc/bucket-roller.conf`** (override `BUCKET_ROLLER_CONF`) — the classic
   root-owned location:

   ```
   # create it once, as root (exact command):
   install -m 600 -o root /dev/null /etc/bucket-roller.conf
   # then edit it (as root) and add the keys you need:
   SPLUNK_MGMT_USER=svc_bucket_roller
   SPLUNK_MGMT_PASS=...
   CM_HOST=cm01.example.com
   CM_PORT=8089
   CM_USER=svc_bucket_roller
   CM_PASS=...
   ```

2. **`$SPLUNK_HOME/var/lib/bucket-roller/credentials.conf`** (v1.4.0) — the
   splunk-writable customer-mode location, OUTSIDE the app dir (so it never
   rides CM bundles), same `KEY=VALUE` format and keys. The script creates the
   directory `0700` and the file `0600` on first use, so a non-root operator
   (the `splunk` user) can populate it without touching `/etc`:

   ```
   # as the splunk user (no sudo needed):
   install -m 600 /dev/null $SPLUNK_HOME/var/lib/bucket-roller/credentials.conf
   # ...then append the same keys as above
   ```

- Format: `KEY=VALUE` lines, `#` comments allowed; keys exactly
  `SPLUNK_MGMT_USER`, `SPLUNK_MGMT_PASS`, `CM_HOST`, `CM_PORT`, `CM_USER`,
  `CM_PASS`. Path override (mainly for testing): `BUCKET_ROLLER_CONF`.
- Precedence — one resolution point: **explicit CLI flags > environment >
  `/etc` file > var-lib file**. The parity, roll-hot-buckets (v1.3.2+) and
  replication-proof paths consume the resolved credentials exactly as the
  flag/env paths always did. Secret values are never placed in argv, echo or
  logs: authenticated REST calls feed the basic-auth credential to curl
  base64-encoded via `--config` from stdin.
- **Both files live OUTSIDE the app dir on purpose.** App contents ride CM
  bundles to every cluster peer — credentials must NEVER do that.
- Required posture: mode `0600` (`/etc`: root-owned; var-lib: splunk-owned).
  A group/world-readable file logs a WARNING in the main log (naming the path
  and the required mode) but keeps the run working. If the `/etc` file exists
  but is NOT readable by the run's user, that is an explicit WARNING (path +
  owner + mode + admin fix command) and resolution falls through to the
  var-lib file.
- The main log names only which SOURCE (flags/env/file/varfile) supplied each
  credential group — secret values are never logged.

## The three proofs

### A — Audit log (`bucket_roller_audit.log`)

One line per mutation, format:

```
epoch|ISO-timestamp|ACTION|index|detail
```

Actions: `RUN` (first line of every run, carries `version=`), `MODE` (v1.4.0, unprivileged runs only, right after `RUN`: `unprivileged user=<u>`), `SNAPSHOT` (pre/post), `ROLL_HOT`, `COLD_TO_WARM` (`oldname -> newpath` per moved bucket), `SPLUNK_STOP`, `GUID_RENAME` (`oldname -> newname` per renamed bucket), `CHOWN`, `CHOWN_WARN` (v1.4.0, unprivileged mode only: an ownership step was downgraded; detail names the admin fix command), `SPLUNK_START`, `PARITY`, `PARITY_DETAIL` (v1.4.0, audit-only per-bucket parity record — one line per compared legacy bucket, emitted right before that index's aggregate `PARITY` row, sorted by localId: `<pre-dir> eventcount=<N> -> <post-dir> eventcount=<N> verdict=MATCH|MISMATCH`, MISSING as `-> (absent at POST)`; dir names come from the snapshots' `dirName` column, rows without it fall back to `<bucketId> (creationTime=<C>, localId=<L>)`), `REPLICATION_CHECK`, `REPLICATION`. A failed mutating command never writes a success line: it logs `ERROR` to console+log and audits `<ACTION>_ERROR` (`ROLL_HOT_ERROR`, `COLD_TO_WARM_ERROR`, `GUID_RENAME_ERROR`, `CHOWN_ERROR`) instead.

### B — Eventcount parity (`bucket_roller_eventcount_pre.tsv` / `_post.tsv`)

Per-index event counts are captured via dbinspect over the local management REST endpoint (default `https://localhost:8089`) **before** shutdown and again **after** Splunk is back up. Files contain `index<TAB>bucketId<TAB>eventCount` rows plus a `TOTAL` line; since v1.4.0 each data row carries additional columns — `creationTime<TAB>localId<TAB>bucketState<TAB>pre_legacy<TAB>dirName` (additive; older rows still parse). `pre_legacy` is 1/0 on PRE rows and marks the buckets the run renames: 1 = the bucket directory name carried no valid GUID anywhere in the name at PRE (legacy). `dirName` is the bucket directory name Splunk reported at that snapshot (the dbinspect `path` basename — PRE: the legacy name, POST: the renamed name; empty when the query returned no path) and feeds the per-bucket `PARITY_DETAIL` audit lines. **Comparison is scoped to legacy buckets at PRE**: only those buckets are compared, matched POST by `(creationTime, localId)` — the pair that survives `GUID_RENAME` (bucketId does not: its guId segment is the appended directory suffix). Hot-at-PRE buckets are excluded (their counts keep growing until roll-hot) and new POST buckets are excluded (live ingestion lands in fresh buckets), so parity is sound while an index stays live. A scoped PRE bucket missing at POST is a hard FAIL with identity detail; scoped totals compare with strict equality; a mismatch prints a loud FAIL and the script exits **2 after everything else completed** (all report files are still written). The Parity view shows both levels: the index totals and a **per-bucket pairwise panel** (one row per legacy bucket: PRE vs POST count, verdict MATCH / MISMATCH (delta) / MISSING@POST). The grand-total comparison is pending-aware: if any index query failed (PENDING) on either side, the grand comparison is restricted to indexes present-and-numeric on both sides; if nothing remains comparable, parity is reported **PENDING** — never a spurious FAIL.

Requirements/quirks handled:
- dbinspect must be scoped (`index=<idx>`) and searched all-time; the REST call passes `earliest_time=0` (REST searches default to all time anyway).
- No credentials → both snapshots are written as `PENDING` with an explanatory comment; the migration is never blocked or failed by this. Credentials count from flags, environment, or (for UI-launched runs) the root-only credential file — see "Credential file" under Usage.

### C — Replication proof (`bucket_roller_replication.tsv`)

For each migrated index, every GUID bucket (name ends `_<guid>`) is checked against the cluster manager via dbinspect: `dc(splunk_server)` per bucket must be ≥ 2. Rows: `index, guid, bucketId, hosts, host_list, verdict` plus a `# summary` line.

- During a migration run this check happens when a cluster manager is configured (`CM_HOST`/`CM_USER`/`CM_PASS`, `--cm-*` flags, or the root-only credential file) — **v1.6.2: or a credential is stored in the app's CM Setup view**: with no env/flags/file credential, the script resolves the stored one through the same Splunk-encrypted source the poller uses (app-local then system-local `passwords.conf`, in-memory `clilib` decrypt; the plaintext never touches env/argv/logs). It can never fail the migration run (exit code stays 0 unless parity fails).
- **The in-run check waits (bounded) for the cluster announcement (v1.3.2).** After Splunk restarts, a peer may not have re-announced its renamed buckets to the CM yet — a single immediate check races that announcement and reports a false FAIL (hosts=1). The in-run proof now polls every `BUCKET_ROLLER_REPLICATION_INTERVAL` seconds (default 15) until every migrated bucket shows ≥ 2 hosts, or `BUCKET_ROLLER_REPLICATION_TIMEOUT` seconds (default 300) elapse. Each poll attempt is recorded in the main log ONLY; the audit rows are written exactly once at the end (the `REPLICATION SUMMARY` detail then names the waited seconds / interval / poll count). The verdict stays honest: PASS when ≥ 2 hosts is reached, else FAIL naming the hosts seen per bucket plus the elapsed wait. (`--verify` remains a single-shot check — it is re-runnable by design.)
- No CM configured/reachable → `PENDING` report written ("cluster manager not configured — save a credential in the app's CM Setup view"); the original monitor-command output remains as fallback.
- `--verify` re-runs just this check (no migration): it discovers all locally GUID-renamed buckets, exits 0 if all pass, 1 if any fail or if no CM is available/configured. If the CM is reachable but has zero GUID buckets to check, it reports "nothing to check" and exits 0.

## Report file locations (defaults)

All runtime files live under `$SPLUNK_HOME/var/log/bucket_roller` (v1.3.2; standard
install: `/opt/splunk/var/log/bucket_roller`) — Splunk's own var tree, splunk-user
accessible by construction:

| File | Content |
|---|---|
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller.log` | classic console log |
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller_audit.log` | Feature A audit trail |
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller_eventcount_pre.tsv` | Feature B pre snapshot |
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller_eventcount_post.tsv` | Feature B post snapshot |
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller_replication.tsv` | Feature C replication report |
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller_launcher.log` | CSC-launched run console output (UI path) |
| `$SPLUNK_HOME/var/log/bucket_roller/bucket_roller.lock` | whole-run lock (flock) |

## Exit codes

| Code | Meaning |
|---|---|
| 0 | success (also: no indexes selected, `--verify` with nothing to check) |
| 1 | error (unprivileged run with a non-writable log dir, unwritable log, bad option, unknown GUID, aborted at prompt, invalid `--indexes` name, another run holding the lock, `--verify` failure/PENDING) |
| 2 | eventcount parity FAIL — migration completed, report files written |

## Dependencies

bash, coreutils (find/mv/chown/date/sed/grep/awk), `flock` (util-linux — the whole-run lock, v1.3.0), Splunk (`bin/splunk` via `su - splunk`), curl. Nothing else (no jq). The CSC launcher (`bin/bucket_roller_start.py`) is Python 3 stdlib only.

## Legacy app archive

The scrapped predecessor app (v3.x, pre-rebuild lineage) is archived under
`archive/legacy-app-v3.2.2/`: source snapshot, full git history as a bundle
(`git bundle verify history.bundle`), the build narrative (`audit-story.md`) and
its rehearsal evidence. Kept for reference only — the shipped tool is v1.3.0+ at the repo root.
