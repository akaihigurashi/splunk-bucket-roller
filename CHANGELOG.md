# Changelog

## 1.7.1 — 2026-12-23

### Changed
- Documentation and comment cleanup: removed internal workflow references from
  shipped files (views, bin scripts, conf comments, JS headers, README, this
  changelog) — neutral technical descriptions only, zero functional change.
- Build artifacts verified untracked: `__pycache__/` + `*.pyc` are excluded by
  `.gitignore` and were never committed (no tracked-artifact removal needed).
- Cache-bust: view JS filenames `-1.7.0.js` → `-1.7.1.js` (all three + every
  `script=` ref + comment refs). Version lockstep 1.7.1: app.conf,
  bucket_roller.sh VERSION, all 7 bin/*.py VERSION, 7 view footers, README.

## 1.7.0 — 2026-12-22

### Added (2026-12-22 — ALL in this one release)
- **ONE BUTTON** (single-CTA flow: one click performs capture, rename and
  automatic verify):
  the Start Migration view has EXACTLY ONE action button — *Migrate selected
  index — capture, rename, verify*. One click orchestrates the zero-credential
  session flow: PRE capture as the logged-in user's session (dbinspect →
  `brcapture` → collect as `bucket_roller:eventcount phase=PRE`) → detached
  session rename + restart (`| brstart … mode=session`, survives the splunkd
  window by design) → AUTOMATIC post-restart verify (saved search
  `bucket_roller_auto_verify`) → verdict + proofs while the page watches with
  honest window messaging (restarting → server back → verdict; ~30 min budget,
  named timeout + manual fallback, never a fake PASS; sessionStorage flight
  survives reload/reconnect in the restart window). The red full-mode CTA, the
  two session step buttons and the ingestion self-test button are REMOVED from
  the UI (full mode CLI-only; session steps + `| brprobe` stay as SPL text).
  Single-select enforced in the DOM (radios) AND server-side. New JS
  `bucket_roller_start_migration-1.7.0.js` (dual-bind + MutationObserver kept
  from v1.6.4).
- **AUTO-VERIFY** (scheduler-owned, ZERO credential): `default/savedsearches.conf`
  `[bucket_roller_auto_verify]` cron `*/5`, `dispatch.earliest_time=0`:
  `| makeresults | eval pending=[| brpendingcount | return $pending] | where
  pending>0 | map maxsearches=1 search="| dbinspect index=* | … | brverify
  indexes=auto | appendpipe [collect POST] | collect verdicts"`. New generating
  CSC `brpendingcount` (`bin/bucket_roller_pending.py`): cheap FILE SCAN of the
  session run files counting RENAMED-unverified runs (no dbinspect, no network,
  no credential — idle cost one file scan; lab-proven gate+map shape on p1
  Splunk 9.4.16). `brverify indexes=auto` discovers the latest RENAMED-
  unverified run, refuses cheaply (before stdin) when nothing is pending, marks
  the run VERIFIED — **idempotent** (completed runs never re-verified; the gate
  closes). **WARN if pending**: a RENAMED-unverified run >30 min gets ONE
  `AUTO_VERIFY_STALE` audit WARN (once per run, `# auto_verify_warned=`
  marker-guarded — not a phase marker; discovery ignores it). Disable:
  Settings → Searches, reports and alerts (or `enableSched=0` local override) —
  README documents it + the manual fallback.
- **FULL-MODE SAFETY** (safety rule: a migration run must never lose the parity
  data it is supposed to prove): full mode produces parity ONLY via
  management-credential REST snapshots, so `mode=full` REFUSES before any
  spawn/rename/roll/stop when no LOCAL management credential is resolvable
  (env `SPLUNK_MGMT_USER`/`SPLUNK_MGMT_PASS`, `--mgmt-user/--mgmt-pass`, or the
  credential file — the script's precedence; the app-stored CM credential does
  NOT count). Refusal = `MODE_REFUSED` audit + exit 1 + zero mutations + honest
  reason + session-flow pointer — in BOTH `bin/bucket_roller.sh` (CLI) and
  `bin/bucket_roller_start.py` (CSC `mode=full`, pre-spawn). Credentialed CLI
  v1.4.0 behaviour byte-identical (guard no-ops with credentials; `--session`
  / `--verify` out of scope). UI note explains full mode is CLI-with-
  credentials only.
- **INDEX-RESIDENT PARITY** (parity data lives in the index, so app replacement
  loses nothing): `brcapture` PRE rows collect as
  `bucket_roller:eventcount phase=PRE run_id=…` (pre-1.7.0 `session_snapshot`
  rows keep rendering — read-only back-compat); `brverify` output contract
  ADDITIVE: verdict rows keep the v1.4.0 8-column shape + trailing `run_id` +
  `phase=VERDICT`, followed by POST echo rows (`phase=POST`, identity in
  detail); the canonical tail (auto-verify saved search + `br_verify` macro +
  manual pipelines) collects POST → `bucket_roller:eventcount` and verdicts →
  `bucket_roller:parity`. The **Parity view reads the INDEX ONLY** — zero
  run-file/TSV dependence for rendering (run files = discovery cache, TSVs =
  CLI-compat); the Run dropdown scopes session rows by `run_id` (selector
  union branch over eventcount/session_snapshot/parity run_ids). New props
  stanzas `bucket_roller:parity` + `bucket_roller:peer_eventcount` +
  transforms extracting phase/run_id/verdict/pre/post from the collect raw
  format (belt-and-braces; collect preserves result fields natively —
  lab-proven p1 9.4.16). README: **retention of `index=bucket_roller` IS the
  evidence horizon**.
- **GENERATION DEDUP**: Replication summary AND per-bucket table keep ONLY the
  latest poll generation in the selected window (`_time >= latest_hdr - 5`;
  belt-and-braces per-bucket dedup keeps the newest `_time` row per identity) —
  multiple poll generations can never double-count, an old FAIL generation can
  never mask a newer PASS; verdicts computed on the deduped set only; muted
  "generation of <ts>" line in the summary. Same latest-generation check on
  the CM Proof frozen counter panel (5 s window + `dedup cc_idx`).
- **CROSS-PEER REPLICA PARITY** (the eventcount of the bucket on a DIFFERENT
  indexer is compared with the original copy): `default/savedsearches.conf [bucket_roller_peer_eventcount]`
  cron `*/5`, scheduler-owned, zero credential — `dbinspect index=*` scoped to
  GUID-carrying buckets (internal indexes excluded), collected as
  `bucket_roller:peer_eventcount` with `gen_ts` generation; runs on EVERY node
  with the app (deploy via manager-apps bundle). Parity view cross-peer panel:
  per migrated-scope bucket, origin POST eventcount (phase=POST host=origin /
  CLI `_post.tsv`) vs each replica host's LATEST peer generation → `MATCH` /
  `MISMATCH(delta)` / `REPLICA-MISSING` / `ORIGIN-MISSING` + summary +
  generation ts; run selector + generation dedup; index-only. ABSENT state
  (never a fake PASS): *"replica counts unavailable — install the app on the
  cluster peers"*. README deployment prerequisite: app on the peers + clustered
  `bucket_roller` index (`repFactor=auto`).

### Changed
- Cache-bust: view JS renamed to `-1.7.0.js` (start_migration rewritten for the
  one-button flow; cm_setup/cm_proof comment/filename refs bumped), `script=`
  pins + no-JS fallback console-404 string updated everywhere; zero stale
  `-1.6.4.js` refs.
- `searchbnf.conf`: `brverify indexes=<index>[,…]|auto`; new `[brpendingcount]`
  syntax; `brcapture`/`brverify` descriptions carry the index-resident contract.
- `macros.conf`: `br_capture` tail → collect as `bucket_roller:eventcount`;
  `br_verify` = canonical verify pipeline WITH the index-resident collect tail.
- Version lockstep 1.7.0: app.conf, bucket_roller.sh (header + VERSION + RUN
  audit line), all 7 bin/*.py, 7 view footers, JS headers/filenames, README.

### Fixed
- `bucket_roller_parity.xml`: unescaped `<idx>` in the session-verdict NO DATA
  appendpipe broke XML well-formedness (caught by the suite's parse gate) —
  escaped.
- `bucket_roller_parity.xml` cross-peer panel — Splunk 9.4.16 compatibility
  (lab-proven p1, clicktest 2026-12-22): this build has NO `mvdifference` /
  `setdifference` eval function; the missing-host set is now computed with
  `mvexpand` + `keep_csv` match pattern (same semantics). Also lab-proven:
  `mvexpand` KEEPS null-MV events, so an explicit `isnotnull(missing_host)`
  guard drops origin rows when no replica host is missing anything.
- `bucket_roller_parity.xml` cross-peer panel — same-host guard (lab-proven
  p1, clicktest 2026-12-22): a node's own peer collector reports ITSELF
  (`peer_host` == the host that ran the session run), which folded the
  self-replica into the origin group and produced false ORIGIN-MISSING rows.
  Stats now group by `(key, ph, grp)` and self rows are dropped BEFORE the
  stats group-by (a post-stats `mvfind` sees null — stats eats non-group-by
  fields; `values()`+`mvfind`, not `latest()`, which returns null when the
  newest event's field is null). A single-node deployment now renders the
  NAMED absent state ("install the app on the cluster peers"), never a fake
  MATCH and never self-comparison noise. Pinned in `t14-onebutton.sh` (90
  pins).

## 1.6.4 — 2026-12-22

### Fixed (CRITICAL — proof panels flooded with `_audit` + all-index/all-bucket rows; dead Setup buttons; false "no-migration-scope" after older-version migrations)
- **Root cause A: old-format rows persisted in `index=bucket_roller`.** The
  v1.6.2 poller wrote all-cluster rows; the proof panels anchored on the
  newest header/window, so pre-1.6.3 rows kept rendering until a new scoped
  poll landed. **Fix: provenance/scope fields on EVERY line** — the poller
  (and the CLI replication writers) now emit a scope token on every
  row/header/summary/PENDING/WARN/STATE line (`rp_scope`/`cc_scope` =
  `frozen|audit`, live census `live`; TSV contract + props/transforms
  extraction, optional trailing groups keep old rows parseable). The
  Replication per-bucket + summary panels and the CM Proof frozen counter
  panel FILTER on the scope field — pre-1.6.4 rows can NEVER render there,
  regardless of poll timing. The live census panel stays separate
  (`cm_counter_all`) with its 10-minute age guard. Lab repro on p1: seeded
  old-format all-cluster rows rendered on v1.6.3 (evidence 163/164), ignored
  after the fix (evidence 166+).
- **Root cause B: scope source (provenance must come from the bucket_roller
  index).** The migrated-index set is now derived from
  THIS NODE'S AUDIT — actions `GUID_RENAME` / `SESSION_RUN` /
  `SESSION_CAPTURE` / `SESSION_VERIFY`, `target_index` (ERROR/WARN variants
  excluded). UI panels derive it via SPL subsearch over
  `index=bucket_roller sourcetype=bucket_roller:audit` (all time); the
  poller reads the on-disk audit log that feeds the index (same derivation,
  shared helper, `--resolve-migrated-indexes` shell-style output). Run files
  are OPTIONAL enrichment: present → frozen PRE identities intersected with
  the audit set; absent (older-version/full-mode runs) → census buckets of
  audit-evidenced indexes whose CM title GUID == this node's instance GUID
  (`etc/instance.cfg`), deduped by (index, localId). Empty audit set → named
  state **no-migration-evidence** (no fetch, no flood) — the false
  no-migration-scope state after older runs is gone.
- **Root cause C: dead Setup buttons even on 1.6.3.** Lab-proven on p1
  (evidence 165-form-vs-dashboard-verdict.txt): Simple XML RE-RENDERS the
  `<html>` panel after the `script=` asset first executes, replacing the DOM
  nodes and silently wiping one-shot binds (clean console). **Fix:
  dual-bind** — `splunkjs/ready!` AND plain `DOMContentLoaded` (idempotent
  boot guard) — plus a MutationObserver that re-binds whenever the wrapper
  re-materializes (per-node `data-br-bound` guard), in all three view JS
  files. A visible muted **no-JS fallback block** on CM Setup (always
  present, JS-independent) names the console-404 check for
  `bucket_roller_cm_setup-1.6.4.js` + complete reinstall, the exact manual
  poll invocation (`SPLUNK_HOME=… SPLUNK_DB=… LD_LIBRARY_PATH=…
  $SPLUNK_HOME/bin/python3 <app>/bin/cm_replication_poll.py`) and the
  handler REST curl equivalents for test/save with placeholders (never real
  secrets).
- **Root cause D: stale cached JS.** Cache-bust filenames bumped to
  `-1.6.4.js` everywhere (views + files + suite pins + README refs).

### Added (selectable run scope — the user can pick any recorded run, not only the latest)
- **Run selector on all five proof views** (Overview, Movements, Parity,
  Replication, CM Proof): `<form version="1.1">` root +
  `<fieldset submitButton="false">` + dropdown `run_tok`
  (`searchWhenChanged=true`). LAB-PROVEN FIRST on p1 that `script=` JS still
  executes on a form root WITH a fieldset (the historic bug was form WITHOUT
  fieldset) — verdict + evidence 165; native SimpleXML dropdown chosen over
  a JS/SearchManager selector. Options: **Latest run** (default, unchanged
  newest-evidence window), **All runs** (union, all time), one option per run
  from audit `RUN`/`SESSION_RUN` boundaries (consecutive boundaries paired,
  open last run → `now`, shell RUN absorbed into a session run_id within
  120 s) UNION row-level run provenance. `<change>` sets
  `run_earliest`/`run_latest` from `$row.*$` (lab-proven); `run_tok` is the
  dropdown's native token (self-setting it in change poisoned initial
  dispatches with literal `$row.value$` — live-rejected); panels window on
  the tokens. Concrete selections additionally filter rows
  carrying `rp_run`/`cc_run` to that id; rows without a run id (old format,
  `multi`, `-`) are scoped by the time window alone (documented). Concrete
  selections anchor the newest scope-carrying header WITHIN the run window
  (no duplicate polls); All runs = deduped union (latest verdict per bucket). Scope-field
  filters stay under every selection; the live census panel follows only the
  time window. Overview All runs: one run-summary row per run + Displayed
  run(s) as the run timeline.
- **Row-level run provenance:** poller replication + counter rows carry
  `rp_run`/`cc_run` (single covered run_id, `multi` for a multi-run union,
  `-` when no run file backs the scope); `# runs:` provenance line now in
  both proof files; transforms extraction + t13 pins.
- Suite: NEW `t13-provenance.sh` (scope-field pins, old-row exclusion SPL
  pins, audit-first derivation pins — file + SPL, run-files-optional
  enrichment, node-GUID fallback identity, empty-only-when-both-empty,
  dual-bind + MutationObserver pins, run-selector/token pins, filename pins
  1.6.4); pins t3/t5/t7/t8/t10/t12 → 1.6.4; rerun-all honest.

### Changed
- Version 1.6.4 everywhere current (app.conf, sh header+VERSION, 6 py, 7 view
  footers, README `--version`); README proof-scope section rewritten
  (audit-evidenced indexes, run files enrich only) + run-selector section.

## 1.6.3 — 2026-12-22

### Fixed (CRITICAL — live multi-index session run: one index entirely absent from proofs/logs)
- **Root cause: silent input truncation.** `commands.conf` `[brcapture]`/`[brverify]`
  carried `maxinputs = 5000` (v1.5.0–v1.6.2). splunkd truncates the dbinspect
  pipeline SILENTLY at the cap: the first index consumed the whole budget, the
  trailing index contributed ZERO PRE rows — yet the rename half is
  filesystem-per-index, so the truncated index WAS renamed while its parity
  proofs were absent and the PASS verdict covered only the captured subset.
  **Fix: `maxinputs = 0` (unlimited)** for both commands; the cap history +
  memory note (rows are small TSV lines) are documented in the conf header.
  Lab reproduction + fix proof on p1 at /u01 (evidence 144+).
- **Zero-contribution guard (capture).** `brcapture` knows the requested
  indexes from argv; any requested index that contributed 0 rows emits a WARN
  row (same column contract, phase=WARN) + a `SESSION_CAPTURE_WARN` audit line
  ("index <name> contributed 0 PRE rows (empty index or input truncation)"),
  and the run-file header records `captured_indexes=<the indexes that actually
  contributed rows>` — a partial capture is never silent.
- **Partial-capture FAIL (verify).** `brverify`: if the PRE run file's
  requested indexes (header `indexes=`) include an index with ZERO PRE rows,
  the verdict is **FAIL with reason partial-capture** (per-index PARITY line,
  a verdict=FAIL detail row, `SESSION_VERIFY … partial_capture=<csv>`,
  PARITY TOTAL FAIL) — never PASS on a captured subset. The Start Migration
  verdict line surfaces the reason. `bucket_roller.sh --session` warns +
  audits `SESSION_CAPTURE_WARN` at rename time for zero-PRE-row requested
  indexes (early warning before the restart).

### Added (post-incident rule: only ONE index per migration run)
- **Single-index enforcement, UI + server.** Start Migration candidates are
  SINGLE-select (radio inputs `name=br-idx` — selecting a second index MOVES
  the selection); `selectedNames()` can never return >1; summary "1 index
  selected — one index per run by design". SERVER-side guards (the UI is not
  the trust boundary): `brstart mode=session` and `brcapture` REFUSE
  multi-index argv ("one index per run by design since v1.6.3 — run indexes
  sequentially"). `mode=full` (the v1.4.0 CLI path) is UNCHANGED
  (additive-only). README per-index guidance updated from recommendation to
  enforcement; staged runs by volume remain the practice.

### Fixed (live reports 2026-12-22: Replication flooded with ALL cluster indexes; counter never settles)
- **Frozen-set proof scoping.** The CM poller's proof scope is now the EXACT
  per-bucket PRE set of this node's session run files (completed +
  incomplete), deduped by bucket identity (creationTime+localId), FROZEN at
  capture time. CM census titles are matched via the run rows' dirName
  generation, a (creationTime, localId) fallback, OR the bare-localId title
  shape `index~localId~GUID` (the LIVE Splunk 9.4.16 lab truth — every
  cluster/master/buckets title on p1 uses it); per-bucket verdict rows +
  counter totals/replicated/pct are computed ONLY over that set — new buckets
  from ongoing ingestion are excluded BY CONSTRUCTION (done=100% settles),
  internal indexes unless present in the set. Multiple runs: union, deduped;
  status + counter name the covered run_ids (`# runs:` line). Empty set =
  named state **no-migration-scope** (status + counter marker + PENDING
  replication file), never a whole-cluster dump.
- **Live meter separated.** `br_scope = migrated|all` on the poller's inputs
  stanza (default `migrated`); `all` ADDITIONALLY writes
  `bucket_roller_cm_counter_all.tsv` (new sourcetype
  `bucket_roller:cm_counter_all`, props/monitor wiring) rendered in CM Proof
  under **"Live cluster census (not a migration proof)"** — the proof panels
  never mix it in. Paste queries remain the full-cluster path. Muted scope
  lines in CM Proof + Replication state the frozen-set contract.

### Fixed (cache-bust — root cause of the dead Setup buttons / dead probe button)
- **Version-suffixed script filenames on every view-root `script=`** (Start
  Migration, CM Proof, CM Setup): `bucket_roller_<view>-1.6.3.js` — the
  browser URL is unique per app version (bumped with every release), so a
  stale cached JS can never run against new markup. PROOF-GATED: query
  strings (`?v=<version>`) were the first choice, but Splunk 9.4 silently
  REJECTS them on `script=` (the asset is dropped, no console error —
  lab-proven on p1 at /u01 with a plain-filename control; evidence
  143-cache-bust-proof.txt). The filename suffix is the proven alternative.
- **Status-watch honesty.** CM Proof / CM Setup poll watches render EVERY
  terminal state (ok+counts incl. frozen-set run_ids / warn+reason /
  fail+reason / no-migration-scope / honest timeout "still running — status
  updates"); a failing status read is surfaced, never silent "polling".
  CM Setup binds Test connection / Poll CM now (and Save/Clear) handlers
  UNCONDITIONALLY at init, each null-guarded (no early return can skip a
  binding); one null-guarded busy-toggle replaces every direct deref.

### Fixed (u01-move findings: false monitor-staleness WARNs + the packaged-/opt trap class)
- **`$SPLUNK_HOME` monitor paths (PROOF-GATED, verdict YES).** Lab proof on p1
  at /u01 (Splunk 9.4.16, evidence 142-path-expansion-proof.txt): a literal
  `[monitor://$SPLUNK_HOME/var/log/.../x.log]` stanza ingested from the
  EXPANDED path with NO restart, no stray literal dir. `default/inputs.conf`
  now monitors `$SPLUNK_HOME` paths — the packaged-/opt trap class on custom
  homes is gone; self-heal regeneration remains ONLY for
  `BUCKET_ROLLER_LOG_DIR` overrides. Stray `/opt/splunk` dirs on non-default
  homes are pre-v1.6.3 packaged-stanza artifacts (harmless; README + probe
  row detail explain them).
- **Idempotent self-heal.** `write_inputs_override` (shared by runs AND the
  probe) SKIPS the write when the generated content is byte-identical
  (mtime preserved) — pre-v1.6.3 every probe run rewrote the file, producing
  a false `monitor_runtime` WARN after every restart.
- **monitor_runtime content-hash tolerance.** The mtime-vs-splunkd-start
  heuristic stays, but a successful verification records the conf's sha256
  in `var/lib/bucket-roller/inputs_verified.json`; a later mtime-only change
  with identical content is OK (basis documented in the row detail), not WARN.
  Probe `monitor_stanza` accepts the literal `$SPLUNK_HOME` btool stanza form.

### Version
- 1.6.2 → 1.6.3 everywhere current (app.conf, sh header+VERSION, 6 py,
  7 view footers, README header + --version). br-m4: pins → 1.6.3, NEW
  t12-truncation.sh (zero-row WARN, partial-capture FAIL, unlimited-cap pin,
  cache-bust filename pins, single-select pins, frozen-scope assertions incl.
  new-bucket exclusion / multi-run union dedup / empty-set state / br_scope=all
  separation, idempotent-write + hash-marker pins), t7 multi-index refusal
  assertions, t10 status-watch/scoping extensions; rerun-all green.

## 1.6.2 — 2026-12-22

### Added (2026-12-22 live findings: the connection verdict was not reported after save · "pending — cluster manager not configured" shown while a credential WAS stored · "no automatic poll yet" ambiguity · on-demand poll needed)
- **Immediate, honest connection feedback on save.** `cm_credentials_handler`
  POST now runs a live connection test with the submitted credential IN
  MEMORY after storing the ciphertext: GET `<cm>/services/server/info?
  output_mode=json&count=1`, Basic auth, 10 s timeout, TLS verify per
  `br_tls_verify`. The response reports TWO separate facts: `stored=true`
  (ALWAYS stored — the CM may be temporarily down) plus
  `connection={ok:true, detail:"reachable, authenticated as <user>, Splunk
  <version>"}` or `{ok:false, reason:"http-401"|"http-403"|"http-<code>"|
  "timeout"|"dns"|"tls"|"conn-refused", detail:<type/code only>}` — never
  the secret. New GET `?action=test` re-runs the same masked verdict on the
  STORED credential (file read + `clilib.decrypt(setEnv=True)` in memory).
  Audit `CM_CREDS_TESTED` (user@host + ok/reason only). On connection ok,
  ONE immediate poller run is spawned detached (setsid nohup, brstart
  launcher pattern, launcher log) — views fill within ~a minute, not ≤5 min.
- **Poll CM now** button on BOTH CM Setup and CM Proof (aubergine; Save
  stays the single red CTA). POST `action=poll` (same admin capability)
  spawns ONE detached poll and returns `{started:true, ts}` without
  blocking on the CM census; the JS watches GET status every ~3 s (bounded
  ~90 s, AbortController) and renders ok+counts or warn/fail+reason, then
  names the panels that now reflect it. Honest "still running" on timeout,
  never a fake success. No credential re-entry; audit `CM_POLL_TRIGGERED`
  user@host only. No stored credential → honest "not configured — save a
  credential in CM Setup first".
- **Four distinct states, never an ambiguous silence.** The poller writes
  `$SPLUNK_HOME/var/lib/bucket-roller/cm_poll_status.json` on EVERY run
  (incl. the quiet exit: `stored=false`/`not-configured`) plus `# STATE:`
  counter markers (new transform `br-extract-cmcounter-state`); CM Setup
  and CM Proof distinguish not-configured / stored-pending-first-poll /
  ok(+counts) / warn-fail+reason — and **input-not-loaded(restart)**: the
  monitor_runtime mtime-vs-splunkd-start heuristic now also covers the
  poller (handler GET `inputs_restart_needed`, new brprobe `poller_loaded`
  preflight row: "app inputs.conf changed after splunkd started — restart
  splunkd to load the automatic poller/monitor inputs").
- **Ciphertext path resolver + landing assertion.** Handler AND poller
  resolve app-local `passwords.conf` FIRST, then `system/local/
  passwords.conf` (splunkd may place the storage/passwords entry in
  either); POST ASSERTS the stanza actually landed (nowhere → honest 502,
  nothing reported as stored) and names the real path in `stored_at`
  (path only, no secret).
- **ROOT CAUSE fix — naive SPLUNK_HOME env default.** The poller/handler
  used `os.environ.get("SPLUNK_HOME", "/opt/splunk")`; on a `/u01/splunk`
  node the scripted-input child can lack SPLUNK_HOME in env → the poller
  resolved `/opt/splunk` → passwords.conf "not found" → silent quiet-exit
  "not configured" forever while the handler (splunkd env, correct home)
  showed stored ok. Both files now derive robustly: sane env (containing
  `etc/apps/bucket_roller`) wins, ELSE derive from the file's own location
  (four levels up), ELSE `/opt/splunk`; a wrong/absent env is NEVER
  silently trusted — the mismatch is noted (`home_note` in
  cm_poll_status.json + main log, state `wrong-home` in the UI/counter,
  "check the service environment / restart splunkd"). Audit of the other
  bin scripts: the 4 CSCs already derive (v1.3.2 precedence) — only the
  two v1.6.0 files carried the naive pattern.
- **ROOT CAUSE fix — env-dependent crypto import (KeyError: 'SPLUNK_DB').**
  The `splunk.clilib` import (and its sys.path setup) depended on the
  SPLUNK_HOME env: orchestrator live repro `env -u SPLUNK_HOME` → "Splunk
  python crypto module unavailable" → decrypt-failed → no rows. Hard
  proof on p1: `cli_common` reads `os.environ["SPLUNK_DB"]` AT IMPORT TIME
  → `KeyError: 'SPLUNK_DB'` in bare/manual children (splunkd exec children
  have it). Handler AND poller now (a) insert the RUNNING python version's
  `<home>/lib/python3*/site-packages` into `sys.path` before any clilib
  import (p1 carries 3.7 AND 3.9 dirs — the wrong one shadows the
  interpreter's packages), and (b) setdefault `SPLUNK_HOME` / `SPLUNK_DB`
  / `LD_LIBRARY_PATH` before the import. Decrypt-failed WARNs are UNMASKED:
  real exception type + message (no secret in import/decrypt exceptions)
  instead of the misleading generic "module unavailable". The
  immediate-poll spawn sets `SPLUNK_HOME` + `SPLUNK_DB` +
  `LD_LIBRARY_PATH=<home>/lib` explicitly and prefers Splunk's own
  `bin/python3` (live-proven: splunk python needs its lib dir for
  `libssl.so.1.0.0`; the brstart-style blanket LD_* strip killed the first
  live immediate poll). README manual one-off now names the verified
  invocation: `SPLUNK_HOME=… SPLUNK_DB=… LD_LIBRARY_PATH=…
  $SPLUNK_HOME/bin/python3 <app>/bin/cm_replication_poll.py`.
- **ROOT CAUSE fix — exec bit on scripted .py.** Root cause for
  scheduled silence: Windows-zip flatten drops +x, and scripted inputs exec
  the `.py` directly via shebang — a flattened `cm_replication_poll.py`
  never runs. All repo `bin/*.py` now ship 755; brprobe's `script_exec`
  preflight gate covers ALL `bin/*.py` AND `*.sh` (WARN names
  `chmod 755 <app>/bin/*`); README mode-bits note extended to `.py`.
- Live-proven stanza shape: splunkd writes
  `[credential:bucket_roller_cm:cm_credentials:]` WITH the trailing colon —
  the resolver's exact match is kept, the colon-less variant tolerated.
- **Poller provenance:** one `CM_POLL` audit line per run (ok + counts /
  fail + reason code / not-configured — never the secret).

### Fixed
- **Two credential channels, one blind to the other (shell unification).**
  `bucket_roller.sh`'s replication proof (in-run AND `--verify`) now
  resolves the STORED CM Setup credential when env/flags/file credentials
  are absent — `cm_replication_poll.py --resolve-for-shell` (app-local then
  system-local passwords.conf, in-memory `clilib.decrypt(setEnv=True)`;
  plaintext only on the stdout pipe into UNEXPORTED shell vars, never
  env/argv/logs; `rest_curl` already feeds curl via `--config -`). Session
  mode's SKIPPED semantics unchanged. The PENDING wording no longer
  suggests password env vars/flags: "cluster manager not
  configured — save a credential in the app's CM Setup view (session-mode
  nodes: the automatic poller fills this view)".
- **Replication view scoping — an older shell PENDING can never mask newer
  poller verdicts.** Both panels anchor on the NEWEST proof evidence across
  sources: keep window = `max(run_epoch - 120, latest_hdr - 300)` (latest
  proof header, shell OR poller); RUN-boundary behavior survives when no
  newer proof header exists. Summary detail prefers checked counts over a
  stale pending reason.
- CM Setup per-node muted line: "The credential and the automatic checks
  are per-node: save on each indexer whose views you want filled."

### Changed
- CM Setup status line: TWO facts with icon+word — storage (ok) and
  connection (ok)/(warn)/(fail)+reason; Test connection + Poll CM now
  buttons; password field stays write-only/emptied. CM Proof: one muted
  WARN-with-reason line + poller-provenance line; root switched to
  `<dashboard script="bucket_roller_cm_proof.js">` (proven loading
  contract). Brand: warning amber = token `#94530a`, one red CTA per view.
- README: CM-credentials section rewritten (immediate verdict, Test
  connection, Poll CM now, four states, path resolver, manual one-off
  `python3 <app>/bin/cm_replication_poll.py` as the splunk user — automatic
  cadence requires splunkd to have loaded inputs.conf, restart after
  install/upgrade); Feature C documents the stored-credential fallback.
- Version 1.6.1 → 1.6.2 everywhere current (app.conf, bucket_roller.sh
  header+VERSION, 6 bin scripts, 7 view footers, README --version).
- br-m4 suite: pins → 1.6.2; t10 extended (connection-test verdicts
  200/401/403/500/timeout/tls/dns/conn-refused, store-always, masked
  test-action, spawn-only-on-ok, four-state status, path-resolver fallback,
  action=poll, restart detection, env-guard + unmasked-failure assertions,
  no-secret assertions); t8 poller_loaded row (8 preflight rows) +
  script_exec .py coverage; NEW t11-unify.sh (stored-cred resolver stubbed
  into the shell proof path, old wording gone, scoping query-shape pins).
  rerun-all 533/533 PASS.

### Live proof + clicktest (p1, Splunk 9.4.16, 2026-12-22)
- Immediate connection verdict, Test connection, Poll CM now (both views),
  four-state status, wrong-password http-401 honesty, clear → not
  configured, restore → ok + immediate poll: Playwright clicktest on p1's
  UI, evidence rehearsal-evidence/132–141 + console-demo-v162.txt (console
  clean bar the platform RecentlyViewedKO 503; restart-window
  ERR_CONNECTION_REFUSED documented).
- Root causes proven fixed live: scheduled poller ok after restart
  (607–611 buckets / 7 indexes); manual poll with `env -u SPLUNK_HOME
  -u SPLUNK_DB` + Splunk python works (import guard setdefaults); README
  invocation works; 9.4.16 writes the ciphertext to APP-LOCAL
  passwords.conf (no system/local file); zero plaintext in
  audit/main/launcher logs. Lab left in the good state (the stored credential
  restored, poller ok).

## 1.6.1 — 2026-12-22

### Fixed (live-proven p1 search-bar bug, 2026-12-22)
- **Macro invocation — pipe-less definitions, bare backtick usage.**
  `br_capture` / `br_verify` definitions no longer start with `| ` — they
  expand to `dbinspect index=$IDX$ | …` and are invoked in the search bar as
  BARE backtick macros: `` `br_capture(<idx>,<run_id>)` `` /
  `` `br_verify(<idx>)` `` (no leading pipe). Live evidence (p1, 2026-12-22):
  `| `br_verify(x)`` expanded to `| | dbinspect …` (SearchParser: missing
  command before '|'), and the leading-pipe definition invoked bare expanded
  to `| dbinspect …`, which dbinspect rejects ("must be the first command of
  a search"). The pipe-less bare-macro form is proven working: the full
  pipeline dispatched in the bar completed and brverify emitted its honest
  refusal row. REST /search/jobs dispatch tolerates the leading-pipe form —
  the Start Migration JS postJob keeps it, unchanged (search-bar vs REST
  pipe-semantics asymmetry, documented in the macros.conf header).
  Definitions otherwise byte-identical to v1.5.6 (incl. the `"\\1"`
  replacement); Start Migration rendered fallback + macros.conf header usage
  now show the bare forms. br-m4 t9 pins updated: definition ≡ JS
  dbinspectPipeline()+tails MINUS the leading `| `, bare usage-string
  assertions (+ no-`| ` regression pin), backslash pin unchanged.

### Changed (cosmetic — v1.6.0 verifier review notes)
- README "Encryption (the facts)" block trimmed to two sentences.
- CM Setup view `<description>`: dropped the storage sentence already
  carried by the single muted body note ("stored encrypted by Splunk —
  never displayed again").
- Version 1.6.0 → 1.6.1 everywhere current (app.conf, bucket_roller.sh
  header+VERSION, 6 bin scripts, 7 view footers, README --version).

## 1.6.0 — 2026-12-22

### Added (2026-12-22: CM credentials in the app, Splunk-encrypted, so all checks can run)
- **CM Setup view** (`bucket_roller_cm_setup.xml` + `bucket_roller_cm_setup.js`,
  nav entry): CM base URL / username / password form; Save POSTs same-origin +
  CSRF to the app's custom REST endpoint; masked status (`user@host`) with the
  single storage note "stored encrypted by Splunk — never displayed again";
  Clear button. Password write-only: never displayed after save, never
  logged, never in a URL. Link from CM Proof.
- **Custom REST handler** `bin/cm_credentials_handler.py` +
  `default/restmap.conf` `[script:brcmcreds]` (admin-only capability
  `bucket_roller_cm_creds` in `default/authorize.conf`, enforced by splunkd
  via restmap `capability =`) + `default/web.conf` `[expose:br_cm_credentials]`
  (the Splunk Web `__raw` proxy is whitelisted from web.conf expose stanzas —
  lab finding 2026-12-22: without it the UI gets 404 while mgmt REST works). POST stores through Splunk's NATIVE
  `storage/passwords` endpoint with the requesting admin's session — splunkd
  encrypts server-side ($7$, AES-GCM), CIPHERTEXT ONLY at rest in
  `local/passwords.conf`; non-secret metadata in `local/cm_credentials.conf`;
  audit `CM_CREDS_SAVED` / `CM_CREDS_CLEARED` (user@host only). GET returns
  masked status only (never fetches clear_password). DELETE removes both.
- **Opt-in CM replication poller** `bin/cm_replication_poll.py` (scripted
  input, interval=300, ENABLED but quiet-exit without stored creds —
  zero-credential session mode untouched). Reads the $7$ blob from
  passwords.conf, decrypts IN MEMORY via Splunk's own
  `splunk.clilib.cli_common.decrypt(setEnv=True)`; GETs
  `/services/cluster/master/buckets?count=-1`; per-bucket `peers_total`
  (peers.*.server_name foreach idiom), per-index total/replicated(>=2)/pct +
  lagging list. Writes `bucket_roller_cm_replication.tsv` in the EXISTING
  `bucket_roller:replication` row contract (Replication view fills unchanged)
  and `bucket_roller_cm_counter.tsv` (new sourcetype `bucket_roller:cm_counter`,
  props/transforms + monitor stanza). TLS verify default ON
  (`br_tls_verify=false` override). Unreachable/refused → honest WARN, no
  crash loop, no secret in errors.
- **CM Proof live counter panel** over `bucket_roller:cm_counter` (latest
  poll, X-of-Y + pct per index, WARN/NO DATA honest states) above the
  paste-queries (kept as zero-credential fallback).
- `write_inputs_override()` + brprobe `MONITORED_FILES` extended 5 → 7
  monitor stanzas (custom-SPLUNK_HOME self-heal covers the poller's files).
- **Mechanism proof (p1, Splunk 9.4.16, live)**: no `splunk encrypt` on this
  build; `show-encrypted`/`show-decrypted` exist; clilib has `decrypt()` but
  no encrypt counterpart; every conf read path (btool / EAI configs /
  clilib getConfKeyValue) returns RAW $7$ for custom confs — storage/passwords
  chosen (native server-side encryption, no plaintext argv). Evidence:
  `/tmp/opencode/audit-20261222/cred-proof/` (PROOF.md + NN.log); all proof
  artifacts cleaned, lab restored.
- README "CM credentials" section; version bump 1.5.6 → 1.6.0 everywhere it
  pins the current version (app.conf, sh header+VERSION, 4+2 bin/*.py,
  6+1 view footers, README --version).
- br-m4 suite: pins → 1.6.0, t8 stanza counts 5 → 7; NEW t10-creds.sh
  (handler roundtrip with stubbed Splunk plumbing, masked-status leak test,
  poller row-contract vs transforms regexes, opt-in quiet exit, no-creds
  session-mode regression, conf wiring, XML/JS/bash/py sanity).

## 1.5.6 — 2026-12-22

### Added (usability — 2026-12-22, live migration)
- **Search macros for the session-mode pipelines** (`default/macros.conf`):
  typing the long step-1a/step-2 SPL pipelines by hand proved too slow during
  a live migration. Shipped short forms, expanding byte-identically to the
  pipelines the Start Migration view dispatches (`dbinspectPipeline()` +
  tails in `appserver/static/bucket_roller_start_migration.js`):
  - ``| `br_capture(<idx>,<run_id>)` `` — PRE capture + `collect` into
    `index=bucket_roller` (2 args: IDX, RUNID);
  - ``| `br_verify(<idx>)` `` — POST verify (1 arg: IDX).
  The rename between them stays `| brstart indexes=<idx> mode=session`.
  Definitions store the search-bar string verbatim (incl. the `replace()`
  replacement `"\\1"`): the macros.conf spec defines no backslash-escape
  layer for conf values (docs.splunk.com Admin/Macrosconf — `definition` is
  the literal expansion string, `$arg$` substitution is textual).
- Start Migration view: the session SPL-fallback guidance now names the two
  short macro forms beside the long fallback pipelines (rendered text;
  equivalence pinned by br-m4 t9-macros.sh).
- Version bump 1.5.5 → 1.5.6 everywhere it pins the current version: app.conf
  [launcher], bin/bucket_roller.sh VERSION= + header, all bin/*.py VERSION
  consts + headers, all six view footers, README --version line.

## 1.5.5 — 2026-12-22

### Fixed (incident 2026-12-22, bn747t, Splunk 9.4.17, /u01/splunk)
- **Dead-button handler-binding class of bug** (Start Migration view JS):
  `init()` bound the probe/session click handlers LAST — after an unguarded
  `cta.disabled = true` deref of `#br-start-cta` and after dispatch code that
  can throw. Any throw/missing element before step 4 killed ALL handler
  binding silently (dead "Test ingestion now" button, clean console). Now
  every click handler (`#br-start-cta`, `#br-session-start`,
  `#br-session-verify`, `#br-probe-run`) binds FIRST, each null-guarded; the
  candidate-list dispatch runs LAST and any failure renders an honest fail
  message into `#br-start-list` (guarded) without preventing handler binding.
  Every `querySelector` deref in `init()` is guarded.
- **`ready()` no longer dies silently**: when the 150-poll budget expires
  without `#br-start`, it writes a visible fail status into `#br-start-status`
  if present ("view markup never materialized — use the SPL fallback anchor
  on this page"), else `console.warn`.
- **Probe exit-path audit**: every `probeRun`/`confirmIngestion` exit reenables
  the button and clears `probeBusy`; the missing class — a synchronous throw
  out of `postJob` leaving `probeBusy` stuck — is now caught in both. Timings
  (30 s postJob timeout, ~240 s confirm window) and verdict semantics unchanged.

### Added
- **`monitor_runtime` preflight row** (brprobe): filesystem-only, zero-credential
  staleness heuristic — `local/inputs.conf` mtime vs splunkd's last start
  (`var/run/splunk/splunkd.pid` mtime; fallback `var/run/splunk` dir mtime,
  labelled approximate; neither stat-able → NOTE with reason). Conf newer than
  start → WARN ("restart splunkd and re-run this probe"): the self-heal fixes
  the conf ON DISK but the RUNNING splunkd keeps the stale packaged monitor
  stanza until restart — the incident showed green btool checks over an empty
  index. Older/equal → OK; conf absent (default-path host) → OK ("packaged
  stanza in use"). Non-fatal: never blocks the probe line write.
- **`script_exec` preflight row** (brprobe): mirrors brstart's exact
  `os.access(X_OK)` gate on `bin/bucket_roller.sh`. Finding: a zip
  extracted on Windows flattens unix mode bits → script lands 0644 → brstart
  refuses "migration script not found or not executable" while brprobe stayed
  green (it invokes `bash SCRIPT` explicitly). Missing/non-exec → WARN naming
  the `chmod 755 <app>/bin/*.sh` fix; non-fatal. README install section carries
  the same mode-bit note.
- Version bump 1.5.4 → 1.5.5 everywhere it pins the current version: app.conf
  [launcher], bin/bucket_roller.sh VERSION= + header, all bin/*.py VERSION
  consts + headers, all six view footers, README --version line.

## 1.5.4 — 2026-12-22

### Changed (cosmetic — no logic changes)
- Historical version annotations moved from rendered/description text into
  XML comments (`<!-- ... -->`) so they no longer surface as page text:
  Parity view — the "v1.4.0" scoping tag and the "v1.5.0 SESSION MODE"
  sentence above the footer moved into a comment; Start Migration view —
  the two "v1.5.0 adds …" history sentences moved out of `<description>`
  into a comment; CM Proof / Parity `<description>` version prefixes
  ("v1.5.0", "(v1.4.0)") dropped (history already preserved in existing
  comments). Rendered guidance elsewhere unchanged; current-version footers
  kept as-is.
- Lab IPs/hostnames scrubbed from source comments (comments only — rendered
  text unchanged): CM Proof comment "CM 172.20.20.91 recon 2026-12-16" →
  "lab CM recon 2026-12-16"; Start Migration comment "lab finding on p1" →
  "lab finding".
- Version bump 1.5.3 → 1.5.4 everywhere it pins the current version: app.conf
  [launcher], bin/bucket_roller.sh VERSION= + header, all bin/*.py VERSION
  consts + headers, all six view footers, README --version line.

## 1.5.3 — 2026-12-22

### Added
- **CM Proof replication counter** (`bucket_roller_cm_proof.xml`): new section
  "0 — Replication counter (run first during replication)" ahead of the
  per-bucket proof query — two paste-ready queries in the operator's own CM
  session, same `| rest /services/cluster/master/buckets` + foreach peers
  idiom as section 1: (a) per-index counter — one row per index with
  `total_buckets` / `replicated` / `pct` ("X of Y buckets replicated",
  `count(eval(peers_total>=2))`); (b) lagging-buckets drilldown —
  `| where peers_total<2 | table title, m_index, peers_total` for diagnosing
  stuck counts. Guidance: run on the CM's Splunk UI in your own session, time
  range All time, re-run every ~5 minutes during replication; done =
  `replicated == total_buckets` (pct 100.0). Added 2026-12-21 for
  the bn747t-scale migration (~12,847 buckets, multi-TB indexes), where the
  full per-bucket proof table is unwieldy to watch progress.
- Version bump 1.5.2 → 1.5.3 everywhere it pins the current version: app.conf
  [launcher], bin/bucket_roller.sh VERSION= + header, all bin/*.py VERSION
  consts + headers, all six view footers, README --version line.

## 1.5.2 — 2026-12-21

Two hardenings of the "Test ingestion now" probe path — lab incident 2026-12-21
(p1): the button sat on "Running ingestion preflight + writing a probe line…"
forever.

### Fixed
- **postJob() client-side timeout** (`bucket_roller_start_migration.js`): the
  POST /search/jobs dispatch via splunkweb can HANG (the job never reaches
  splunkd) and the fetch had no timeout, so the button spun forever. The fetch
  now runs under an `AbortController` with a 30 s budget; on abort the status
  names the suspect ("server did not answer within 30 s — splunkweb/splunkd may
  be wedged; check the node (splunk status, splunkd.log)"). All pre-existing
  error paths byte-compatible; browsers without AbortController keep the old
  behaviour.
- **jobState() dispatchState feedback** (`bucket_roller_start_migration.js`):
  the poll loop only recognised DONE/FAILED and otherwise polled silently every
  500 ms — with a deadlocked search queue (base_max_searches slots exhausted by
  zombie QUEUED/PARSING jobs) the user got zero feedback that their job was
  QUEUED; on a customer node that reads as "the button does nothing". jobState
  now takes an optional 4th arg `onState(state)`, fired ONLY on dispatchState
  transitions (never per poll), and the probe call site wires it to a warn
  status ("search job dispatched but QUEUED behind other searches
  (dispatchState=QUEUED) — node may cap concurrent searches; close extra
  bucket_roller tabs"). Other jobState call sites unchanged.

### Changed
- Version bump 1.5.1 → 1.5.2 everywhere it pins the current version: app.conf
  `[launcher] version`, `VERSION=` in `bin/bucket_roller.sh` + header line 3,
  `VERSION` + header tag in all four `bin/*.py` CSCs, all six view footers,
  README `--version` output line. Historical "v1.5.x adds …" annotations kept.

## 1.5.1 — 2026-12-21

Two fixes; no behaviour change outside the two items below.

### Fixed
- **CM Proof view — lab residue removed from customer-facing text**
  (`bucket_roller_cm_proof.xml`). The shipped page carried lab internals that a
  customer would see on an audited production box: (1) the CM sign-in guidance
  named the lab cluster manager by IP ("in this lab: 172.20.20.91") — now generic
  ("your cluster manager's Splunk UI"); (2) both paste-ready proof queries (CM
  master + peer-side) hardcoded the lab fixture index `| search m_index="br_fixtures"`
  — replaced with a clearly-marked COMMENTED optional scope line using the
  placeholder `<migrated_index>`, so a customer pasting the query never gets lab
  names in results (SPL comment; drop the leading `#` and set the index to scope);
  (3) the rendered "Lab note: PEER probe evidence (what 172.20.20.92 actually
  serves…)" sentence is stripped from the page — repo/commit provenance now lives
  in a non-rendered XML comment + this CHANGELOG, where it belongs.
- **Overview run summary — `run_end`/`duration_s` no longer inflated by
  INGEST_PROBE** (`bucket_roller_overview.xml`, check-3 finding). `run_end` was
  `max(epoch)` over ALL audit actions in the post-RUN window, so an ingestion
  self-test probe run AFTER a migration stretched "run end" and the duration.
  `run_end` now takes its epoch source from run-related actions only
  (`max(eval(if(action!="INGEST_PROBE",epoch,null())))`); `run_start` behaviour is
  unchanged (`min(epoch)` over the window — the RUN line is its earliest row).

### Changed
- Version bump 1.5.0 → 1.5.1 everywhere it pins the current version: app.conf
  `[launcher] version`, `VERSION=` in `bin/bucket_roller.sh` + header line 3,
  `VERSION` + header tag in all four `bin/*.py` CSCs, all six view footers,
  README `--version` output line. Historical "v1.5.0 adds …" annotations kept.

## 1.5.0 — 2026-12-21

**Session mode — migration verification with ZERO credentials.** Hard deployment
constraint: no credential files, no password env vars, no password CLI flags in the
UI flow. Every search/REST step of the PRE → rename → verify cycle now runs as the
logged-in Splunk user's session (`| dbinspect` executes server-side AS THAT USER).

### Added
- **`brcapture` custom search command** (`bin/bucket_roller_capture.py`). Consumes
  the dbinspect rows of a search pipeline on stdin, writes them to the run file
  `$SPLUNK_HOME/var/lib/bucket-roller/runs/<run_id>.tsv` (dir 0700, files 0600,
  splunk-writable, OUTSIDE the app dir), and re-emits them enriched with
  run_id/phase so a trailing `| collect index=bucket_roller
  sourcetype=bucket_roller:session_snapshot` indexes them. `run_id` optional
  (generated `run_<UTCts>` with collision suffix when absent); the UI passes its
  own millisecond run_id so the status poll can name it. Audits one
  `SESSION_CAPTURE` line per index. Refusals are honest single rows (the brstart
  precedent). Stdlib only.
- **`brverify` custom search command** (`bin/bucket_roller_verify.py`). Consumes
  the POST dbinspect rows, AUTO-DISCOVERS the latest INCOMPLETE session run for
  the requested indexes (no operator run-id copy-paste), compares PRE vs POST per
  bucket and writes: per-bucket `PARITY_DETAIL` lines in v1.4.0's EXACT detail
  format, per-index `PARITY` + `PARITY TOTAL` aggregates (v1.4.0 shapes — the
  Overview tiles parse them unchanged), one `SESSION_VERIFY` summary, and a
  `# phase=VERIFIED` marker that completes the run (discovery skips it next
  time). Verdict rows also come back on stdout. Verdict rules: scope = legacy-at-
  PRE buckets matched POST by `(creationTime, localId)`; warm/cold legacy buckets
  require exact eventcount equality (MATCH / MISMATCH / MISSING); legacy HOT
  buckets get verdict **NOTE** with pre/post/delta — never FAIL (their counts may
  legitimately grow until the splunkd stop; session mode never rolls hot).
- **`--session` flag in `bin/bucket_roller.sh`** — the rename-only half of the
  zero-credential flow: NO REST, NO credential resolution, NO hot roll (audited
  `ROLL_HOT_SKIPPED_SESSION` per index; hot buckets reopen on restart, new
  buckets get the peer GUID natively), usual audited renames + splunkd
  stop/restart. Discovers the session run files per index, marks them
  `# phase=RENAMED` and audits `SESSION_RUN` (run_id + path). CM replication
  proof SKIPPED BY DESIGN (audited `REPLICATION … SKIPPED session-mode` naming
  the CM Proof view). RUN line carries `mode=session`. `--session` + `--verify`
  refuse with exit 1 (session verification is `| brverify`). **All v1.4.0
  flags/audit shapes/exit codes are byte-identical when `--session` is absent.**
- **`brstart` `mode=session`** (`bin/bucket_roller_start.py`) — spawns the script
  with `--session`; `mode=full` (default, the v1.4.0 spelling) keeps exact
  v1.4.0 behaviour. Invalid mode refuses honestly.
- **CM Proof view** (`bucket_roller_cm_proof`, nav entry added) — the session-mode
  replication proof: the exact user-session queries for the cluster MANAGER
  (`| rest /services/cluster/master/buckets` — per-bucket replica count + ≥2
  verdict) and for any cluster member (peer-side `| rest /services/cluster/peer/
  buckets` — cluster-ack semantics, honest that per-indexer replica counts are
  master-only), screenshot guidance, and a panel rendering any census-style
  placement rows already in index=bucket_roller. Zero credentials anywhere.
- **Ingestion self-test — `brprobe` custom search command** (`bin/bucket_roller_probe.py`)
  + a **"Test ingestion now"** button on the Start Migration view. A zero-credential
  end-to-end self-test of the audit-ingestion path (file → inputs.conf monitor
  stanza → index=bucket_roller → visible in search), proving/repairing the classic
  trap: on a peer whose SPLUNK_HOME is not /opt/splunk the shipped config still
  monitors the packaged /opt/splunk path (absent there), so audit lines are written
  but never ingested until the self-heal regenerates local/inputs.conf on a run.
  Preflight checks, each an honest result row (`check,status,detail` + exact fix
  command on FAIL): `log_dir` (resolved dir exists + writable, created if needed);
  `inputs_conf` (regenerates local/inputs.conf through the tool's SHARED generation
  path — new internal `bucket_roller.sh --write-inputs-only` flag calling the
  extracted `write_inputs_override()` function, ONE copy of the logic, no divergent
  duplicate — and mirrors the self-heal removal when resolved dir == default);
  `index_defined` (`splunk btool indexes list bucket_roller` — no auth; missing →
  CM-bundle hint); `monitor_stanza` (`splunk btool inputs list` effective config
  points at the resolved dir, naming a stale /opt/splunk path with the reload truth —
  lab-VERIFIED on p1 Splunk 9.4.16 (gate G4): a running splunkd does NOT pick up
  regenerated monitor stanzas (8+ min un-ingested); restart splunkd to force the
  reload, and after the restart visibility can lag the write by a variable amount on
  sparse/idle indexes — hot-bucket flush cycling, observed up to ~300 s (window ~240 s) — wait and re-run). Then writes ONE `INGEST_PROBE` audit line through the EXACT
  `audit()` writer path (same file/format/sourcetype) with a unique marker (epoch +
  random + node GUID) — grep-verified that no view can read it as a RUN line (every
  run boundary is an exact `action=="RUN"` match). The UI confirms the marker
  reached index=bucket_roller in the logged-in user's session (bounded ~240 s
  auto-rechecks; 80 × 3 s — widened from 10 after the p1 lab showed visibility
  lag of up to ~300 s on sparse/idle indexes, hot-bucket flush cycling). The
  confirmation SPL ends in `| fields action detail _time host sourcetype` —
  load-bearing, not cosmetic: lab-VERIFIED on p1 (gate G3, Splunk 9.4.16) that
  Splunk's search optimizer materializes an extracted field ONLY where the SPL
  references it; the pre-fix search consumed `detail` in JS without naming it
  in SPL, so the field was dropped and the marker match could never hit. Any
  SPL that consumes an extracted field must name it (fields/eval/where). PASS
  shows _time/host/sourcetype/marker, FAIL names the failing
  check + fix. SPL fallback: `| brprobe`.
- **Start Migration view: Session mode section** — two aubergine interface
  buttons (brand: the red CTA stays the view's ONE accent) on the SAME index
  selection: step 1 dispatches the brcapture PRE-capture pipeline (+ collect) and
  then `| brstart … mode=session` (detached rename; survives the splunkd restart
  by design); step 2 dispatches the brverify POST-verify pipeline and reports the
  MATCH/NOTE/MISMATCH/MISSING tally. Step 2 verifies STEP 1'S INDEXES (remembered
  in sessionStorage across the restart window): the legacy list only offers
  indexes carrying GUID-less bucket dirs, and the rename consumes exactly
  those — so after step 1 the index legitimately leaves the list (p1 lab truth,
  gate G2). Honest empty/pending states throughout
  (index-confirmation poll when `collect` consumes the rows; transport-failure
  wording that names the restart window instead of fabricating a status). SPL
  fallback for every step (no-JS path).
- **Parity view: NOTE verdict** — third rex shape for the audit-statement panel
  (`… verdict=NOTE delta=<d>`), aubergine `#3a1030` palette entry, and a
  session-mode paragraph in the view's explanatory text.

### Changed
- **`write_inputs_override()` extracted in `bin/bucket_roller.sh`** — the v1.3.2
  self-heal local/inputs.conf generation block becomes a shared function, called
  by the normal run (`write_inputs_override || exit 1`, byte-identical behaviour)
  AND by the new internal `--write-inputs-only` flag (the brprobe ingestion
  self-test path). ONE copy of the logic, no divergent duplicate. Existing
  fixture suite stays green (t1/t2 exercise the regeneration branch unchanged).
- **Overview replication tiles** — additive SKIPPED case: a session-mode run's
  `REPLICATION … SKIPPED` line renders the tile as "SKIPPED (session mode)" and
  the run-summary row's replication note names the CM Proof view (no PENDING
  misread).
- **Version sync (house rule)** — `VERSION=` bumped in `bucket_roller.sh`,
  `bucket_roller_start.py` (and carried by both new CSCs); `app.conf [launcher]
  version` → 1.5.0 (served by `/services/apps/local/bucket_roller`); every view
  footer → v1.5.0. README "Version sync" now documents the full mapping
  (app inventory + per-component VERSION= + RUN audit line + footers).

### Session-mode run-file contract
`<runs>/<run_id>.tsv`: header `# bucket_roller session run v<ver> run_id=<R>
phase=PRE indexes=<csv> created=<iso>`, column comment, then 8-column TSV rows
(the v1.4.0 eventcount layout: index, bucketId, eventCount, creationTime,
localId, bucketState, pre_legacy, dirName). Phase markers appended as comment
lines: `# phase=RENAMED …` (rename half), `# phase=VERIFIED …` (brverify — run
complete). `BUCKET_ROLLER_RUNS_DIR` overrides the directory.

## 1.4.0 — 2026-12-21

**Root-optional / unprivileged customer mode.** Deployment constraint: the operator
cannot sudo / authenticate as root on customer indexers. The migration tool now
auto-detects its privilege at startup (`EUID`) and runs in one of two postures:

- **Root mode (`EUID == 0`)** — EXACTLY the v1.3.2 behavior: full root posture,
  ownership fixes applied, audit output byte-identical (same `RUN` detail format,
  same actions).
- **Unprivileged mode (customer mode)** — no exit. Startup logs
  `running unprivileged as <user>; root-posture steps downgrade` and audits a new
  `MODE` action (`unprivileged user=<u>`) right after the `RUN` line so the
  timeline views render it. Every ownership step downgrades to a new `CHOWN_WARN`
  audit action + `WARNING` naming the exact admin fix command — a WARN never
  aborts the run. Hard exception: an existing log dir that is NOT writable by the
  unprivileged user is an `ERROR` exit 1 (the monitor stanzas cannot work).

### Changed
- **Dual-mode auto-detection in `bin/bucket_roller.sh`.** The hard root refusal
  is gone; the migration flow (roll-hot → cold-to-warm → stop → GUID rename →
  ownership → start → parity → replication) is operation-order-identical in both
  modes. `splunk stop/start` runs directly when the unprivileged user IS `splunk`
  (the normal customer case); otherwise the historical `su - splunk` path remains.
- **Every chown site is now pre-checked.** Owner already correct for splunk →
  skip (debug log). Root + wrong → today's chown + audit (`CHOWN`/`CHOWN_ERROR`).
  Unprivileged + wrong → `CHOWN_WARN` + WARNING with the fix command
  (`sudo chown … <path>`), run continues. Sites: the runtime log dir, the
  per-index dirs after GUID rename, and the self-heal `local/inputs.conf`
  override (unprivileged creates it splunk-owned 0644 instead of root:root —
  downgrade noted in the same log line).
- **New credential source: `$SPLUNK_HOME/var/lib/bucket-roller/credentials.conf`**
  (splunk-writable, OUTSIDE the app dir so it never rides CM bundles; same
  `KEY=VALUE` format and keys). Chain is now flags > env > `/etc/bucket-roller.conf`
  > var-lib file. The script creates the dir 0700 and the file 0600 (comment
  template) after arg parsing — `--version`/`--help` stay side-effect-free. An
  unreadable `/etc` file logs an explicit WARNING (path + owner + mode + admin
  fix command) and falls through to the var-lib source. The credential-source log
  line now names `file`/`varfile` sources (names only, never values).
- **UI launcher (`bin/bucket_roller_start.py`) no longer uses sudo.** The sudoers
  probe/refusal and the `sudo -n` spawn are removed: the script is spawned
  DIRECTLY as the current user (splunk under splunkd), keeping setsid+nohup,
  `stdin </dev/null`, the launcher-log shape and the flock-refusal semantics.
  The `--version` pre-probe is now a direct call (no sudo). The launcher log gets
  a one-line mode note per launch (unprivileged/root). **The sudoers NOPASSWD
  line is now OPTIONAL** — only relevant to deliberate root-posture installs run
  via the CLI; README "Start migration from the UI" updated accordingly.
- **Version surfaces bumped to 1.4.0**: `VERSION=` in `bin/bucket_roller.sh`,
  `VERSION` in `bin/bucket_roller_start.py`, `app.conf [launcher] version`,
  all five view footers, the Start Migration view JS header.

### Audit schema
- New actions: `MODE` (unprivileged runs only), `CHOWN_WARN` (ownership step
  downgraded; detail names the admin fix command), `THAWEDDB_NOTE` (detection-
  only thaweddb disclosure — see below). No existing action or detail format
  changed — the views' RUN-boundary/timeline queries render the new actions
  without modification (the timeline shows every action at/after the latest
  `RUN` line; `MODE`/startup `CHOWN_WARN` are written after it on purpose).

### Overview tiles + run summary (fix)
- **Root cause of the "Waiting for data..." tiles (evidence-verified on live p1
  via REST, Splunk 9.4.16):** the verdict tiles' SPLs were NOT row-guaranteed —
  `stats sum(...)/latest(...)` over an empty run-scoped stream emits ZERO rows
  (only `stats count` materializes), and a `<single>` panel with zero rows
  renders Splunk's bare empty state instead of an honest verdict. Every tile now
  ends with the house `appendpipe` backstop (appends a `NO DATA` row when the
  stream is empty, placed BEFORE the final `fields` so the inner `count` never
  leaks).
- **New "Run summary (latest run)" row on Overview:** one audit-sourced row —
  run start/end + duration, mode, privilege posture (`MODE` line; legacy runs
  show "root (no MODE line — pre-v1.4.0 run)"), tool version, indexes touched,
  buckets moved, parity delta (post−pre from the scoped `TOTAL` row),
  replication pass/checked (or PENDING reason), and WARN+ERROR audit-line count.
  Run-boundary pattern preserved; every branch `isnotnull`-guarded.

### Parity scoped to migrated buckets (feat)
- **Parity is now SCOPED to migrated buckets — sound on live indexes.** The PRE
  snapshot captures per-bucket identity: rows gain three ADDITIVE columns
  (`creationTime`, `localId`, `bucketState`) — `index`/`bucketId`/`eventCount`
  unchanged, `TOTAL` row keeps its full-sum semantics. The comparison matches
  buckets POST by `(creationTime, localId)` — the pair that survives
  `GUID_RENAME` (bucketId does NOT: its guId segment is the appended directory
  suffix). Hot-at-PRE buckets are excluded (their counts keep growing until
  roll-hot) and NEW POST buckets are excluded (live ingestion lands in fresh
  buckets) — so an index can stay live across the run without false FAILs. A
  scoped PRE bucket missing at POST is a hard FAIL with identity detail; scoped
  totals compare with strict equality. Pending-aware semantics unchanged.
- **Parity view** re-implements the same scoped matching in SPL
  (`ec_creationTime`/`ec_localId`/`ec_bucketState`; pre-v1.4.0 3-column rows fall
  back to whole-index comparison via `coalesce`); `delta_show` = post−pre on the
  matched subset. transforms: `br-extract-eventcount-row` gains optional
  trailing groups — old rows still parse.

### Thaweddb legacy-bucket detection (feat, detection-only)
- **`THAWEDDB_NOTE` audit WARN — honest disclosure of what the migration
  deliberately does NOT touch.** `<index>/thaweddb/` is Splunk's restore path
  for archived/frozen buckets (thawed data is exempt from the aging scheme,
  does not count against the license, and is NOT replicated in a cluster);
  renaming it mid-run would be riskier than the db/colddb path (manifest
  references, per-peer semantics), so the scope stays `db/` + `colddb/`. New
  detection pass (`detect_thaweddb_legacy`, called per selected index at the
  enumeration point, reusing `get_guid` and the `append_guid_to_buckets`
  prefix/suffix convention `db_*|rb_*|tb_*` + instance-GUID suffix): if a run
  finds legacy non-GUID bucket dirs in any selected index's `thaweddb/`, it
  emits ONE audit WARN per index — action `THAWEDDB_NOTE`, index in the
  `target_index` field, detail carrying the count + path list (capped at 5
  entries, then `...+N more`, same house pattern as the parity missing-detail)
  — plus a paired main-log WARNING. Zero found (the normal case — thaweddb is
  usually empty) = completely silent. **Detection only: nothing in `thaweddb/`
  is ever renamed, moved or otherwise modified** — read-only scan, safe in
  both privilege modes; missing/empty/unreadable `thaweddb/` never errors or
  crashes the run (an unreadable dir is noted as a main-log DEBUG only).
  Migration runs only (`--verify` performs no enumeration pass). No existing
  audit action or detail format changed; the views render `THAWEDDB_NOTE`
  without modification.

### Any-GUID rename guard (feat)
- **Renaming is now idempotent per bucket**: a bucket directory that already
  carries a valid GUID anywhere in the name is no longer renamed again — skip
  decisions surface as ADDITIVE audit rows (e.g. `GUID_SKIP`); every existing
  audit row shape stays byte-identical (`GUID_RENAME`, `GUID_RENAME_ERROR`, per-index `PARITY`,
  `SNAPSHOT` PRE/POST, `MODE`, `CHOWN`, `CHOWN_WARN`, `REPLICATION SUMMARY`).

### Legacy-only parity scope (feat)
- **The console's parity comparison is scoped to buckets that were LEGACY at
  PRE** — the bucket directories the run actually renames (carrying no valid
  GUID anywhere in the name at PRE time). The PRE snapshot records this as a
  7th TSV column `pre_legacy` (1/0 on PRE rows, blank on POST rows; additive —
  older rows still parse).
- **The Parity view mirrors the scope**: the index-level totals panel's PRE
  side is now legacy-at-PRE-scoped (rows without `ec_pre_legacy` — pre-v1.4.0
  snapshots — fall back to whole-index comparison via `isnull`).

### Per-bucket pairwise parity panel (feat, view)
- **New panel in `bucket_roller_parity`** — the per-bucket parity requirement:
  see each legacy bucket's PRE vs POST count individually (`bucketleg1 == bucketleg1_guid`),
  not just index totals. Latest run's PRE rows with `ec_pre_legacy=1` (hot
  exclusion kept) joined to POST rows on `(ec_index, ec_creationTime,
  ec_localId)`; one row per legacy bucket with verdict MATCH / MISMATCH (with
  delta) / MISSING@POST. The index-level totals panel + GRAND TOTAL stay.
- transforms: `br-extract-eventcount-row` gains the optional trailing group
  `ec_pre_legacy` (`[^\t]*` — tolerates a blank or absent 7th column); 3/4/5/6
  -column rows still parse (verified against all row shapes).
- **Audit: `PARITY_DETAIL` — the same pairwise view as audit lines (the
  per-bucket parity detail, in audit form).** ONE `PARITY_DETAIL` row per compared legacy
  bucket — `<pre-dir> eventcount=<N> -> <post-dir> eventcount=<N>
  verdict=MATCH|MISMATCH` (MISSING: `-> (absent at POST)`) — sorted by
  localId, emitted right before each index's aggregate `PARITY` row. Scope +
  join identical to the aggregate comparison (so verdicts can never disagree
  with the tallies); PENDING-side indexes emit nothing. Dir names come from a
  new ADDITIVE 8th TSV column `dirName` (the dbinspect path basename Splunk
  reported at that snapshot — no name reconstruction; older rows still parse),
  rows without it fall back to `<bucketId> (creationTime=<C>, localId=<L>)`.
  Console + every existing audit shape stay byte-identical (audit-only).
- **PARITY_DETAIL in the UI** (added so the same detail renders in the UI).
  **Movements view**: `PARITY_DETAIL` joins the action dropdown,
  the movements filter and the Index dropdown's dedup search — the table
  renders `when action target_index detail` verbatim (unchanged); the Overview
  MOVEMENTS tile still counts movements only. **Parity view**: NEW panel after
  the pairwise panel — "Per-bucket parity audit statement (latest run)" — reads
  the audit rows directly (`sourcetype=bucket_roller:audit action=PARITY_DETAIL`,
  audit-side RUN boundary, Movements-style): two rex attempts + coalesce parse
  the detail into Time | Index | PRE bucket | PRE count | POST bucket | POST
  count | Verdict | Detail (verbatim, wrap) — the detail string carries both
  directory names, so already-indexed data renders WITHOUT re-ingestion (no
  eventcount-row / `ec_dirName` parsing). MISSING shape: post side
  `(absent at POST)`, count `—`. Verdict palette identical to the pairwise
  panel (MATCH #1d7348, MISMATCH/MISSING #d8232a); NO DATA row like the other
  panels. README view-description sections updated.

### Overview view review fixes (fix)
- **M1 — replication tile stuck on PENDING**: the tile's rex anchored `$`
  could never match the `REPLICATION SUMMARY` detail, which carries a
  `waited=/interval=/attempts=` suffix; anchor dropped (prefix extraction of
  checked/pass/fail).
- **M2 — "indexes" column overcounted**: the run-summary `dc()` counted EVERY
  audit `target_index`, including the `SNAPSHOT` PRE/POST labels, `PARITY
  TOTAL` and `REPLICATION SUMMARY` rollups — a 5-index run rendered 9. Scope
  is now distinct `target_index` over per-index processing actions
  (`COLD_TO_WARM`/`GUID_RENAME` families + per-index `PARITY`, which covers
  every selected index of a migrate run); rationale in an XML comment.
- **m4 — WARN+ERROR count incomplete**: added `THAWEDDB_NOTE` (audit WARN)
  and per-index `PARITY` FAIL rows (`FAIL missing=…` / `FAIL delta=…`; TOTAL
  excluded — rollup, would double-count).
- **m5 — replication PENDING reason dropped**: the computed `repl_note` is now
  surfaced as a "replication note" column next to the replication verdict.
- **m6 — NO-RUN backstop mislabeled**: the empty-window appendpipe set
  pre-rename field names (`run_started`, `idx_count`, …) after `table`+
  `rename`, creating stray columns; it now fills the rendered labels.
- **m8 — "as root" wording dropped** from all view empty-state texts (root is
  optional since v1.4.0). **m7/n1 — comment sync**: nav header comment
  v1.3.2 → v1.4.0; `commands.conf` no longer claims the CSC elevates via
  sudoers (sudo is gone from the launcher).
- **BUG — UI-dispatched runs inherit splunkd's `LD_*` env** (p1 clicktest
  2026-12-21): the CSC spawn passed splunkd's environ through to the script,
  including `LD_LIBRARY_PATH=/opt/splunk/lib` (bundled old OpenLDAP libs) —
  every system curl died at the dynamic linker (`liblber.so.2: version
  OPENLDAP_2.200' not found`, rc=1), so rest_roll_hot errored, PRE/POST
  dbinspect snapshots failed (parity degraded to PENDING) and the CM
  reachability check false-"not reachable". `bucket_roller_start.py` now
  strips every `LD_*` var before spawning. SSH/CLI-dispatched runs (clean
  env) were unaffected.

## 1.3.2 — 2026-12-21

**All runtime files move into Splunk's own var tree — hardened-host fix.** The
deployment constraint: monitor inputs (and the UI launcher's lock probe) run as the
`splunk` user, and on hardened hosts `/var/log` is often not readable/writable by
that user — the old default log dir simply did not work there. Everything the tool
writes now lives in one directory under Splunk's own var tree:
`$SPLUNK_HOME/var/log/bucket_roller` (standard install:
`/opt/splunk/var/log/bucket_roller`).

### Changed
- **Runtime dir relocated.** Moved from the system log dir to
  `$SPLUNK_HOME/var/log/bucket_roller`: main log, audit log, both eventcount TSVs,
  the replication TSV, the CSC launcher log (`bucket_roller_launcher.log`) and the
  whole-run lock (`bucket_roller.lock`). The script (root) creates the dir on every
  start as `splunk:splunk` mode `0755` and writes report files `0644` (lock stays
  `0666`), so the splunk user reads/writes everything by construction — no manual
  `chmod`/`touch` prerequisites left for the launcher log.
- **Monitor stanzas repointed.** All 5 stanzas in `default/inputs.conf` now monitor
  `/opt/splunk/var/log/bucket_roller/<same filenames>` (same index, same
  sourcetypes).
- **Self-healing `local/` override.** Whenever the tool's resolved log dir differs
  from the packaged default (custom `SPLUNK_HOME`, or a `BUCKET_ROLLER_LOG_DIR`
  override — mounted volumes, dedicated log mounts), the script regenerates
  `$SPLUNK_HOME/etc/apps/bucket_roller/local/inputs.conf` on every start with the
  same 5 stanzas pointed at the resolved dir (byte-identical each time, root-owned
  `0644`). Customers with a non-default SPLUNK_HOME or log location therefore edit
  NOTHING by hand; when the resolved dir IS the packaged default no `local/` file
  is written. The override survives app redeploys only insofar as the dir differs —
  redeploys may wipe `local/`, and the next run recreates it. Indexer-cluster note
  in README: bundle distribution lands in `etc/peer-apps` and never touches
  `etc/apps`, so the per-instance override survives bundle pushes.
- **UI launcher follows the new defaults.** `bin/bucket_roller_start.py` derives
  its launcher-log path and lock-probe path from the same `SPLUNK_HOME` /
  `BUCKET_ROLLER_LOG_DIR` / `BUCKET_ROLLER_LOCK` resolution as the script, and
  creates the runtime dir when missing (first-ever UI launch before any root run).
  Its unwritable-launcher-log refusal names the new path.
- **Self-heal symmetry: reverting to the default log dir cleans up (verifier
  follow-up).** Dropping `BUCKET_ROLLER_LOG_DIR` (or a custom SPLUNK_HOME moving
  back to the default) makes the next start remove the stale tool-generated
  `local/inputs.conf` — otherwise the monitor stanzas would keep pointing at
  the abandoned dir. The removal is noted in the main log only (no new audit
  action type; audit schema and transforms unchanged).
- **Startup writability preflight (verifier follow-up).** Every resolved output
  path (log dir, main/audit logs, both eventcount TSVs, the replication TSV,
  the lock) is checked writable BEFORE any mkdir/mutation and before the lock
  is acquired. A read-only log location with overridden log/audit paths now
  exits 1 naming the offending path, instead of continuing silently and
  finishing without report files (the TSV redirects had no guard).
- **Sandbox caveat (disclosure, v1.3.1 precedent).** The ownership proof ran
  under an unprivileged user namespace, which maps a single uid: dir/file
  ownership is therefore proven as "the uid splunk resolves to in that
  namespace" plus the mode fixes (0755 dir / 0644 files / 0666 lock) — not as
  a real root≠splunk separation. The mode bits are what guarantee splunk-user
  access regardless of owner; live verification on a real multi-uid host is
  part of the clicktest.
- **Root-only credential file — UI-launched runs can now record parity +
  replication proofs.** The Start Migration CTA spawns the script via `sudo -n`,
  which strips the environment: every UI-launched run lacked `SPLUNK_MGMT_*` /
  `CM_*` credentials, so eventcount parity recorded PENDING-no-credentials and
  the replication proof stayed PENDING — for every UI launch (CLI runs with env
  credentials worked fine). The script now reads an optional root-only
  credential file (`/etc/bucket-roller.conf`, override `BUCKET_ROLLER_CONF`;
  keys `SPLUNK_MGMT_USER`, `SPLUNK_MGMT_PASS`, `CM_HOST`, `CM_PORT`, `CM_USER`,
  `CM_PASS`; `KEY=VALUE` lines, `#` comments, grep/sed parsing — no jq), so
  **UI-launched runs can record eventcount parity + replication proofs via a
  root-only credential file — no sudoers `env_keep` needed.** Precedence:
  explicit flags > environment > file (one resolution point; the parity and
  replication paths consume the resolved credentials exactly as before).
  Posture: root-owned `0600` required — a group/world-readable file logs a
  WARNING naming the path + required mode but keeps working. The file lives
  OUTSIDE the app dir on purpose: app contents ride CM bundles to every cluster
  peer, credentials must NEVER do that. The main log names only which SOURCE
  (flags/env/file) supplied each credential group — secret values are never
  logged.
- **Calaguard branding — app icon, license/NOTICE, header logo.** The Splunk
  app list and app menu now show the official `calaguard-app-icon` tile
  (`bucket_roller/static/appIcon*.png`, 36×36 / 72×72 — aubergine tile, white
  ring, red mountains, verbatim from the brand kit, never recoloured). The
  header band of every view now carries the official on-dark horizontal
  Calaguard logo (white ring + wordmark, red mountains) in place of the text
  wordmark; footers stay text. New at the repository root: `LICENSE`
  (Apache-2.0, "Copyright 2026 Calaguard" — identical to the public GitHub
  repo's license) and `NOTICE` (brand assets © Calaguard, all rights reserved;
  bundled fonts SIL OFL 1.1). No behaviour changes to the tool, CSC, SPLs or
  report formats.
- **Bundled font license text.** The full text of the SIL Open Font License
  1.1 is now bundled with the shipped fonts (Archivo, JetBrains Mono —
  `bucket_roller/appserver/static/fonts/`) in that folder's `LICENSE.txt`,
  alongside the existing reference links. No behaviour changes to the tool,
  CSC, SPLs or report formats.
- **Replication verdict now waits (bounded) for the cluster announcement.**
  After Splunk restarts, a peer may not yet have re-announced its renamed
  buckets to the cluster manager — the in-run replication proof used to check
  immediately and could report a false FAIL (every bucket "hosts=1" seconds
  after start; the same buckets show hosts=2 once replication settles). The
  in-run proof now polls the cluster manager until every migrated bucket is
  present on ≥ 2 indexers, or a bounded timeout expires
  (`BUCKET_ROLLER_REPLICATION_TIMEOUT`, default 300 s; poll interval
  `BUCKET_ROLLER_REPLICATION_INTERVAL`, default 15 s — both env-overridable,
  see the README environment table). Each poll attempt is recorded in the
  main log ONLY; the audit rows are still written exactly once at the end and
  the `REPLICATION SUMMARY` detail additionally names the waited seconds and
  poll count. The verdict stays honest: PASS when ≥ 2 indexers is reached,
  else FAIL naming the hosts seen per bucket plus the elapsed wait. The audit
  schema, action types and transforms are unchanged; `--verify` remains a
  single-shot check (it is re-runnable by design).
- **Migration no longer depends on an interactive Splunk CLI session.** The
  roll-hot-buckets step used to run through `splunk _internal call` as the
  splunk user — that CLI form needs an interactive splunk session, which a
  fresh host does not have and every splunkd restart invalidates, so on those
  hosts the step logged `ROLL_HOT_ERROR` (the run itself continued; renames
  and parity were unaffected). It now calls the management REST endpoint
  (`POST /services/data/indexes/<index>/roll-hot-buckets`) with the same
  already-resolved credentials (flags > env > credential file) — session-
  independent, so it works on a fresh host, after any restart, and for UI-
  launched runs under `sudo -n`. Credential hygiene is tightened at the same
  time: authenticated REST calls no longer put the password into the process
  argv (`curl -u`); the basic-auth credential is base64-encoded and fed to
  curl via `--config` from stdin — never argv, echo or logs, no temp file.
  If management credentials are unavailable the step reports an honest named
  error (`ROLL_HOT_ERROR` … no-credentials) and the run continues — never a
  silent success. Audit action types and schema are unchanged; `splunk stop`
  / `splunk start` remain CLI calls (process control — they need no session).
- **Parity and replication views now scope to the latest run via the audit
  log's run boundary.** Both views used to keep every proof row ingested within
  300 s of the newest TSV header — with two runs less than five minutes apart,
  the earlier run's rows leaked into the latest run's window (parity totals
  doubled; per-bucket replication verdicts listed twice). The views now take
  the most recent RUN line in the audit log as the run boundary — the same
  mechanism the Overview tiles already use — and keep only that run's rows.
  With no run recorded in range, they fall back to the previous newest-header
  window so older data still displays.
- **Customer-facing polish.** End-of-run guidance now points at the app's own
  index (`index=bucket_roller` and its sourcetypes) instead of a legacy foreign
  index name; debug noise removed from the launcher log (the completion line is
  plain text and carries the version); audit write failures are surfaced as a
  named warning in the main log and console instead of staying silent — the run
  itself is never affected by an audit-append failure.
- **Platform logo probe resolves cleanly.** The Splunk platform optionally probes a
  legacy asset path (`/static/app/bucket_roller/appLogo.png`); that file is now shipped
  as an exact copy of the app icon, so the optional probe resolves instead of returning
  404 — the browser console stays clean. The tile image itself is unchanged.

### Unchanged
- **Environment overrides keep working exactly as before**: `BUCKET_ROLLER_LOG_DIR`,
  `BUCKET_ROLLER_LOG`, `BUCKET_ROLLER_AUDIT_LOG`, `BUCKET_ROLLER_LOCK` (the lock
  file and launcher log now default under the new dir instead of the system log
  dir; an explicit override still wins).
- Migration flow, prompts, report file formats, audit schema, exit codes, flags —
  all unchanged.

### House-rule sync
VERSION bumped 1.3.1 → 1.3.2 in lockstep: `VERSION=` in `bin/bucket_roller.sh`,
`[launcher] version` in `default/app.conf`, CSC `VERSION` in
`bin/bucket_roller_start.py`, all five view footers + app nav comment, and the
Start Migration JS header comment (was stale at 1.3.0).

## 1.3.1 — 2026-12-20

**Replication proof now works on Splunk 9.4.x** — bug fix, no behaviour changes
elsewhere (report file formats, audit schema, exit codes and flags all unchanged).

### Fixed
- **Replication proof (and eventcount queries) no longer hang and ERROR out on
  Splunk 9.4.x.** The readiness gate inside `rest_csv()` waited for an `isReady`
  field in the search-job JSON — a field Splunk 9.4.x does not return (lab-verified
  on 9.4.16: zero occurrences; job JSON reports `isDone`/`isFailed`/`isFinalized`/
  `dispatchState`). Every dbinspect query therefore burned its full readiness
  budget and was recorded as ERROR ("not ready within ~180s"), breaking both
  `--verify` mode and the replication proof at the end of real migration runs
  (lab consequence: 12/12 (index, GUID) pairs ERROR, checked=0 pass=0 fail=12).
  The gate now waits for `isDone` (9.4.x returns the JSON booleans `true`/`false`;
  `1`/`0` from older releases also accepted), bails out early on `isFailed`, and
  keeps the semantics "wait until the job finished, then read results". It covers
  both callers (replication proof via the cluster manager; eventcount snapshots
  via the local management endpoint), since both go through `rest_csv()`. Note:
  `isFinalized` stays `false` even after `dispatchState=DONE` on 9.4.16, so
  `isDone` — not `isFinalized` — is the completion signal.
- **Empty dbinspect results no longer mislabelled ERROR.** For indexes the cluster
  manager cannot enumerate (lab: `_internaldb`, `audit`, `defaultdb`), Splunk
  9.4.x answers HTTP 200 with a 0-byte CSV body — a successful query with no
  rows. The replication proof treated that like a query failure and wrote ERROR
  rows; it now reports "no rows — nothing to check" (same semantics as the
  existing no-GUID-buckets path, audit note `no-rows-on-cm`). Genuine query
  failures still write ERROR. (Eventcount snapshots keep their conservative
  PENDING-on-empty behaviour — unchanged on purpose.)
- **Readiness budget made honest.** The gate polls at most 31 times with 1s sleeps
  between polls; worst case per poll is curl's 5s max-time, so the hard ceiling per
  query is ~185s — the timeout message now spells that out exactly (the old formula
  said ~180s, off by the 31st poll). Measured reality: dbinspect jobs finish in <2s
  on the lab cluster, so a 12-pair verify typically completes in well under a
  minute; the old message quoted the ceiling ("~180s") while actual consumption was
  ~31s/pair (fast curl + sleep). The message reports MEASURED elapsed time next to
  the ceiling.
- **Start Migration view's JavaScript now loads and runs on Splunk 9.4.x.**
  The view's root was a `<form>`; on 9.4.x the `script=` wiring on a form root
  (without a `<fieldset>`) is ignored — the JS asset is fetched but never
  executed, so the view stayed at its static defaults and the migration CTA
  could not dispatch. The root is now a `<dashboard>` (the view has no inputs),
  so the documented `script=` mechanism is honoured and the view initialises.
  Found by browser clicktest on the lab node (p1, Splunk 9.4.16), 2026-12-20;
  live re-verification pending.
- **Start Migration view's JavaScript had a syntax error and never ran at all.**
  The candidate-row builder in `renderList` was missing a `+` operator between
  `esc(name)` and the string literal that follows it, so the entire view script
  was unparseable (V8: `SyntaxError: Unexpected string`) and none of its code
  executed on Splunk 9.4.x. Found via browser clicktest on the lab node (p1,
  9.4.16) by parse bisect; fixed by inserting the missing operator. Pure syntax
  fix — no behaviour change once the script parses.
- **Interactive index selection no longer spins forever when stdin is not a
  TTY.** The selection loop's `read` returns rc=1 on EOF and the loop only
  continued — a bare non-interactive invocation (piped stdin) hung in an
  endless "Invalid index name. Try again." cycle with no way out (reproduced:
  1200+ iterations in 5s). A TTY guard now refuses such a run up front with an
  honest stderr error and exit 2, pointing at `--indexes` / `--yes`. The
  `--yes` and `--indexes` paths (and the CSC launcher, which always passes
  both) are unchanged; interactive TTY runs are unchanged.
- **Start Migration view's JS no longer misreads Splunk 9.4's job-creation
  response.** POST `/search/jobs` returns `text/xml` by default even when the
  request accepts JSON, so the view falsely reported "session expired" and the
  candidate list never loaded. Fixed by requesting `output_mode=json`
  explicitly on the POST. Lab-proven on p1 (Splunk 9.4.16) by browser
  clicktest: the job was created (201 + sid in `location`) — only the content
  type was misread.
- **Start Migration JS no longer times out on a finished search job.** The view
  polled `/search/jobs/{sid}` under the wrong response key: Splunk 9.4.16
  returns `entry` (singular) where the code expected `entries`, so a job that
  had already finished read as "not done" and the candidate list falsely timed
  out after ~12 s. The poll now accepts both shapes. Lab-proven on p1
  (Splunk 9.4.16) by browser clicktest + REST probe.
- **Start Migration view's search-job polling gave up too early.** The view's
  job poller quit after ~12 s, but the candidate dbinspect query legitimately
  runs longer on real instances — lab-proven on p1 (Splunk 9.4.16): the job
  finished DONE with the correct results just after the JS quit, so the view
  never rendered candidates. The budget is raised to ~60 s (119 × 500 ms
  polls); the honest timeout message is unchanged in shape, only the figure.
- **SPL command renamed `bucket_roller_start` → `brstart`.** SPL command names
  must be alphanumeric only (dev.splunk.com, Custom Search Commands: "Search
  command names can consist of only alphanumeric (a-z and 0-9) characters"), so
  the old name with underscores was never valid SPL. Lab-proven on p1 (Splunk
  9.4.16): `| bucket_roller_start indexes=br_fixtures` FAILED in 41 ms — the
  parser truncated at the underscore into the built-in `bucket` command
  ("Error in 'bucket' command: Invalid argument"), and a control probe
  (`| zzz_test foo=bar` → "Unknown search command 'zzz'") confirmed the
  truncation. The invocation is now `| brstart indexes=<csv>`. The CSC script,
  view and asset filenames (`bin/bucket_roller_start.py`,
  `bucket_roller_start_migration.js` / `.xml`) are unchanged — only the SPL
  command token moved.
- **Start Migration view's JS now surfaces FAILED search jobs honestly.** The
  job poller treated only `dispatchState=DONE` as terminal, so a FAILED job
  (e.g. a parse error) was polled until the ~60 s budget and reported a
  misleading timeout. `FAILED` is now treated as terminal too, with an honest
  error pointing at `/opt/splunk/var/log/splunk/search_messages.log`, where
  dispatch errors land.
- **MAJOR — the whole-run lock can no longer be held hostage by a restarted
  Splunk.** The script holds its lock on a file descriptor (fd 9) that bash
  cannot mark close-on-exec; every child spawned through `su - splunk` (the
  Splunk stop/start paths) therefore inherited it. A daemonized splunkd could
  keep that descriptor — and with it the lock — after the migration script
  exited, so EVERY later run (CLI and the UI launcher) was refused with
  "another run is in progress" until splunkd itself restarted. Every
  `run_splunk` child now closes fd 9 before executing the Splunk command; the
  script keeps its own lock. Sandbox-proven with the real script + a fake
  SPLUNK_HOME: a daemonized child no longer holds the lock after the script
  exits, and a second run acquires it immediately after the first completes.
  (The sandbox test had `su` stubbed — the kernel blocks setgroups in an
  unprivileged user namespace, so the real su cannot run there; the stub
  models only the fd-inheritance property, and the real su path is unchanged.
  Live two-run verification on the lab node is part of the clicktest.)
- **Empty `--indexes` / `--index` values are refused.** `--index ""` or
  `--indexes=` used to collect zero index names and fall through into the
  interactive selection flow; they now exit 1 with an honest error before
  anything is touched (same validation style as invalid index names). Empty
  entries inside a list (e.g. `a,,b`) get an explicit empty-name error.
- **Start Migration candidate list no longer rides on an implicit time
  window.** The view's dbinspect POST now sends `earliest_time=0` and
  `latest_time=now` explicitly — the all-time window the dbinspect quirk
  requires (rows vanish otherwise) and that the script's own REST calls
  already pin — so the candidate list cannot come back silently empty
  because of a default time window.
- **The UI launcher reports spawn failures as honest refusals.** If the
  detached spawn itself failed, the custom search command exited non-zero and
  splunkd could drop its CSV, leaving the view showing "did not finish"
  instead of a reason. It now emits the same `refused: spawn failed: …`
  status row and exits 0, like every other refusal path.

### Provenance note (lab)
The pre-fix replication TSV on the lab node (checked=3 pass=2 fail=1, written
2026-12-20) was a **hand-made UI fixture, not the output of a real verify run**:
the `isReady` gate could not have passed on 9.4.x (any real run ERRORs every
pair, as the 2026-12-20 evening probe showed), the audit cadence (one
REPLICATION_CHECK per ~2s) is incompatible with any per-query budget the gate
imposes, and the report/audit files were regenerated hours after their embedded
timestamps. No real replication verdict had ever been produced on this lab
before 1.3.1.

### House-rule sync
VERSION bumped 1.3.0 → 1.3.1 in lockstep: `VERSION=` in `bin/bucket_roller.sh`,
`[launcher] version` in `default/app.conf`, CSC `VERSION` in
`bin/bucket_roller_start.py`, all five view footers + app nav comment.

## 1.3.0 — 2026-12-20

**Start migration from the app UI** (CLI stays the fallback). The script gains a
non-interactive mode + whole-run lock; the app gains a custom search command
(`bucket_roller_start`) that validates, refuses on lock/sudo problems and spawns the
migration detached via `sudo -n`; the UI gains a fifth nav view with per-index
checkbox selection and a live audit timeline. No changes to the migration flow itself,
prompts (without the new flags), report file formats or audit schema (`bash -n` clean;
shellcheck warning set identical to the 1.2.0 baseline).

### Added
- **Script non-interactive mode** — `--yes` auto-confirms the "Type yes" prompt;
  `--indexes a,b,c` (comma-separated and/or repeatable `--index`) skips the interactive
  selection loop. Every selected name is validated BEFORE anything is touched:
  `^[A-Za-z0-9_.-]+$`, no leading underscore, never an always-exclude index — invalid →
  exit 1 with a clear error (zero side effects, not even a log file). All existing exit
  codes, audit behavior and the flags-absent UX are preserved.
- **Whole-run lock** — the script holds `flock` on `$LOG_DIR/bucket_roller.lock`
  (override `BUCKET_ROLLER_LOCK`, mode 0666 so the splunk user can test it) for its
  entire run; a second concurrent start is refused with exit 1. The CSC tests the same
  lock to refuse overlapping UI starts.
- **CSC `bucket_roller_start`** — `default/commands.conf` + `default/searchbnf.conf` +
  `bin/bucket_roller_start.py` (Python 3 stdlib). Runs as the splunk user: validates
  indexes (same allowlist as the script), refuses if the lock is held, if the script is
  missing, if the launcher log is not writable (with the one-time fix) or if passwordless
  sudo is unavailable (with the EXACT sudoers line needed:
  `splunk ALL=(root) NOPASSWD: <app>/bin/bucket_roller.sh` — probed with a side-effect-
  free `sudo -n <script> --version`), then spawns detached:
  `setsid + nohup + sudo -n <script> --yes --indexes <csv> </dev/null >>/var/log/bucket_roller_launcher.log 2>&1 &`.
  Launcher log lives OUTSIDE the app dir (house lesson: runtime files under etc/apps are
  wiped on redeploy). Prints ONE honest CSV status line (`launched: …` / `refused: …`);
  no mock data anywhere. Stanza/protocol shape is the legacy-app-proven one (live-verified
  on Splunk 9.2.1: python `.py` filename required, `maxinputs=0`, `run_in_preview=false`,
  CSV header line + rows, no `outputheader=true`).
- **Fifth nav view "Start Migration"** (`bucket_roller_start_migration`) — per-index
  checkbox multi-select populated from a local `| dbinspect` search (distinct indexes
  minus the always-exclude set; legacy-bucket count per index = `db_*`/`rb_*`/`tb_*`
  directories WITHOUT a GUID suffix — what a run would touch); "N indexes selected"
  summary; ONE Swiss-red CTA (`#d8232a`, brand rule: one red CTA per view) dispatching
  the CSC via same-origin Splunk REST
  (`POST /en-US/splunkd/__raw/servicesNS/nobody/bucket_roller/search/jobs` → poll
  `dispatchState` → `results`; CSRF via the lab-proved XHR + `X-Splunk-Form-Key` cookie
  contract) and showing the returned status; live status panel: latest-run audit action
  timeline (`bucket_roller:audit`, auto-refresh 30 s via the documented `<refresh>`
  child), honest empty states, never a wall of zeros. JS loads through the documented
  Simple XML root `script=` attribute (inline `<script>` is stripped); if JS cannot run,
  an SPL fallback anchor performs the same action.
- **README** — new section "Start migration from the UI": sudoers prerequisite (exact
  line), launcher-log one-time setup, safety notes (script STOPS Splunk mid-run; the
  detached spawn survived a 42 s splunkd-down window in a legacy-line lab rehearsal —
  systemd-cgroup survival labeled INFERENCE until live-verified), CLI-remains-fallback.

### Changed
- **VERSION bumped 1.2.0 → 1.3.0** (`VERSION=` in `bin/bucket_roller.sh`, mirrored as
  `[launcher] version = 1.3.0` in `default/app.conf` — house-rule sync). Footer version
  bumped in all five views; nav comment synced. `metadata/default.meta` comment no longer
  claims the app ships no search commands. README flags/env/exit-code/dependency tables
  updated (`flock` added to dependencies; `BUCKET_ROLLER_LOCK` env override documented).

## 1.2.0 — 2026-12-20

Customer-proof **UI**: four Simple XML views (Overview, Movements, Parity, Replication) in
the app's nav, branded with the Calaguard kit, all sourced from `index=bucket_roller`.
No changes to the migration flow, prompts, flags or report file formats (`bash -n` clean;
shellcheck output identical to 1.1.0 baseline).

### Added
- **UI** — `default/data/ui/views/`: `bucket_roller_overview` (three latest-run verdict
  tiles — movements count, parity PASS/FAIL/PENDING, replication summary — plus the
  latest-run summary table with the tool version from the audit RUN line),
  `bucket_roller_movements` (audit COLD_TO_WARM/GUID_RENAME table, filterable by action
  and target_index), `bucket_roller_parity` (per-index PRE vs POST counts + delta +
  verdict from the eventcount snapshots, pending-aware GRAND TOTAL row mirroring the
  tool's own comparison), `bucket_roller_replication` (per-bucket rp_verdict table +
  checked/pass/fail summary). App nav in `default/data/ui/nav/default.xml` (the XML
  `<nav><view>` pattern Splunk 9.4 renders; the legacy INI `default.conf` parses but
  renders no in-app view links on 9.4 — verified live on p1); `[ui] is_visible = true`.
- **Brand** — Calaguard tokens only (aubergine `#3a1030` bands, snow ground, granite
  text, success `#1d7348` PASS, Swiss red `#d8232a` reserved for FAIL verdicts, grey
  PENDING). Archivo + JetBrains Mono embedded from `appserver/static/fonts/` (SIL OFL,
  LICENSE shipped) with the brand's system-stack fallback. `calaguard` wordmark footer
  with the app version on every view.
- **Honest empty states** — every proof panel explains what is missing and exactly how
  to produce it (run `bucket_roller/bin/bucket_roller.sh` as root; `--mgmt-*` for
  parity, `--cm-*` for replication). Never a wall of zeros.
- **Latest-run scoping** — all searches bound to the most recent RUN line in the audit
  log (audit events by `audit_epoch`; TSV snapshots by the newest header's ingestion
  time per side, ±300 s), so stale runs and historical report files never leak into a
  proof. `earliest=-30d@d` keeps it index-time cheap; no custom commands.

### Fixed
- **TSV `_time` guard (props.conf)** — Splunk's default parsing treats an epoch-looking
  number anywhere in a line as a UNIX timestamp; real dbinspect bucketIds are bare
  epoch-style numbers (`1734567890.12345`), so eventcount/replication data rows landed
  with `_time` years off (lab proof: bucketId `1765600123.456789` → `_time` 2025-12-13)
  and were invisible to recent-window searches — the parity/replication views would have
  shown false empty states. Both TSV sourcetypes now pin a never-matching `TIME_PREFIX`
  (`^$`), forcing ingestion-time `_time` for every row; real times stay in the extracted
  `snapshot_ts` / `proof_ts` fields. Audit + main-log parsing unchanged.
- **In-app navigation (post-review fix round)** — nav converted from the legacy INI
  `default.conf` to `default.xml`: on Splunk 9.4 the INI file is tolerated but renders
  no in-app view links at all (verified live on p1: app-menu entry present, nav menu
  empty); the XML `<nav><view>` pattern (as shipped by the search/launcher apps)
  renders all four views. Overview: the run-identification table under the tiles is
  now titled "Displayed run — latest RUN line" and carries a `run_epoch` column, so
  the run the three tiles summarize is unambiguous.

### Changed
- **VERSION bumped 1.1.0 → 1.2.0** (`VERSION=` in `bin/bucket_roller.sh`, mirrored as
  `[launcher] version = 1.2.0` in `default/app.conf` — house-rule sync). The version is
  visible in every UI footer and in the Overview latest-run panel (tool version from
  audit data). README gained a UI section.

## 1.1.0 — 2026-12-18

Splunk app packaging + log ingestion into the `bucket_roller` index. No changes to
the migration flow, prompts, flags or report file formats (v1.0.1 UX preserved;
`bash -n` clean, shellcheck profile identical to 1.0.1).

### Added
- **Splunk app directory `bucket_roller/`** (standard layout: `default/`, `bin/`,
  `metadata/`). Install = copy it to `$SPLUNK_HOME/etc/apps/` on every instance that
  runs the script; the tool ships at `bin/bucket_roller.sh` (executable).
- **Monitor-input ingestion (no HEC)** — `default/inputs.conf` watches the five
  log/report files (`/var/log/bucket_roller.log`, `_audit.log`,
  `_eventcount_pre.tsv`, `_eventcount_post.tsv`, `_replication.tsv`) into
  `index=bucket_roller` with distinct sourcetypes (`bucket_roller:log` / `:audit` /
  `:eventcount` / `:replication`). File monitoring buffers naturally across the
  mid-run Splunk shutdown. Non-default `BUCKET_ROLLER_LOG_DIR` is test-only — add
  matching stanzas if used (README).
- **Field extraction** — `default/props.conf` + `default/transforms.conf`: main log
  (`log_ts`/`level`/`message`), audit pipe-line (`audit_epoch`/`audit_iso`/`action`/
  `target_index`/`detail`), eventcount TSV (header `snapshot_label`/`tool_version`/
  `snapshot_ts`, rows `ec_index`/`ec_bucketId`/`ec_eventCount`, `row_type=TOTAL|PENDING`
  markers; comments skipped via `(?!#)`), replication TSV (rows `rp_*`, summary
  `rp_checked`/`rp_pass`/`rp_fail`, pending reason). Never names a field `index`
  (Splunk reserved) — the audited index travels as `target_index`/`ec_index`/`rp_index`.
- **Deterministic line breaking** — every sourcetype pins `SHOULD_LINEMERGE = false` +
  explicit `LINE_BREAKER`. Lab-verified on Splunk 9.4.16: without it, Splunk's default
  date-based segmentation merges timestamp-less lines (eventcount data/TOTAL rows,
  replication rows) into the preceding timestamped line, collapsing a whole report
  file into one event.
- **`default/indexes.conf`** — `[bucket_roller]` stanza so a standalone install creates
  the index; README documents the cluster-manager procedure (`manager-apps` +
  `splunk apply cluster-bundle`) for clustered environments.
- **README**: app install section, version-sync house rule, ingestion table, cluster
  note, proof-search examples.

### Changed
- **Script moved** to `bucket_roller/bin/bucket_roller.sh` (same file, now the app's
  bin script; repo-root copy removed). Standalone behaviour unchanged.
- **VERSION bumped 1.0.1 → 1.1.0** (single source of truth) and mirrored as
  `[launcher] version = 1.1.0` in `default/app.conf`; the two must be bumped together
  (noted in README + app.conf comment).

### Fixed / hardened
- **Report files are now world-readable**: new `make_readable()` helper `chmod o+r`s
  the main log, audit log and all three TSVs after creation (the script runs as root;
  the Splunk monitor inputs run as the splunk user). Never fails the run; appends keep
  the mode. Behaviour-preserving otherwise.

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
