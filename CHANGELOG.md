# Changelog

## v3.2.2

**Fix round (census exclusion-tally gap, CM live proof 2026-12-16).** Suite
155/155 - test 161 added (census_summary DERIVATION pins: same-pass
eventstats + collect pass-through + stats max aggregation +
literal-zero-init forbidden + one-rest guard + ×3-tree lockstep); tests
151/157 pin wording updated for the skip_class scope rule + the
tally-carrying row table.

* v3.2.2: census stanza emits the exclusion tally (census_summary) — no
  silently dropped rows. The reference impl (`br_census.py census_rows`)
  returns an honest `skipped` tally — "every excluded row is COUNTED (the
  operator sees what left the census), never silently dropped" — but the
  `[bucket_roller_census]` stanza filtered rows internally (`where
  isnotnull(m_index) AND NOT match(m_index, "^_")`) and emitted NO tally.
  CM live proof 2026-12-16: 298 master-view rows → 75 census rows; the 223
  internal exclusions were invisible anywhere. Now the stanza classifies
  every row (`skip_class`), counts the SAME three buckets in the SAME
  pipeline pass (`eventstats` — one endpoint read, never a second search),
  CARRIES the seven tally fields on the census rows through the `collect`
  PASS-THROUGH (collect is non-transforming — live-proved on p1 Splunk
  9.4.16: tallies arrive intact after collect) and aggregates them with a
  `stats max()` into ONE summary event per run WHEN at least one row
  survives the scope filter (all-rows-excluded → no summary event: honest
  empty census — see the stanza comment), via `collect ...
  sourcetype=bucket_roller:census_summary` on the EMIT-seam index):
  total_master_rows + unparsable/internal/out_of_scope exclusions +
  emitted_rows + the ok_true/ok_false split. Counts are DERIVED, never
  seeded — a subsearch is a distinct job and CANNOT see parent-stream
  fields (official docs "About subsearches"), so no literal-zero init
  exists anywhere in the summary path. out_of_scope=0 is honest (the
  stanza configures no scope_indexes allow-list). `br_census.py` gains the
  CENSUS_SUMMARY_SOURCETYPE lockstep constant; `savedsearches.conf` mirrored
  across all three trees (lockstep tests 159/161).

## v3.2.1

**Fix round (clicktest finding, 2026-12-16).** Suite 154/154 - test 160
added (note-merge precedence pins: verdict-wins, match-row fall-through,
no-verdict fallback + the run-history consequence).

* v3.2.1: verify-note merge precedence — verdict leg wins. `_join_verify`
  merged proof notes placement-first, so on member nodes the ack-mode
  placement note ("cluster master acknowledged bucket; ...") ALWAYS masked
  the verdict leg's honesty notes (p1 live-proven 2026-12-16): the
  proofs.js legacy-scope pill stayed dead (plain "pending" with raw
  scope-artifact deltas instead of "pending · n/a · legacy scope") and
  `run_verify` counted SUPERSEDED-SCOPE buckets as not_measured instead of
  legacy_pending. Now: the verdict note wins; match rows (`vd.note=""`,
  falsy) fall through to the count/placement ack context; rows without a
  verdict record fall back exactly as before. `br_api.py` mirrored across
  all three trees (lockstep test 146).

## v3.2.0

**CM census (owner hard requirement 3, 2026-12-16).** Suite 153/153 - tests
150-159 added (role gating both directions, stanza↔br_census lockstep, scope
decision + title-parsing honesty, never-fabricate idioms, releases mirror
lockstep). Merges fix/v320-census onto the v3.1.3 line.

* v3.2.0: CM census — measured ≥2-indexer placement proof (owner hard
  requirement 3): role-gated `[bucket_roller_census]` stanza (CM-only, local
  `master/buckets` REST, */10, collect → `bucket_roller_snapshot` as
  `bucket_roller:census_placement`) + `bin/br_census.py` with documented EMIT
  seam (owner decision 2026-12-16: indexes only, no HEC — rows land CM-local
  by design; the requirement-3 proof is searched on the CM at audit time).

## v3.1.3

**Fix round (owner-visible complaints, 2026-12-16).** Developed as "v3.2.0
round B" (ccca99c) before the ship-first split: this fix round ships as
v3.1.3; the census round takes v3.2.0 later. Suite 143/143 - tests 136-149
added (backfill join + honesty gates, vol ladder/edges, legacy suppression,
lockstep + no-regression pins).

* **Run history backfills event counts**: the verify registry + settled
  per-dir verdict records now join into a per-run summary - `N buckets ·
  Δ<total>` with a BACKFILLED marker; legacy-scope/never-measured buckets
  stay honestly unavailable (never a fabricated 0), TEST rows keep
  "(not recorded)".
* **Volume renders auto-scale** (B/KB/MB/GB, 1 decimal) across
  overview/migration/progress - the "always 0.0 GB" small-volume lie is gone.
* **Proofs suppress legacy-scope delta artifacts**: `pending · n/a · legacy
  scope` instead of the co-range scope number; genuine mismatch deltas
  unchanged.

## v3.1.2

**Micro-fix release (v3.1.1 click-through findings, 2026-12-15 + live p1
verification false-mismatch fix, 2026-12-16).** Honesty/robustness fixes from
the p1 full click-through plus the per-dir verdict-symmetry fix; no behaviour
changes beyond the pinned areas. Suite 122/122 at the click-through fixes,
growing with each addition.

* **Member caveat for the test-mode stop window**: the migration UI claimed
  test mode never stops Splunk - true on standalone, FALSE on cluster
  members (the M3 fixture path seeds legacy-format buckets through a brief
  verified splunkd stop, the same machinery REAL runs use; live p1 E2E
  proved the restart). Both surfaces now qualify the claim per topology:
  standalone keeps "Splunk is NOT stopped"; cluster members get the clause
  "a brief verified splunkd restart to seed fixtures (required, and the run
  recovers automatically)" - calm, precise, no fear language. Webapp JS +
  classic view XML, releases trees in lockstep; test 118 pins every surface.
  The CLI's standalone-branch echo was already correct by construction.
* **Node-role probe falls back to the cached local session for keyless API
  contexts**: splunkd hands the handler a session key only for cookie-auth
  dispatch - header-auth REST (`Authorization: Splunk <key>`) left it falsy,
  so the status/verify role probe ate the auth wall and reported
  `node_role=unknown` even though the node HAD a valid cached CLI session.
  When the caller provides no operator session key, `_node_role` now falls
  back to the node's cached local session (`~<service user>/.splunk/
  authToken_*`, the SAME established identity the CLI autoloads for local
  ops - a minimal Python reader mirroring the CLI's read rules: newest by
  mtime, defensive XML/raw-key parse, operator-key charset validation) and
  passes it through the SAME `BR_ROLE_SESSION_KEY` env channel. The operator
  key keeps precedence; the key never rides argv, logs, notes, or payloads;
  with neither key the var stays absent -> unchanged honest `unknown`
  fail-safe. Memo semantics unchanged. Tests 119-122 pin precedence,
  fallback, fail-safe, and the no-leak contract.
* **Animated background scene removed (owner speed order)**: the webapp's
  void-scene engine (scene.js + scene.css - nebula glows, the 3D swarm of
  per-bucket blocks, comet trails + ember focal, dust, the FPS-degrade and
  hidden-tab pause hooks) is GONE entirely - no default-off flag, no media
  gate. Every mount/include dropped (index.html, the shell router's per-route
  mount, all eight screens' scene options; the progress gauge now renders its
  final value directly instead of the count-up animation); the brand base
  scene.css carried (fonts, :root tokens, reset) moved into app.css in the
  same cascade order, so colors/typography/card styling are untouched.
  Releases trees in lockstep; test 123 pins the absence on every live
  surface, tests 52/56 retired their scene halves with it.
* **Per-dir verdict symmetry - the verification counts leg no longer
  misattributes co-range growth**: the scheduled counts stanza summed POST
  over every dir sharing a registered (index, time range) while PRE was the
  registration-time range SUM - any sibling growth in that range (normal
  buckets, AND test-mode M3 fixture dirs sharing the range) inflated post and
  flipped untouched renamed buckets to "post > pre - impossible direction"
  (live p1 evidence 2026-12-15 19:15 / 2026-12-16 08:03: renamed dirs
  eventCount=1 untouched since Dec 13, verdict rows post=3/4 delta=1/2).
  Both sides are now PER-DIR: PRE captures exact per-dir counts at
  registration (br_eventcount `per_dir`, joined on the OLD dir basename,
  `pre_scope=per_dir` marker; the range sum stays for the reconcile audit
  only), POST is `max(eventCount)` of the exact bucket_new basename
  (replica dedup, the eventstats co-range SUM is gone from the verdict path).
  LEGACY registry rows (co-range pre, no marker) never render a false
  mismatch: honest corrective `pending` + SUPERSEDED-SCOPE note (per-dir
  historical PRE is not re-derivable - p1 read-only investigation
  2026-12-16: PRE capture files stored range sums only and older runs are
  pruned; no durable per-dir PRE record exists - the note says so plainly,
  no invented numbers, original registrations untouched). Test-mode fixture
  dirs can no longer touch a renamed bucket's verdict by construction.
  Tests 130-135 pin every leg; test 74/94 gates updated to the new shape.
* **Verification records survive `collect` with their own index**: `collect`
  renames a result field named `index` to `orig_index` on metadata collision
  (observed in p1 `_raw`), so all three verification stanzas now also carry
  `rec_index` (verbatim copy) and the Proofs read-back prefers it over the
  destination-index metadata. Known-limitation note (investigated
  2026-12-16, evidence-backed): the "audit index invisible to plain search"
  oddity was a PROBE artifact - a bare `search` keyword ahead of `index=`
  dispatches as a full-text term filter; `index=bucket_roller earliest=0 |
  stats count by sourcetype` sees all 1552 cli + 27 testdata events, tstats
  and plain search agree. No product write-path defect.

## v3.1.1

**Hygiene + cosmetics release (v3.1.0 rehearsal findings).** Session-key
hygiene for the queue transport, plus the run-history / lifecycle cosmetics
from the 2026-12-13 rehearsal findings.

* **argv session-key hygiene**: the app queue path no longer passes the
  operator session key in the enqueue spawn's argv (ps-visible) — it rides
  ENV-only via BUCKET_ROLLER_AUTH, the app's EXISTING operator-session env
  channel (CLI / worker / guard already read it; no new credential name).
  Enqueue falls back to that env when --session-key is absent (the flag stays
  for direct callers, an explicit flag wins), and the worker spawn strips the
  credential env vars so one job's key can never bleed into another job's CLI
  run. The key never appears in argv, logs, or returned text.
* **Cosmetics #1-#4 (rehearsal findings)**: run history labels test-mode runs
  TEST instead of guessing REAL (run_start FILE-line token, parsed by
  br_logparse; overview chips follow); the classic views' INDEX columns render
  the SPL "app" placeholder for app-level records that carry no index field
  (run_end, lifecycle) instead of an empty cell — never fabricated; EVERY run
  reaches an honest terminal lifecycle state on all exit paths — test-mode
  rehearsals and fixture cleanup emit "complete", and a run that announced a
  lifecycle but exited early ends "aborted" (terminal for br_api; the UI
  stepper shows the honest marker instead of "awaits").

## v3.1.0

**Verification + delivery-integrity release (spec /tmp/opencode/v310-SPEC.md,
audit 2026-12-11).** Spool-first delivery with read-back confirmation fixes
the F-A blocker (records lost during the post-restart warm-up window); every
run record now carries a deterministic per-record event key; a two-leg
verification pass proves placement (>= 2 indexers) and event-count parity for
EVERY renamed bucket; the webapp grows a Proofs screen, a printable
Management Record per run, and restart-lifecycle visibility.

* **F-A spool-first delivery (§1)**: every record is written to the durable
  spool FIRST, then delivery is attempted; a record counts as delivered only
  when read-back confirmation finds its deterministic event key
  (`run_id:seq:action`) in the index (bounded retries, at-least-once safe via
  the dedupe key). rc=0 from `splunk add oneshot` during the warm-up window
  no longer deletes the record - unconfirmed records stay in the spool and
  `index_unconfirmed=` is reported honestly at window end (WARN, never
  silent). Fixes the audit F-A blocker (cluster C2 -9 / C3 -17, standalone
  S3 -20 rename envelopes lost).
* **F-F per-record events (§2)**: spool batches drain as N separate
  single-line deliveries (no more multi-line blob events), each carrying its
  own deterministic key; drain confirms per record before truncate.
* **F-F test-seed blob fix (defect, live p1 evidence 2026-12-12)**: the
  test-mode seeding cycles had the SAME blob defect the drain fix addressed -
  a whole cycle was batched into ONE multi-line `splunk add oneshot` file, so
  3 cycles x 200 events landed as exactly 3 blob events while the log claimed
  `events_posted=600` (the intended counter). Seeding now delivers PER RECORD
  (one single-line file = one oneshot call per event, the §2 pattern); the
  summary reports `events_delivered=landed/intended` (the ACTUAL delivered
  count) and a shortfall is a loud WARN; spool-on-failure semantics unchanged
  (undelivered lines drain later, never lost). Honest cost note in --help/UI:
  one CLI call per event (~1-3 s lab-measured) - default 3x200 takes
  minutes-to-tens-of-minutes, the max config (50 x 10000) is a multi-day
  operation; never silently degraded back to blobs. Suite test 80 pins all
  three (fails against pre-fix code by design).
* **Verification pass (§3/§3A)**: every rename registers a `verify_target`
  record (audit index); two scheduled stanzas plus the `bucket-roller
  --verify` CLI engine (br_verify.py reference impl) emit
  `verify_placement` / `verify_count` / `verify_verdict` records into
  bucket_roller_snapshot: placement >= 2 indexers (master buckets REST,
  component-wise `<index>~<gen>~<guid>` title match), post-replication event
  count == pre-rename count (dbinspect max(), confined to the registry-join
  subsearch - G-scope), verdict math with a documented 30-min settle grace;
  pending/mismatch states honest, baselines NEVER fabricated. Test mode
  creates legacy-format fixtures on CLUSTER MEMBERS (M3) with
  `--cleanup-fixtures` for safe teardown.
* **F-B TLS unification (§4)**: `rest_ca_bundle` / `rest_insecure` config keys
  for the keyed REST channel (self-signed TLS); loud audit line when used;
  system CAs by default, one WARN naming the fix on handshake failure, then
  the oneshot fallback carries everything.
* **Docs honesty (§5)**: setup status is cluster-context aware (peer-local
  index defs are INVISIBLE to this node's view, not MISSING); runbook: define
  `bucket_roller` + `bucket_roller_snapshot` CLUSTER-WIDE on the manager
  before first run; searchbnf [brsetup] gains `detect` + `cluster_check`.
* **UI (§6/§6A)**: Proofs screen (KPIs, run/verdict/index filters, per-bucket
  proof table, ONE CTA "Run verification now", INDEX UNREACHABLE honest
  panel); Management Record (`#/record/<run_id>`, 8 sections, print-ready
  paper mode); restart-lifecycle visibility - impact dialog before any REAL
  queue, restart banner + live/stale stamp, overview catch-up card, in-flight
  stepper with downtime band; polling controller (10 s screens / 5 s in
  flight, hidden-tab pause). Brand tokens; type floor >= 13 px.
* **Tests (§7)**: warm-up-window delivery test (FAILS against v3.0.9 by
  design - fail->pass evidence kept), per-record granularity test,
  verification-logic tests (verdict math / placement parse / registry
  loading / stanza G-scope + explicit-_time gates), delivery sub-suite;
  version lockstep extended for the v3.1.0 surfaces (eight screens,
  single-valued ?v= asset refs).
* **Overview redesign (§6.3, ships per the approved mockups)**: the void-art
  overview is replaced by the boxed state surface of
  overview-v310-{cluster,standalone}.html - KPI row, per-index table, last
  runs + recent events, standalone guard strip; no primary CTA (§6.6),
  restart catch-up card on top (§6A.6), 10 s poll + live stamp (§6.9). Every
  figure is filesystem-scan- or index-derived and source-labeled (INDEX vs
  LOCAL CACHE, unavailable != 0); the v3.0.9 contradictory-stats family
  (extrapolated "est. remaining" + volume-% over 0/0) does not ship.
* **Perf (SPA GET path, lab-measured)**: the endpoint cost a constant
  1.0-1.8 s per call on a cluster peer with ZERO benefit between
  back-to-back calls - the module-level 30 s memos die with the handler
  worker - while baseline splunkd REST (server/info) is 0.011 s. Every
  expensive GET stage (guard subprocess, var/lib scan, fs bucket-detail
  fallback, log parse, the five index searches) now persists its SAME 30 s
  memo in a file-backed tier under <app>/state/rest-cache/ (atomic replace;
  schema- + input-identity-checked; corrupt/foreign/stale entries are honest
  misses that fall through to the live path; write-action invalidation drops
  the tier with the existing in-memory split). The fs bucket-detail fallback -
  previously re-walked on EVERY request while the snapshot index was down -
  gains the same memo (publish_snapshot keeps the raw walk: a delivery sees
  the tree as it is NOW). Harness bench, fresh process per request (= worker
  churn): median 0.264 s -> 0.024 s; unreachable-index path 8.3 s -> 0.07 s;
  semantics unchanged (read_source/sources honesty, guard verdicts, no mock
  data). Tests 77/78.
* **Test-mode UI gap fix (§6, lab-proven)**: the migration screen built its
   rows ONLY from the legacy-candidate list, so a 0-legacy scratch index -
   exactly what test mode seeds fixtures into - rendered no row, could not be
   selected, and the Test-mode button stayed disabled at O1: test mode was
   unreachable from the UI (lab evening 2026-12-12; §3A TM3/TM6 rehearsal
   pipelines blocked). Rows now come from the FULL filesystem scan: every
   scanned index is selectable with an honest per-row count ("0 legacy ·
   clean"); dry run / test mode enable on >= 1 selection while zero selection
   still disables all three buttons (O1 intact), dry on an empty index stays
   honest ("would suffix 0 bucket(s) ... NOTHING was changed"), and the REAL
   queue keeps its guard verdict + impact dialog + force flow unchanged. The
   payload's `indexes` field keeps its candidate-only semantics; the full
   scan ships via the existing `buckets` field (no payload shape change).
   Test 79.
* **Rehearsal blocker F-M3LOCALID (live p1 evidence 2026-12-13)**: the M3
  fixture call site passed TWO args (LATEST EARLIEST) to `m3_free_localid`,
  whose contract is THREE (INDEX LATEST EARLIEST). Under `set -u` the unbound
  `$3` killed the command-substitution subshell, and the caller context
  (`if ! test_mode_member_fixtures`) disables `set -e` for its dynamic extent
  - so `cand_local=""` flowed on SILENTLY and fixtures were created as
  `db_<latest>_<earliest>_` with an EMPTY localid (p1 manifest). Cascade 1:
  br_eventcount's `BUCKET_DIR_RE` cannot parse those names -> the PRE audit
  answered "ok:true total:0" -> count-match verification was impossible
  (event_audit vacuously 0/0 "pass"). Cascade 2: the REAL-run rename produced
  `db_X_X__<GUID>` (double underscore = empty localid field) which Splunk
  itself cannot parse - p1 dbinspect proved the renamed dirs invisible, so
  migrated data would be orphaned and never replicated. Fixes: the call site
  passes the index; an arity guard inside `m3_free_localid` makes ANY future
  mis-call fail LOUD (structured ERROR + rc 1) even where `set -e` is
  suppressed; the caller refuses a non-numeric localid instead of building a
  name from it; a defensive WARN fires at the REAL-run rename path when a
  legacy dir name lacks the canonical localid component (names the dir + why
  the post-rename shape is invisible to Splunk - WARN only, rename behavior
  and `is_legacy_bucket` semantics untouched). Bonus finding from the new
  unit test: the used-localid scan's sed pattern used a bare `+` in a BRE
  bracket (a LITERAL plus) so it never matched - the collision walk never
  walked; escaped now. Test 81 (legs A-D fail against the pre-fix code).
* **Rehearsal blocker F-DEDUPE (live p1 evidence 2026-12-13)**: both
  verification stanzas used `| dedupe vbucket` - `dedupe` is NOT an SPL
  command; Splunk 9.4.16 answers "Unknown search command 'dedupe'" (live
  POST probe) and splunkd.log shows SavedSearchAdminHandler ERROR at every
  */5 cron cycle + every UI "Run verification now" dispatch: verification had
  NEVER run on this build. Both stanzas now use `dedup`. Test 82 pins every
  `search = ` command token in savedsearches.conf against a known-good SPL
  allowlist (fails on the pre-fix conf).
* **F4 env-leak hardening (live p1 evidence 2026-12-13)**: splunkd's
  `/proc/<pid>/environ` carried `BUCKET_ROLLER_AUTH=<operator session key>`
  - the app spawns `splunk start/stop` during the migration window from the
  CLI/worker process whose env carries the operator session key, and splunkd
  then passes it to ALL children (the CLI auto-picks BUCKET_ROLLER_AUTH when
  no flag wins). The splunkd SERVICE-CONTROL spawns now run through a
  dedicated `run_splunk_service_ctrl` wrapper that strips the session-key
  vars (`env -u BUCKET_ROLLER_AUTH -u BR_SESSION_KEY`), so splunkd and its
  children never inherit them. Scope is exactly those two spawns: the
  generic `run_splunk` path (oneshot delivery, `_internal` calls) and the
  CLI's own key reading for its REST calls are unchanged - test 83 pins both
  sides (leak gone on stop/start; boundary intact on the generic path).
* **F3 UI hardening (doQueue honesty)**: the migration screen's `doQueue`
  `.then` never checked `j.ok` - a 2xx JSON body carrying `ok:false` (the
  queue handler's refusal/failure envelope `{ok, error, ...}`) still showed
  "queued (...)". The `.then` now surfaces an honest "refused/failed:" line
  with the server's error text (same convention as the `.catch`); the
  session_expired login-bounce behavior is unchanged. Test 84 drives the
  real migration.js under node vm (ok:false -> refusal, ok:true -> queued,
  session_expired -> silent bounce). Mirrored to the app statics + release
  trees.
* **Placement leg: role-aware verification modes (live p1 evidence
  2026-12-13, ack-shape probes A1/A2)**: the placement leg used to run ONE
  stanza everywhere - and on a cluster MEMBER that stanza's
  `| rest /services/cluster/master/buckets` subsearch answers 503, which
  kills the WHOLE search every */5 cycle (the master rejects member queries;
  lab-proved dead even with identical passwords). The app now probes the
  node's role and self-configures instead: a new role probe in the shared
  `bin/br-cluster-guard.sh` (single-sourced - CLI entry, every worker drain
  round and the UI "Run verification now" call the SAME functions) reads
  localhost `cluster/master/buckets` (200 = **master**: the app measures hard
  `peers_total` placement numbers) then falls back to
  `cluster/peer/buckets` (200 = **member**: the new
  `bucket_roller_verification_placement_ack` stanza proves the cluster
  ACKNOWLEDGMENT - registrations join the local peer-view map, records carry
  `cluster_ack` + `search_state`/`status`, and `indexers_count`/`ok` are
  honestly NULL because per-indexer replica counts are only measurable on the
  master); neither endpoint serving = **standalone** (placement N/A, counts
  leg unaffected); an inconclusive probe (auth wall without a threaded key,
  splunkd down) is **unknown** - it logs WARN, never guesses, and NEVER
  touches the overlay (guard precedent: 401 is not "not clustered"). Both
  placement stanzas ship `disabled = 1` in the default conf; the probe
  enables exactly the right variant through a managed marker block in
  `local/savedsearches.conf` (foreign content preserved byte-for-byte,
  idempotent re-assert = no churn, self-healing across bundle
  redistribution - the mechanism is btool-proved on a bundle-receiving peer).
  The ack record deliberately carries NO replication_factor field: the only
  source is a second `| rest /services/cluster/config` subsearch and a
  failing subsearch kills the whole search - the exact failure mode this leg
  removes; rf honesty lives in the note text + README (local
  `/services/cluster/config` is zero-cred readable on every cluster node).
  Proofs UI: member-mode records render per-bucket CLUSTER-ACKED / NOT ACKED
  chips with the peer-view state, the placement KPI switches to a
  CLUSTER-ACKED k/n aggregate (okv when all acked, warnv otherwise) instead
  of a forever-zero ">= 2 indexers" card, and a KNOWN-standalone node with no
  records gets an honest "no cluster detected - placement N/A here" note
  (unknown role keeps the pending wording - never a guess). The immediate
  post-run verification kick follows the same role. Tests 85-88 (probe
  matrix via fake-curl endpoint stubs, overlay writer create/mapping/
  idempotency/foreign-preservation/fail-safe, conf shape incl. the one-`rest`
  rf pin, member/standalone UI rendering + br_api pass-through; all fail
  against the pre-change code).
* **Post-restart delivery gap: standalone `--drain-spool` maintenance path
  (live p1 rehearsal 2, 2026-12-13)**: a REAL run's OWN splunkd restart kills
  the cached CLI session token, so the run's post-restart drains hit the 401
  auth wall - and stuck records had NO re-delivery trigger (the worker is
  one-shot and drains only the job queue), which starved the whole proof
  pipeline (zero verify_target registrations -> zero proof records -> empty
  Proofs UI). The CLI grows `--drain-spool`: a one-shot DELIVERY-ONLY path
  (no migration, no splunkd restart, no renames, no index selection) that
  runs the exact in-run drain chain - confirm pass + HEC drain + BOTH oneshot
  drains (audit + snapshot streams) - reusing their confirm-before-truncate
  semantics, taking the migration lock (fails fast if a live run holds it)
  and printing an honest tally (delivered/kept + spool paths). Recovery is
  now: refresh the service user's session (`splunk login`), then
  `bucket-roller --drain-spool` - no restart involved. The auth-wall WARN and
  the run_end notes name the EXACT stuck count + that remedy (the old "re-run
  later" guidance could not close the gap: a later run restarts splunkd again
  and re-kills the session before its drain); `--auth` threading remains the
  documented alternative. The Setup UI gains a "spool pending" row (br_api
  additive `spool` key) naming the stuck count and the recovery. Test 89
  pins flag existence, delivery-only, drain-chain reuse, tally honesty, lock
  fail-fast and the WARN remedy; test 90 covers the UI visibility seam.
* **F-SOURCETYPE fix: verify/snapshot records landed with `_sourcetype='{'`
  (live p1 evidence 2026-12-13: 9 spaced-envelope records in
  bucket_roller_snapshot)**: br_verify.py's envelope() emits SPACED
  json.dumps (`"key": "value"`) while the CLI's envelope parsers assumed the
  compact build_hec_json shape (`"key":"value"`). The compact-only prefix
  strip failed on spaced lines and the `${v%%\"*}` follow-up then collapsed
  the WHOLE line to `{` (the prefix before the first quote) - the equality
  guard could no longer detect the failure, so records went out with
  `_sourcetype='{'` (blinding every sourcetype-filtered Proofs query) and
  their event_key/index/sourcetype parsed as `{` too (confirmations could
  never succeed). All five parse sites (verify_run's sourcetype/event_key,
  both spool drains' key extraction, confirm_spool_lines' group
  index/sourcetype) now use one spacing-tolerant `json_field_first` helper
  (first-occurrence semantics kept: the top-level `index` still wins over
  `event{}`'s), and confirm_landed_keys matches the landed event_key in BOTH
  JSON spacings. The envelope `_raw` shape is unchanged (spaced producers
  stay valid); `/services/data/inputs/oneshot` (br_api publish_snapshot) was
  verified against the Splunk REST input reference as a REAL endpoint with
  correct form-encoding - not part of the defect. Test 90 pins both
  spacings, the '{'-collapse impossibility, per-record sourcetype landing
  (verify_count/verify_placement/verify_verdict) and the honest pending
  count.
* **Verification proof engine: four defects that kept the counts leg from EVER
  emitting a "match" verdict (live p1 diagnostics 2026-12-13; the fixed SPL was
  validated END-TO-END on p1 - post_count=2, verdict=match on a real renamed
  bucket)**: (E) the registered-target filter used `search isnotnull(vbucket)`
  - INVALID in the search-command context on Splunk 9.4 (silently a literal
  text term that filters EVERY row with zero errors, the SAME trap the app
  already documents in overview.xml); all THREE stanzas (counts, placement,
  placement_ack) now use the valid `where isnotnull(vbucket)`. (C) the counts
  join compared dbinspect's FULL filesystem `path` against the registry's
  basename `bucket_new` - it never matched, so post_count was always null; the
  subsearch now extracts the dir basename (`mvindex(split(path,"/"),-1)`) and
  br_verify.py compares the last "/"-segment (index filter + replica dedup
  kept). (D) pre_count registers the SUM over all dirs sharing the bucket's
  (startEpoch, endEpoch) range (br_eventcount.py by_range), but post was a
  per-dir count - a real match flipped to a FALSE mismatch after the 30-min
  settle grace; the subsearch is now range-symmetric (max per dir for replica
  dedup, then `eventstats sum` over distinct dirs sharing the range) and
  br_verify.py mirrors it. (F) a bare `dbinspect` covers the DEFAULT index
  (main) only (official SearchReference default) - registered indexes beyond
  main were invisible to the join; the counts subsearch AND the replication-
  snapshot schedule now scan `index=*` (internal indexes appear; dashboards
  can filter). Test 74 gates flipped to pin the valid forms + the validated
  subsearch shape (and FAIL against the pre-fix text); test 87's ack gate too.
* **Confirm read-back TLS on the keyed export branch (DEFECT H, live p1
  evidence 2026-12-13)**: `br_search_export`'s keyed branch curled
  `/services/search/jobs/export` WITHOUT `-k` - against the self-signed LOCAL
  management cert TLS verification failed the request (curl HTTP 000, rc 1)
  while the SAME request with `-k` answers 200 (auth matrix live-proved:
  `Authorization: Splunk <key>` header -> 200; unauth -> 401; basic admin ->
  200 = forbidden by the zero-credentials promise). The unauth branch always
  carried `-sk` (the product-wide stance for localhost mgmt REST), so with a
  session key present the confirm read-back could NEVER succeed:
  `--drain-spool` kept every record and re-delivered DUPLICATES each run (the
  same event_key indexed twice; the spool grew 237 -> 247 lines over two
  drains). The keyed branch now carries `-k`; header format and unauth branch
  UNCHANGED. Test 91 pins the flag + both branches + the unchanged shapes (and
  FAILS against the pre-fix code).
 * **Verification stanzas round 4: three defects that kept the SAVED-SEARCH
   path from ever producing proof records (live p1 fixtest round 4,
   2026-12-15 - every fixed shape proven end-to-end in saved-search dispatch
   context BEFORE folding in: FT1 counts 6/6 rows correct; FT3 ack 6 rows +
   all 6 records landed)**: (J) the base
   `search index=bucket_roller sourcetype=bucket_roller:cli earliest=-7d`
   made saved-search dispatch see ZERO events (leading `search` command +
   base sourcetype filter combo; the identical SPL returned rows ad-hoc) -
   all three stanzas now lead with the proven dodge
   `index=bucket_roller earliest=-7d | search sourcetype="bucket_roller:cli"`
   and the pipeline is otherwise unchanged. (I) Splunk 9.4 FATALs on boolean
   results ASSIGNED in eval - the ack's `cluster_ack=if(..., false(), true())`
   and placement's `ok=if(..., true(), false())` killed their stanzas at
   dispatch; both now use string branches `"true"/"false"` (ack's note case
   compares `cluster_ack=="true"`; placement keeps its null()-first branch) -
   br_api.py already normalizes via str(v).lower(), so NO Python change.
   (K) junk fields in the collected row made collect collapse 6 rows into
   ONE event; all three stanzas now whitelist `| table <proven column set>`
   AFTER the final rename and BEFORE `eval _time=now() | collect` (counts
   carries post_count per the br_api field contract). The snapshot stanza is
   healthy and untouched. Tests 92-94 pin all three shapes (and FAIL against
   the pre-fix conf).
 * **Verification round 5: the member ack proof never reached the UI (DEFECT
   M, read-only-verifier find)**: the ack stanza COLLECTS `cluster_ack`/
   `search_state`/`status`, but br_api's read path dropped them - `table` in
   `_VERIFY_SPL` is a HARD projection and the three fields were missing from
   `_VERIFY_FIELDS` / the final table list, so `_join_verify`'s
   `_pick(pl,"cluster_ack")` was always None and the Proofs screen's
   CLUSTER-ACKED / Searchable·Complete branch could never render (test 88
   masked it by injecting synthetic rows straight into `_join_verify`). The
   projection now carries all three; master-mode placement rows simply lack
   the keys (`_pick` tolerates absent -> None, never a false ack). The conf's
   documented record shape was corrected to what the DEFECT-K whitelist table
   actually collects (the eval'd indexers_count/threshold/ok are dropped
   pre-collect; br_api defaults threshold to 2, indexers_count/ok stay None -
   comment-only change, stanza untouched). Tests 95-96 pin the projection and
   replay the REAL read path end-to-end (mocked transport; both FAIL against
   pre-fix code).
 * **Confirm read-back search fixed - balanced chain + spath projection +
   exact where match (DEFECT N, live p1 evidence 2026-12-15, fixtest round 6)**:
   the spool read-back confirmation had NEVER succeeded - three stacked layers.
   (L1) the OR-chain builder appended `("KEY" OR ` PER KEY and stripped only
   the trailing " OR ", closing NO paren: the search text was unbalanced for
   every n>=1, Splunk rejected it, and `/services/search/jobs/export` answered
   HTTP 200 with ZERO BYTES for the malformed search - read as a valid answer
   with zero matches, so `--drain-spool` kept every record and re-POSTed
   duplicates each run while the spool grew. (L2) the app ships no
   props/transforms, so export rows carried ONLY JSON-ESCAPED `_raw`
   (`\"event_key\":\"KEY\"`) - the unescaped matcher could never hit even when
   real rows landed (live probe: balanced chain, 3 rows returned, matcher 0/3).
   (L3) phrase matching tokenizes colon-bearing keys loosely (`":1:splunk_user"`
   matched an OLDER record lacking the literal) and loose candidates could
   flood `| head 500`, truncating true matches out. The fix shape was proven
   live on p1 BEFORE folding in (probe I 2d: matcher literals 3/3, unescaped
   projected fields): each chunk's search is now `search index=...
   sourcetype=... earliest=-24h ("k1" OR ... OR "kn") | spath input=_raw |
   spath input=_raw output=ekn path=event{}.event_key | eval
   event_key=coalesce(ekn, event_key) | where event_key=="k1" OR ... | dedup
   event_key | head 500` - a FLAT BALANCED chain narrows the scan; the spath
   projection lifts `event_key` to an UNESCAPED field (bare spath first =
   top-level-envelope tolerance, nested path = the observed delivery shape);
   `where ==` compares exactly (no tokenization, no flood); `dedup` keeps rows
   per chunk <= 50 so `head 500` can never truncate a true match. The
   hermeticity seam (`BUCKET_ROLLER_CONFIRM_SEARCH_CMD`), the chunk size of 50,
   the matcher literals and the found_any honesty semantics (valid search +
   zero rows = unconfirmed, never fake) are UNCHANGED. Tests 97-99 pin the
   search-text shape (paren balance + pipeline + exact where per key), the
   matcher-vs-real-body contract on the live-probe fixtures, and the
   confirm_pending_records end-to-end spool drain. Only test 97 (the
   search-string captor) is the layer-reversion guard - it fails on EVERY
   one of the three layer reverts (verifier hand-simulated all three);
   tests 98-99 stub the transport and are invariant guards holding before
   AND after the fix.
* **Durable-spool drain: per-row family + bounded confirm retry (DEFECT O,
  live p1 evidence 2026-12-15 probes 26-28, fixtest round 7)**: the drain
  path had a family-derivation mismatch that permanently TAILED mixed-family
  spool files and mis-filed verify records. `dispatch_payload` routes rows by
  INDEX ONLY, so the snapshot spool file MIXES the CLI `snapshot_rename` rows
  (`bucket_roller:snapshot`) with br_verify.py's `verify_placement` /
  `verify_count` / `verify_verdict` rows - yet `oneshot_spool_drain` re-POSTed
  every row under a FIXED family and `confirm_spool_lines` derived the group
  family from the FIRST event_key row ("single-family by construction" was
  false). Live: 9 verify rows re-POSTed under `:snapshot`, never confirmable
  when confirm's family differed; pass 1's first row was a rename row (23/32
  confirmed), pass 2's first row was verify_placement (confirm searched
  `:verify_placement` while the rows sat under `:snapshot` - 0 confirmed
  FOREVER, same keys across passes). Fixes, mirroring the (already correct)
  in-run path: (1) the drain re-POSTs EACH row with ITS OWN index/sourcetype
  (spacing-tolerant parse; the function's parameters become per-ROW FALLBACKS
  for field-less rows); (2) `confirm_spool_lines` groups the keys by their
  OWN row's `index|sourcetype` and confirms once per family group (keys not
  on any row keep the documented defaults); (3) the drain confirm gained the
  bounded `CONFIRM_RETRIES` retry the in-run path has (ingest lag: the
  last-POSTed rows may not be searchable yet; retries/sleep overridable via
  `BUCKET_ROLLER_CONFIRM_RETRIES` / `BUCKET_ROLLER_CONFIRM_RETRY_DELAY`) -
  truncation stays driven ONLY by confirmed keys. Also: `spool_filter_out_keys`
  now matches BOTH JSON spacings (a confirmed SPACED verify row could never
  leave the spool before). Keyless-legacy rows - DECIDED 2026-12-15 (option
  c): documented as a KNOWN LIMITATION rather than pending: pre-event_key
  rows (v3.0.x era) keep their CURRENT semantics - re-POSTed, never
  confirmable, kept in spool with one honest per-drain WARN naming the count;
  fresh installs are unaffected (empty spool), only a v3.0.x->v3.1.0 upgrade
  performed with pending spool records is affected, and test 104 pins the
  current semantics. `hec_spool_drain`
  shares `confirm_spool_lines`, so the grouping fix applies there too (HEC
  payloads carry per-event index/sourcetype natively). Tests 101-105 pin:
  per-row POST family + per-family grouping on the live mixed-family fixture
  shape, the first-row-mismatch regression, bounded retry (lag + dead phase),
  the keyless-legacy pin, and compact-vs-spaced parse tolerance.
 * **Confirm read-back window derived from record age (DEFECT P, live p1
   evidence 2026-12-15 probes 30/31, fixtest round 8)**: the read-back search
   hardcoded `earliest=-24h`, but a re-POSTed spool record lands in the index
   at an UNPREDICTABLE event time - the HEC channel natively honors a JSON
   `"time"` field, so a SPACED envelope re-lands under its ORIGINAL (possibly
   old) event time while a COMPACT one lands at ingestion time (A/B proof: same
   record object, same old `time`, spaced -> `_time` = the old field, compact
   -> `_time` = now). Landing time is platform behaviour, never assumed to be
   POST time. A spool record older than 24h (splunkd down for days, then drain)
   therefore re-landed at its OLD event time and the `-24h` exact-key search
   MISSED it -> a permanent tail plus re-POST duplicates every run (lab proof:
   the Dec-13 verify rows landed under their CORRECT families - per-row-family
   POST works - but exact-key `-24h` verdicts were NONE; at `-30d` all were
   there). The confirm base window is now derived from the AGE of the OLDEST
   record being confirmed: `confirm_spool_lines` / `confirm_pending_records`
   read each row's `"time"` (epoch seconds, spacing-tolerant via the new
   `json_num_field_first`) and, if the oldest is older than `now-24h`, widen to
   a RELATIVE `-Nh` (`N = ceil((now - oldest)/3600) + 1h` margin) so the search
   always covers the oldest record's landing time; fresh rows keep `-24h`
   EXACTLY, a time-less row falls back to `-24h`, and one floor is shared by
   every family search (wider is safe). Relative tokens are timezone/DST-safe;
   there is NO artificial cap (honesty > scan cost - the cost is scan breadth,
   paid once per confirm, and the flat chain + exact where + dedup keep the
   result precise). The search text changes ONLY in the earliest token: the
   DEFECT-N structure (flat balanced chain, spath projection, coalesce eval,
   exact where, dedup, head 500), the chunk size of 50, and the
   `BUCKET_ROLLER_CONFIRM_SEARCH_CMD` hermeticity seam are byte-identical. The
   oneshot drain shares `confirm_spool_lines`, so it is covered automatically;
   `verify_run`'s bounded-confirm path shares `confirm_pending_records`. Tests
   106-108 pin the age-derived window (captor + unit), the end-to-end old-row
   drain (confirmed + truncated when the window covers the landing; kept +
   honest WARN when the stub says not-found), and the in-run + HEC paths
   (fresh -> `-24h`, old -> widened, time-less -> `-24h`, `PENDING_TIMES`
   parallel rebuild + `CONFIRM_EARLIEST` restore). All three FAIL against
   pre-fix code. NOT touched: `br_verify.py` producer shape (spaced JSON is
   fine - landing time is platform behaviour), `oneshot_spool_drain`'s POST
   path, `spool_filter_out_keys`, `dispatch_payload`.
 * **Status role probe authenticates with the operator session (DEFECT Q,
   rehearsal finding 2026-12-15, fixtest round 9)**: `br_api._node_role`
   spawned the guard-lib role probe with only `BUCKET_ROLLER_SPLUNK_HOME` in
   the env, so the lib's keyed retry (which reads
   `BR_ROLE_SESSION_KEY:-SESSION_KEY:-BUCKET_ROLLER_AUTH`) never fired:
   unauth `master/buckets` + `peer/buckets` = 401x2 -> the DESIGNED
   "unknown" fail-safe, even when the operator IS authenticated (the CLI
   path works because it autloads the cached session). The handler's
   session key is now threaded into the probe env as `BR_ROLE_SESSION_KEY`
   at EVERY call site (status payload + `verify_dispatch` force re-probe);
   ENV-passing only - the key never appears in logs, notes, error text, or
   status payloads, and a no-key (anonymous) context leaves the var absent
   so the unauth-probe fail-safe path is byte-identical to pre-fix. The 30 s
   role memo is unchanged (a memoized result - incl. "unknown" - lives at
   most the TTL, then re-probes with the caller's key). Tests 109-110 pin
   key threading + env capture, the no-key contract, zero key leakage, and
   the memo TTL. NOT touched: `br-cluster-guard.sh` (already consumes the
   var), `bin/bucket-roller`, `br_verify.py`.

## v3.0.9

**Browser-as-user E2E defect pass (real Playwright session against the lab,
Splunk Free 9.2.1).** Six screens walked at 1280x720; four defects found and
fixed, all in the webapp data layer + SPA rendering.

* **F1 (P0) index-mode timestamps**: every screen rendered `--:--` for event
  time (cascading to `-` DURATION / EST. REMAINING). Two boundary bugs in
  `br_api._parse_evt_time`: (a) Splunk JSON hands multi-value fields back as
  LISTS - the AUDIT_SPL spath double-extraction repeats the envelope `time`
  per `event{}` recursion (`["1796994642", "1796994642"]`) - and a list value
  fell through `float()` (swallowed TypeError) plus the `isinstance(str)`
  check; (b) Splunk's human `_time` shape `YYYY-MM-DD HH:MM:SS.mmm UTC`
  (space separator, millisecond part, " UTC" suffix) matched no strptime
  format. Fix at the boundary per the file's coercion philosophy: normalize
  list/multivalue to its FIRST element before parsing (empty list -> None,
  never a fabricated time), strip a trailing " UTC", then try
  `%Y-%m-%d %H:%M:%S.%f` / `%Y-%m-%d %H:%M:%S`; the epoch-float path is
  unchanged.
* **F1b (P0) run-history ordering**: `br_logparse.group_runs` sorted with
  key `start or now` - every run whose start never parsed shared the SAME
  `now` key, and Python's stable sort then preserved INPUT order = log order
  = OLDEST-FIRST under a "NEWEST FIRST" header. Ordering is now
  `(start or now-sentinel, input index)` sorted descending: valid starts
  newest-first as before, None-start runs degrade to REVERSE input order
  (log lines are oldest-first, so reversed input IS newest-first).
* **F2 (P1) overview duplication**: the bottom audit ticker re-rendered the
  SAME newest-first audit pool the RECENT EVENTS card already shows (the
  mockup's two blocks carried DIFFERENT sample data; with real data it is
  literal duplication). The ticker is gone - overview renders the pool once,
  inside the contained card. The per-index chips ("bucket_roller · 17
  buckets", "colddb/ · 10 migrated") were individually `position:fixed` art
  annotations that floated unanchored at 1280x720; they now live in ONE
  contained strip (`#idxlabs`, same scrim language as the stat cards).
* **F3 (P1) history footer collision**: the footer was `position:fixed` over
  the scroll container and overlapped table rows. It flows normally now
  (`.wrap` flex column places it under the Runs panel); the 64px bottom
  reservation that existed only for the fixed footer is removed.
* **F4 (P2) history legend honesty**: the footnote promises "(not recorded)"
  for pre-v2.7.1 events but the cell rendered "—". Uncounted runs (no
  event-audit record) now render "(not recorded)"; "—" stays reserved for
  genuinely N/A cells (e.g. `skipped_indexes=none`).
* Hermetic tests: new test 71 covers `_parse_evt_time` (list value, "… UTC"
  string, epoch string, ISO w/ offset, None) and `group_runs` ordering with
  mixed None/valid starts. Release trees regenerated (byte-match of the
  source tree enforced by tests 50/54/58).

## v3.0.8

**Zero-ritual enterprise auth: cached-session autoload + service-user oneshot +
single-command login WARN.** REAL-BOX defect (9.4.16 enterprise
indexer-cluster member, service user rcas): a CLI run WITHOUT `--auth` left the
session key empty -> the keyed REST channel skipped -> `splunk add oneshot` was
refused 401 (enterprise auth wall) -> EVERY audit event spooled and the indexes
stayed empty. User verbatim: "fix the app itself - NO --auth ritual, NO
curl-session-key grabbing, NO HEC. Zero manual auth steps."

* **Cached-session autoload**: with no operator key threaded, the app reads the
  splunk service user's cached `splunk login` session from
  `~<user>/.splunk/authToken_*` (newest wins) and feeds it to the EXISTING
  channels - keyed receivers/simple ingest, roll-hot-buckets attempt 2 and the
  event-count/inventory REST (`--session-key-file` handoff unchanged). Lab-
  verified format (Splunk 9.2.1, `sudo -u splunk splunk login -auth ...`):
  `authToken_<osuser>_<port>` (0600) holding one XML line
  `<auth><username>U</username><sessionkey>K</sessionkey><cookie>C</cookie></auth>`;
  the parser also accepts a raw key and strips a user-prefixed shape, then runs
  the value through the v3.0.6 charset validation (whitespace/control -> reject;
  9.2.1's empty `<sessionkey>` is a valid no-usable-key outcome). The value is
  NEVER logged and NEVER in argv (curl `--config` stdin only); one INFO line
  names the path, and a run that cannot read the file skips with one INFO
  naming the path tried.
* **Oneshot as the service user**: when a run is root (euid 0) and the service
  identity is a dedicated account, `splunk add oneshot` runs via
  `su - <user> -c ...` (the run_splunk/--as-root privilege pattern) so the CLI
  reuses its NATIVE cached-token session instead of root's missing one; the
  payload file is made service-user-readable for the handoff. Non-root runs
  unchanged.
* **Honest single-command WARN**: when both keyed and oneshot channels answer
  401/403, the once-per-run WARN names EXACTLY ONE standard remedy -
  `su - <SPLUNK_USER> -c "$SPLUNK_HOME/bin/splunk login"` (refresh the cached
  session; the next run auto-loads it and drains the spool). HEC/curl/--auth
  ritual wording is gone from the primary message (`--auth` survives only as a
  parenthetical).
* Spool/drain semantics UNCHANGED: the backlog still drains into
  bucket_roller / bucket_roller_snapshot on the first successful run through
  the same channels. Per-migration event counts become real on enterprise for
  free once the cached session exists (autoload feeds SESSION_KEY; the
  eventcount wiring is untouched).

## v3.0.7

Index read uses per-field spath `event{}.key` (9.2.x-proven); post-wipe
index-read lab-proven 6/6.

## v3.0.6

**Index-persistent run/audit records: survive cluster-bundle overwrite; app
state = cache.** User verbatim: "IT IS VERY VERY VERY IMPORTANT THAT THE RUNS
GET SAVED IN THE INDEX. IF ITS ONLY IN THE APP IT WILL GET OVERWRITTEN BY THE
CLUSTER" + broadened scope: "every information from the run, including audit
logs bucket state etc has to be inside of the two indexes." On an indexer
cluster `splunk apply cluster-bundle` OVERWRITES the app dir (etc/peer-apps),
wiping app-local state/runs, spools and logs - so everything a run produces
must reach an INDEX (replicated; survives bundle pushes + peer rebuilds).

* **Two durable stores** (both provisioned by `brsetup -action create_indexes`):
  `bucket_roller` = the FULL audit log stream - every log line is delivered as
  an event (run_start/run_end, guid_append renames old+new+guid, chown,
  splunk_stop/start, capabilities, cluster check/force, event-count PRE/POST,
  errors/warnings; level+action+run_id+index+bucket+ts+message+structured
  keys). `bucket_roller_snapshot` = per-bucket state inventory (name,
  GUID-suffix/migrated, state hot/warm/cold, sizeOnDiskMB, eventCount,
  earliest/latest - dbinspect-enriched via the bundled interpreter with
  session-key REST; honest filesystem-only degradation when REST is down) +
  rename before/after pairs + cold-promotion pairs, run-linked via run_id.
* **Delivery reliable + authenticated + PRIMARY**: HEC when configured
  (token-authenticated - the enterprise-proven channel); else
  **authenticated raw ingest via `POST /services/receivers/simple` with
  `Authorization: Splunk <operator session key>`** - the zero-config primary
  on auth-enforcing instances (namespaced `/servicesNS/<user>/bucket_roller/`
  context retried on 401/403; the key rides curl `--config` stdin, never argv);
  else oneshot under the auto-detected effective service identity (v3.0.4).
  The operator session key (threaded app->job->worker->CLI env) authenticates
  the management-REST layers too: roll, dbinspect event counts and the new
  inventory enrichment (`--session-key-file` handoff; argv is ps-visible).
* **Spool durability**: spool defaults moved OUT of the app dir into
  `$SPLUNK_HOME/var/lib/bucket_roller/spool` (var/ is never bundled, so it
  survives `apply cluster-bundle`); pre-v3.0.6 app-dir spools are migrated on
  startup; every run drains both spools (audit + snapshot files, each to its
  own index/sourcetype); run_end carries the accounting tokens
  `index_delivered=N index_spooled=M` - a run record is never silently dropped
  (delivered, or durably spooled and re-delivered until landed).
* **Scheduled writer** (savedsearches.conf `bucket_roller_replication_snapshot`,
  */10, `collect index=bucket_roller_snapshot`) is an internal search - always
  authenticated, lands cluster-wide; the CLI events add run-linked per-bucket
  rows + rename pairs to the same index family.
* Additive run_end tokens only (`index_delivered=N index_spooled=M` +
  `index_drained=N` - spooled records RE-delivered via drain this run, so the
  triple reflects real index landing); br_api payload keys UNCHANGED (the UI
  source-of-truth swap to index reads is drop-in on the br_api/webapp side).
* **Session-key charset fix (v3.0.5 regression, operator-reported)**: the
  alphanumeric-only guard REFUSED legitimate operator keys - real Splunk
  session keys carry `^ * + / =` and other base64-ish characters - so REAL
  forced runs died with "unsupported characters" before any work.
  enqueue/CLI/worker now reject ONLY whitespace / control characters (+ a
  generous 1024-char bound); safety comes from the handoff discipline (0600
  session-key-file / quoted env, never argv-interpolated, never shell-eval'd),
  NOT from the charset. HEC-token / job-id guards unchanged (known formats).
  Harness: `tests/test-session-key-charset.sh` - realistic key round-trips
  byte-identical through enqueue -> worker -> CLI env -> keyed roll (HTTP 200
  against an auth-enforcing stub); `$(...)`/backtick injection payloads are
  never executed (delivered literally); worker blanking of hand-edited unsafe
  keys intact.

## v3.0.5

**Hygiene/leak fix: purge runtime run/spool artifacts from the repo AND the
shipped zips.** User caught 55 TRACKED runtime artifacts - lab/dev-run
event-count files (`bucket_roller/state/runs/*.pre/.post/.eventcount/.fields`)
plus `state/spool/oneshot.ndjson` - duplicated into BOTH `releases/` trees, so
they SHIPPED to customers in the install zips (severity: lab-run metadata -
run_ids, index names, counts; verified no secret values). Root cause:
`.gitignore` had no `state/` rule and `package-variants.sh` copied the whole
app tree into the built variants.

* Untracked (git rm --cached) all runtime state from the source tree AND both
  releases trees; the lab artifacts are deleted from disk. `.gitignore` now
  excludes `bucket_roller/state/`, `releases/*/bucket_roller/state/` and
  `*.ndjson` (a future legit placeholder would need an explicit negation).
* `package-variants.sh` strips `state/` AND `log/` from BOTH built trees -
  releases can never carry run artifacts again; a fresh install recreates
  `state/` at runtime (ensure_tool_layout + worker/enqueue mkdir -p).
* New harness guard test 67: no state runtime subdir or *.ndjson tracked
  (source or releases, git-context; on-disk equivalent in the git-archive
  export), and fresh package builds carry no `state/` dir or `*.ndjson`.

## v3.0.4

**Corporate-defect fixes (user on 9.4.16 ENTERPRISE clustered indexer, service
user `rcas`, home `/u01/splunk`: "it doesnt even rename the buckets").**

* **Splunk identity auto-detection**: `SPLUNK_USER`/`SPLUNK_GROUP` no longer
  blind-default to `splunk` - they are auto-detected from the RUNNING splunkd
  process owner (`br_splunkd_owner`, shared lib), flag/env/config still wins,
  `splunk` survives only as the no-splunkd fallback; identity + source logged
  at INFO. The wrong identity sent `run_splunk` down a `su - splunk` path
  (user absent -> abort BEFORE any rename) and made stray/chown logic reason
  against the wrong owner. `check_capabilities` now also emits a LOUD
  actionable diagnostic when a bucket dir's owner != the effective identity
  (never a silent skip), and its guidance names the detected user. Worker
  mirrors the detection (su fallback + root-chown target).
* **splunkd discovery CASE fix**: the old `pgrep -f Splunkd` (capital S,
  case-sensitive) NEVER matches the real lowercase `splunkd` - the corporate
  log read "no running Splunkd process found" while Splunk was up, blinding
  owner detection. One shared lowercase discovery everywhere now.
* **Enterprise auth wall (roll-hot-buckets)**: `splunk _internal call` demands
  auth on enterprise (the 9.2.1 FREE lab never exercised that wall - every lab
  proof passed without it). The roll now runs a fallback chain: unauthenticated
  local management REST POST -> operator SESSION KEY (`--auth` /
  `BUCKET_ROLLER_AUTH`; the app queue path threads the operator session
  automatically via job spec -> worker -> CLI ENV, charset-validated, never
  logged/argv past enqueue, blanked before terminal job moves) -> `_internal
  call`. Failure = CLEAR actionable ERROR naming the command + auth reason +
  management-port override (`BUCKET_ROLLER_MGMT_REST_BASE`) - never a bare
  "command failed at line N" - and nothing is renamed. Oneshot delivery runs
  in the effective service-user context and names the auth wall (401/403
  probe) + the HEC escape hatch instead of silently spooling.
* **Dry-run clarity**: a dry run can no longer read like a completed mutation -
  "N bucket(s) suffixed with GUID" -> "DRY RUN - would suffix N ...; NOTHING
  was changed"; run_end -> "DRY RUN preview complete; NOTHING changed (0
  renamed); outcome=dry_run_preview"; the webapp badges every run DRY RUN vs
  REAL and shows the REAL run's actual renamed count (the audit stream carries
  the exact refusal/capability error + guidance).
* **SECURITY - cluster secret redaction**: the guard's conf scan + btool
  evidence printed FULL conf lines, leaking `pass4SymmKey` (cluster
  symmetric-key material, "$7$..." blob) into evidence/UI/log. Both emitters
  now output KEY NAMES ONLY (verdict logic unchanged: name presence =
  positive).

**Event-count audit: PRE/POST proof that no legacy event is lost (user
requirement, verbatim: "for auditing a requirement is to have a count of the
event pre migration (legacy buckets) and after migration (prove all legacy
events are clustered)").** New module `bin/br_eventcount.py` (agent-B unit,
live-proved on akasplunk 9.2.1: dbinspect `eventCount` = ONE job ~0.5 s for 53
buckets, sum == index `totalEventCount` EXACT; tstats per-range double-counts
overlaps and stays the labeled alternative; bundled py3.7 lacks ssl so the REST
path runs via `splunk cmd python3`, pure/reconcile paths interpreter-agnostic).
Contract: `{ok,method,index,total,per_bucket,error}` per count; `reconcile()`
turns PRE+POST (SAME saved ranges - after the rename the dirs are
GUID-suffixed) into `{events_before, events_after, delta, verdict}`.
**unavailable != 0 everywhere** - a failed count renders null/gray, never a
fabricated zero. Integration: CLI PRE snapshot before `stop_splunk` + POST +
reconcile after the drains (per-index `event_count` audit line + additive HEC
keys + `state/runs/<run_id>.<index>.eventcount.json` + job_id-keyed aggregate);
worker `state/done/<job>.state.json` carries `event_audit` (absent record =>
honest `verdict=unavailable`); `br_api` GET payload gains `event_audit`
(new pure parser `br_logparse.event_audit_tail`, run_end aggregate token
attached to runs) + read-only POST `count` action (operator session key, no
stored creds); run history gains an events (pre → post Δ) column with verdict
chips (pass/mismatch/unavailable), the audit screen an Event-audit panel.
Harness: test 64 wraps `tests/test-eventcount.sh` (14 hermetic sub-tests).

**README: indexer-cluster install guidance (user hit this live).** The app
runs on INDEXER PEERS (buckets are local; the manager has none); a
manager-`etc/apps` install does NOT distribute. Two paths documented: per-peer
direct install (remove old copies from `etc/apps` AND peer-app dirs first,
unzip → `etc/apps` → chown → RESTART splunkd) vs manager-apps +
`splunk apply cluster-bundle` (peers restart; remove direct peer copies to
avoid dual-copy conflict). Run per peer holding legacy buckets; on clustered
peers the verdict is `clustered` (allowed by default), `--force`/`force=true`
stays the audited operator bypass when detection is wrong.

## v3.0.3

Two user-reported defects fixed together, plus the operator-decided force path.

**1. The app must NOT assume /opt/splunk (user defect, verbatim: "ADN THE
ISSUE IS: ITS NOT NECESSARY /opt/splunk the location!!!!").** Four places
hard-assumed the install dir: the worker's bare `SPLUNK_HOME` default, the
webapp REST handler's `or "/opt/splunk"` fallback, hardcoded audit-log copy in
the UI, and per-script private detection loops. Fix: ONE shared resolution
implementation (`bin/br-splunk-home.sh`, sourced - same pattern as the cluster
guard lib) used by CLI, worker, enqueue, setup CSC and br_api.py. Precedence:
explicit flag/config > `BUCKET_ROLLER_SPLUNK_HOME` > `SPLUNK_HOME` >
**app-relative** (`<app>/../../..` - correct for ANY install location) >
running-splunkd `/proc/<pid>/exe` discovery > `/opt/splunk` >
`/opt/splunkforwarder` > `$HOME/splunk`; EVERY candidate validated
(`etc/instance.cfg` + `bin/splunk`), nothing ever guessed silently. br_api
passes the resolved home to the guard subprocess EXPLICITLY (splunkd does not
reliably export env to handler contexts). This is very likely the ROOT CAUSE
of the 9.4.16 guard complaint: a wrong/empty home blinded the conf scan and
the btool signal => "inconclusive" => unknown verdict on a genuinely clustered
instance. Harness: test 62 (app-relative wins with env unset, br_api guard env,
worker drains against a non-standard fake home, grep-guard against bare
`/opt/splunk` fallbacks).

**2. Evidence-rich cluster detection (continues).** The guard now reports WHY:
HTTP status + ~200-char body snippet, confs scanned (system/local AND
system/default) with the `[clustering]` keys found (widened: `mode`,
`manager_uri`, `master_uri`, `pass4SymmKey`), btool signal
(`splunk btool server list clustering`) as a credless CLI fallback, and the
full evidence chain in `brsetup -action cluster_check` + the guard detail. A
401/login-HTML body is explicitly classified "inconclusive: authentication
required" - never a guess. Harness: test 48 extended (auth-HTML classifier,
system/default scan, btool stub).

**3. Force past the cluster guard (operator decision).** The machine still has
to be clustered to run by default (standalone/unknown REAL runs refuse;
dry-run and test mode never do), but detection can be wrong - so there is now
an explicit, audited bypass for ANY verdict on every path: CLI `--force`
(loud WARN audit line + stderr warning naming the verdict and summarising the
evidence); queue path `--force` / job spec `"force":true` (worker honours it,
logs LOUDLY, re-passes `--force` to the CLI; old jobs without the key = false);
REST API `queue` with `force=true` (guard bypassed only then; app log records
verdict + forced flag on every queue attempt); webapp "Force past cluster
guard" checkbox (warning styling, two-click confirm, `force` rides the payload
ONLY when selected). The legacy `--i-know-standalone` hatch is unchanged
(standalone verdicts only, CLI only). Harness: test 63 (CLI bypass + audit,
forced queue e2e drain, unforced refusal intact on all verdicts, UI payload
conditional).

## v3.0.2

Three lab/user-reported fixes.

**1. Setup screen: index status stuck on MISSING after "Create indexes" (lab
bug report).** Two layers, both fixed at the root: the SPA rendered the index
table once per route and its action handler only updated the status line, so
the table kept the pre-action MISSING chips; and even a re-fetch would have
been stale — the 30 s scan TTL cache served the pre-create filesystem and
write actions never invalidated it. Now: `webapp/js/screens/setup.js` shares
one row renderer between initial render and the post-action refresh, and on a
successful action flips the touched rows to the CLI's AUTHORITATIVE result
(its CSV `step,result,detail` lines — `created`/`present` → PRESENT) with no
manual reload; if no authoritative rows come back it re-fetches fresh state.
Server side: `br_api.py` gains `invalidate_scan_cache()`, called on every
successful write action (admin actions + queue) so the next scan sees the real
tree. Harness test 59: node-driven setup.js action→table consistency + server
cache-invalidation contract.

**2. Exec-bit hardening (clean-room finding).** The /dl zips store correct unix
modes, but a mode-DROPPING extractor (e.g. `python3 -m zipfile`, which has no
`unzip` on the box) strips exec bits from `bin/`. The old
`[[ -x "$worker" ]] || return 0` guard in enqueue then SILENTLY skipped the
worker spawn — the job sat in queue/ forever with no diagnostic (lab-proven).
Now both spawn sites fall back to the interpreter (`bash "$worker"`, and
`bash`/`python3` for a non-exec `--cli-bin` in the worker) and log a LOUD WARN
to the app log so operators know to `chmod +x <app>/bin/*` or re-extract with
`unzip`. Harness test 60: non-exec worker still drains the queue via fallback
with the WARN present, plus the enqueue spawn-fallback shape.

**3. Webapp launcher view on Splunk 9.4 (user report).** Two defects: the red
"This dashboard version is missing" banner, and white Splunk page chrome
around the branded card. Root cause of the banner: the launcher's root was a
version-less `<dashboard>` tag — Splunk ≥ 9.0 (jQuery-3.5 enforcement) renders
that banner over ANY version-less dashboard root; the documented requirement
is a `version` attribute (the six classic views already carry
`<form version="1.1">`). The launcher now uses the same root, and its outer
div is `position:fixed` over the whole viewport (brand aubergine → near-black
gradient, SPA-matched card + CTA) so no white chrome shows. Still
sanitiser-safe (div/p/a/img only). Harness test 61 pins all three properties.
Final visual proof of the banner fix needs a 9.4 instance (lab is 9.2.1,
where the banner never renders); the attribute requirement itself is pinned
per Splunk's documented behavior.

## v3.0.1

Release packaging — tracked variant trees for /dl distribution. `tools/
package-variants.sh` now ALSO writes the built variant trees to tracked
paths — `releases/classic/bucket_roller/` + `releases/webapp/bucket_roller/`
— so shouldipanic's sync.py can zip them straight from main; `dist/` stays
ignored local-only. The packager strips `__pycache__`/`*.pyc` from every
built tree. Harness test 58 pins: releases trees exist, match the source
version, classic = zero webapp refs, webapp = launcher only (no dashboards),
all XML well-formed across source + both releases trees, and the trees are
NOT git-ignored (visible to git-archive/codeload). No runtime changes.

## v3.0.0

Restructure + honesty + legibility + performance + executing buttons (one
release, three add-on rounds folded in).

**A. TWO APP VARIANTS, BOTH NAMED bucket_roller** (`tools/package-variants.sh`
-> `dist/bucket_roller-classic/bucket_roller/` + `dist/bucket_roller-webapp/
bucket_roller/`; a customer installs exactly ONE; served as
`splunk-bucket-roller.zip` / `splunk-bucket-roller-webapp.zip`, top level
`bucket_roller/` in both):
- *classic* — the app minus the webapp statics and minus the open-webapp nav
  anchors in the six views; the tree must not mention the webapp at all
  (harness test 54 greps it). Edition text in `[launcher] description`.
- *webapp* — same backend + the webapp statics + ONE minimal launcher view
  (wordmark + a single out-link to the SPA; no fieldset/input/nav tags).
  The six dashboards are NOT part of this variant.

**B. SCENE DATA HONESTY + LEGIBILITY** — the swarm is DATA: one block per
REAL legacy/migrated bucket (per index, from the REST payload), scattered
ONLY in the central region so the text margins stay clear; zero buckets ->
minimal dust + "no data yet — queue a run"; the ember trail (#eglow) and the
traveling monolith appear ONLY with a run in flight. Every unboxed readout
gets a dark scrim + text-shadow. CANDIDATE HONESTY (user screenshot: 20+
"0 legacy · clean" rows): an index is offered only when it actually holds
legacy buckets (`payload.indexes`); the full scan ships as `payload.buckets`
for totals/scene; the migration table shows a transparent "N indexes clean
(not shown)" line and an honest empty state.

**TYPE SCALE** — every text surface up: body/log/table/console >= 14-15 px,
labels/captions/heads >= 13-14 px, hero numerals stay display-scale; line
heights and the row grid widened so nothing wraps or overflows (harness test
56 fails on any sub-13 px font-size in the shipped css).

**C. ACTION BUTTONS EXECUTE** (webapp variant UX; endpoint shared) — POST
`/bucket_roller/api` action endpoints run the SAME server-side code paths as
the CLI (`bucket_roller_setup -action ...`, `bucket-roller-enqueue --index ...`):
setup's create_indexes/status/detect and the migration queue (selection +
dry_run/test_mode). Auth choice documented in br_api.py: requireAuthentication
gates every method; destructive actions (create_indexes, REAL queue) add an
admin-role check via current-context, FAILING CLOSED; the standalone guard
refusal and the queue allowlist are enforced server-side, not displayed.
Buttons render pending/success/error in place; no "print the SPL" handlers
remain (the SPL blocks stay as documentation). `web.conf` now exposes POST.

**PERF PASS** — measure, don't guess: server scan memoizes bucket bytes on
dir mtime (unchanged bucket = ONE stat) + the log parse memoizes on
(size, mtime_ns), so the 3 s audit polling costs a dict hit between changes;
client: rAF frame-budget guard degrades below 45 fps (blur off, 3 of 6 cube
faces, twinkle/swirl off - screenshots still intentional), hidden tabs pause
scene animation AND polling, the audit console is incremental (no innerHTML
rebuild per flush), panels get `contain:paint`. Harness test 57 gates a
600+120-bucket tree: cold scan < 4 s, warm <= cold, payload median < 250 ms.

Suite 54 -> 58 tests (54 variants, 55 actions, 56 scene/type, 57 perf; test
52 extended with the candidate-honesty fixture). Version bump 2.9.5 -> 3.0.0.

## v2.9.5

`historydb` added to the server-side candidate policy (`SERVICE_INDEXES` in
`br_logparse.py`): user-confirmed service-internal store. It carries `db/` +
`colddb/` dirs on the lab, so it passed the v2.9.3 dir-requirement gate and
was offered as a (zero-row) candidate; set membership now keeps it out like
fishbucket/hashDb/kvstore et al. Test 52's lab-layout fixture gains a
historydb dir with legacy buckets in both subdirs - fails pre-fix, passes
post-fix - plus an explicit `is_candidate_index("historydb")` assertion.
Version bump 2.9.4 -> 2.9.5.

## v2.9.4

Audit fixes — polish (minor/nit items from the same read-only audit):

- **m1 audit console order**: the pool is newest-first and the console label
  says "newest first", but both consoles PREPENDED (inverted display). Both
  `scene.js` `CalScene.audit` (overview mini-audit) and `audit.js` (stream)
  now append; the stream preserves scroll position across the 3 s repaint.
- **m2/n2 scene cleanup**: the audit interval and the ringTravel `<style>`
  are now tracked and cleared/removed by `CalScene.unmount()` - route changes
  no longer leak a ticking timer or style nodes.
- **m3 reduced motion**: the comet trails' SMIL `<animateMotion>` ignores CSS
  `prefers-reduced-motion`; `mount()` now calls `svg.pauseAnimations()` when
  the user prefers reduced motion.
- **m4 perf**: the filesystem scan gets the guard's 30 s cache, and the log
  read is tail-bounded (last 4 MiB, partial head line dropped, 20 000 parsed
  lines cap) - the SPA polls every 3 s and only renders the newest 40.
- **m5 log state**: `missing` (no run logged yet) and `unreadable`
  (permissions) are now distinct payload states (`log.state`), surfaced in
  the audit screen's Host/Stream stats instead of a bare empty console.
- **m6 progress copy honesty**: the progress verdict claimed "present on >= 1
  server" and a snapshot-index replication source the webapp never reads; the
  counts are the db/ vs colddb/ filesystem scan. Copy reworded; the redundant
  "replicated" column (== migrated by construction) removed. No snapshot
  querying added (per audit).
- **n1**: errorPanel escapes `err.message` (can carry endpoint text).
- **n3**: dead `header{}`/`header img{}`/`header .lbl{}` rules deleted from
  scene.css (no screen renders a `<header>` since v2.9.2).
- **n4**: `:focus-visible` outlines on nav links + buttons; the active nav
  link gets `aria-current="page"`.
- **n6**: `tools/sync-webapp.sh` added to the harness shellcheck list (test
  7); new test 53 gates the data.js session-expiry bounce, the m5 log states
  and the m4 tail-bounded read.

Suite 53 -> 54 tests. Version bump 2.9.3 -> 2.9.4.

## v2.9.3

Audit fixes — correctness + security (read-only audit, file:line evidence):

- **M1 candidate leak**: `br_logparse.scan_indexes` enumerated every dir under
  `var/lib/splunk`; the SPA only skipped `_`, so service/app stores (osk3s,
  siw, ame_default, defaultdb, fishbucket, hashDb, kvstore, modinputs,
  persistentstorage, summarydb) and `audit` leaked into the candidate table as
  zero-row junk / phantom totals (live lab: 202 "legacy" buckets, all from
  service stores) while the queue allowlist disagreed. Fix server-side: only
  dirs with a real `db/` or `colddb/`, minus `_` prefix and a new
  `SERVICE_INDEXES` set that EXTENDS the queue's `SYSTEM_INDEXES` semantics;
  client-side `_` filters removed (single source of truth). Harness test 52
  mirrors the lab layout and fails pre-fix + guards queue/policy drift.
- **M2 guard detail**: `br_api._guard` called `br_cluster_detail` without the
  mode, so the lib's case fell to the wildcard and the detail line always said
  "could not be determined" next to a confident mode chip. Mode is now passed
  as `$2`; test 52 verifies detail-vs-verdict per mode via the lib's stub probe.
- **M3 XSS**: `scene.js` `CalScene.audit` built innerHTML from raw log fields
  (messages carry arbitrary text incl. echoed command strings). All three
  fields escaped; test 52 pushes an XSS line through the real module under
  node.
- **M4 dead in-flight detection**: progress.js matched a mockup-fiction
  regex (`rolling bucket <b> · <x> GB`) the CLI never writes. Now maps the
  real per-bucket line (`renamed <b> -> <b>_<guid>`, bucket-roller:892)
  newest-first from the audit tail; invented size/speed/est-finish fields
  removed (the log carries none). Test 52 feeds real CLI output lines.

Version bump 2.9.2 -> 2.9.3.

## v2.9.2

Polish: the overview art screen no longer renders the mockup's own fixed art
header (wordmark + "BUCKET ROLLER · OVERVIEW" line) - the SPA shell's fixed
nav bar is the single chrome across all six screens; live evidence showed two
stacked wordmarks (`webapp-overview.png`, v2.9.1). The unboxed stats, data
labels and recent-events panel are independently positioned and stay put.
The other five screens render boxed panels only - no duplicate chrome found
(grep-verified: the wordmark asset appears only in the nav). The screens.css
overview-only header offset rule is removed with it. Version bump 2.9.1 ->
2.9.2 (cache-bust refs + view anchors follow, as always).

## v2.9.1

Webapp data layer — the six screens now show REAL data, no mock fallback:

- **`default/restmap.conf`** registers ONE same-origin JSON endpoint
  (`/bucket_roller/api` -> `br_api.BrApiHandler` in `bin/`, authenticated via
  the Splunk Web session cookie; stanza usage per the restmap.conf spec +
  Splunk's "Extend Your Splunk App with Custom REST Endpoints" guide).
- **`bin/br_logparse.py`** — pure parser (no splunk imports, unit-tested by
  harness test 51): groups runs from `<app>/log/bucket_roller.log` on the
  run_start/run_end tokens the CLI writes, audit tail + 7-day stats, and the
  filesystem scan of `var/lib/splunk/<index>/{db,colddb}/` (the CLI's own
  authority for legacy detection). **`bin/br_api.py`** is a thin handler over
  it (one payload: stats + runs + audit + candidates + guard verdict; guard
  probed via the shared cluster lib with a 30 s cache, fail-safe "unknown").
- **`default/web.conf` `[expose:bucket_roller_api]` is REQUIRED**: the restmap
  route matches on splunkd (8089) but Splunk Web (8000) only proxies app
  endpoints under `/splunkd/__raw` that web.conf exposes - live-proved on
  akasplunk (404 at the web layer, 500-from-handler on 8089 without web.conf;
  stanza shape per the version-matched `web.conf.spec` shipped in
  `$SPLUNK_HOME/etc/system/README/`). Harness test 51 guards it.
- **Auth posture, measured (evidence):** external unauthenticated 8089 -> 401
  (`requireAuthentication = true` enforced); requests originating on the
  Splunk host itself -> 200 (host-local trust, same trust domain as splunkd);
  the Web layer demands a session (303 `account/login?session_expired=1`).
- **SPA `js/data.js`**: one cached same-origin fetch; an expired session
  (303 -> login, followed silently by fetch) bounces to
  `/en-US/account/login?return_to=<webapp>` - proven live by the navigation
  chain (this Free lab's login page never renders a form for anonymous users,
  so the re-login leg cannot be demoed here); every other failure renders the
  shell error panel with retry. The local log stays the source of truth -
  ingested events may lag while Splunk is stopped.
- Screens switched from their MOCK objects to `load()` adapters over the
  endpoint; harness test 51 fails if a MOCK token reappears in `webapp/js/`.
  Parser fidelity fixes found by live data: run ids are uuidgen UUIDs (not the
  mockup's `br_` form), `indexes=` must not match inside `skipped_indexes=`,
  and the audit "rolled" counter keys on the CLI's real roll wording.
- Live proof on akasplunk 9.2.1: endpoint JSON (26 indexes, 5 runs, 40 audit
  lines, guard standalone) + six screens with real data (screenshots
  `webapp-*.png` at the workspace root), view anchors + six Simple-XML views
  re-probed green (pill v2.9.1).

## v2.9.0

Webapp foundation (dual UI - the Simple-XML views stay; this is additive):

- **`webapp/` at the repo root** - vanilla HTML/CSS/JS, no frameworks, no build
  step: `index.html` shell with hash routing (`#/overview`, `#/migration`,
  `#/progress`, `#/history`, `#/audit`, `#/setup`) over the SIX approved
  screens (overview void-swarm art + five boxed ops screens), ported from the
  signed-off mockups (`scene.css`/`app.css`/`scene.js` + per-screen modules in
  `js/screens/`). Mock data only in this round; the real data layer lands in
  v2.9.x. Fonts + logos copied from the Calaguard brand kit (SIL OFL / brand).
- **`tools/sync-webapp.sh`** mirrors `webapp/` ->
  `bucket_roller/appserver/static/webapp/` (the mirror ships inside the app
  package); harness test 50 fails if the trees drift. Harness test 47 now also
  pins `webapp/js/version.js` BR_VERSION to app.conf.
- **Dual-UI nav:** all six Simple-XML views carry a static `open webapp`
  anchor in their nav band (plain `<a>`, no renderer-breaking controls); the
  webapp nav links back to `splunk home`.
- **Cache-bust + i18n stub (empirical on 9.2.1):** Splunk serves app static
  with ~1-year cache-control, so every asset reference in `index.html` AND the
  six view anchors carry `?v=<version>` (harness test 50 guards sync); and
  Splunk's static server injects an `i18n_register()` preamble into served
  `.js` files - harmless inside dashboards (the function exists there) but
  fatal on a standalone page, so `index.html` stubs it before loading the
  scripts.
- Shell deviations from the mockups (noted for the record): the SPA keeps the
  fixed nav on the overview art route too (the mockup art page has none) and
  nudges its art header below it; `scene.js` gained `unmount()` for per-route
  scene swaps; setup action buttons print the equivalent SPL instead of
  simulating results (side effects stay CLI-only).

## v2.8.1

Layout fixes (steer 2026-12-10: migration_progress tile row collapse +
page-level horizontal scrollbar; root causes verified in lab DevTools):

- **Page horizontal scroll on every view below 960px:** Splunk forces
  `min-width: 960px` on the dashboard body. Zeroed
  (`body.dashboard-dashboardpage { min-width: 0 !important; }`) - views
  reflow instead of scrolling; gradient stays full-bleed.
- **migration_progress tile row:** Splunk lays dashboard cells out as FLOATS
  with inline %-widths and CONTENT-BOX sizing, so the app's
  `.dashboard-cell { padding: 0 8px }` added 16px to every cell rect -
  7 cells x (14.2857% + 16px) overflowed the row and the floats wrapped
  (headings squeezed to mid-word wraps). Fix: `box-sizing: border-box` on all
  dashboard-body descendants (the % widths now include the padding: cells
  share the row evenly at any width) + `overflow-wrap: break-word` on panel
  titles/labels for graceful narrow-window wrapping. Below a 960px window
  Splunk's own stack loses to the inline %-width (measured: 14px overflow at
  900px on migration_progress), so a ≤960px media query forces cells back to
  full-width blocks - narrow windows wrap gracefully, no page scroll.
- **migration_progress nav band:** the custom nav rode the BOTTOM html panel
  (test 24 pinned `rows[0]` to the verdict row), putting it ~1600px down a
  2000px page - invisible on arrival. Moved to its own top row (Row 0), like
  the other five views; test 24 now skips nav rows when looking for the
  verdict row, and a new guard asserts the FIRST row of every view is the
  nav band.
- Harness test 44 gains the width-regression guards (the two selectors above
  must stay present in application.css).

## v2.8.0

Stage-d colddb parity (steer 2026-12-10; folded out of the 2.7.x rounds and
re-applied last per steer - minor bump: new feature surface):

- **`--test-cold-buckets N` (TEST-ONLY, 0..50, default 0):** test mode stages
  N synthetic legacy-format EMPTY bucket dirs into each selected index's
  `colddb/` (`db_<epoch>_<n>`), so a rehearsal also exercises the
  `promote_cold` path - parity between the `db/` seed path and the cold path.
  Requires `--test-mode` (exit 2 otherwise; throwaway indexes only); never in
  dry-run (plan-only stays plan-only). Flag + `BUCKET_ROLLER_TEST_COLD_BUCKETS`
  env; usage documents the empty-dir/fsck caveat.
- **run_end (test mode):** gains `colddb_fixtures=<n>` next to the seeded
  total; `total_legacy_buckets` now includes the staged cold fixtures.
  Additive token - the overview rex (`total_legacy_buckets=` split) and the
  run_history outcome extraction are unaffected (verified against both SPL).
- Harness test 45 (fills the numbering hole): colddb promotion parity on a
  filesystem fixture (promote moves the colddb legacy dir into db/, count
  parity, GUID-rename parity db/+colddb/ = 5) + `--test-cold-buckets`
  validation (test-mode-only rc 2; >50 rc 2).
- Live proof on akasplunk 9.2.1: REAL migration on the standalone lab via the
  documented `--i-know-standalone` escape hatch (3 colddb fixtures promoted
  colddb->db, 6 dirs renamed with the hyphenated instance GUID, rc 0, scratch
  index cleaned) + test-mode run staging cold fixtures (log lines
  "staged synthetic legacy colddb fixture ..." + run_end `colddb_fixtures=`).

## v2.7.2

Dark overhaul (steer 2026-12-10; CSS-first, live-verified per view on
akasplunk 9.2.1):

- **Dark ground:** full-bleed `aubergine-800 #3a1030 -> granite-950 #1e0f1c`
  gradient (fixed) + ridge-contour watermark as a fixed pseudo-element at
  0.09 opacity BEHIND all in-flow content (negative z-index): visible in the
  ground gaps, never over running text. The fractal-noise grain is gone.
- **Every surface dark, empirically:** Splunk's chrome never sets
  `data-theme="dark"`, so the dark palette is re-declared on
  `body.dashboard-dashboardpage` - every var()-based surface in
  application.css (panels, table chrome, pre/chips, footer, modals, status
  lines) follows automatically; chart surfaces forced transparent + axis/legend
  ink on the dark ground.
- **Nav fuses into the gradient:** the nav band is transparent (ridge drift
  only, no card edge); its panel row is de-carded so the gradient shows
  through. Version pill token fixed (`--aubergine-200` never existed ->
  `--aubergine-300`).
- **Type:** Archivo 600/700 headings, snow `#faf8f7` / granite-300
  `#c2b3bf` ink on the dark ground; JetBrains Mono for data (unchanged).
- **Cluster-refusal banner restyled for the dark ground:** BIG strip on
  surface-2 with a Swiss-red left rail + red icon (still loud, now on-brand);
  the FILLED red element of a view remains the single CTA (one per view).
- Escape-hatch doc line stays (webapp-chrome.css import untouched).

## v2.7.1

Cluster guard + skipped-indexes audit (steer 2026-12-10; the lab instance is
standalone, so the guard is exercised for real there):

- **Shared detection lib `bin/br-cluster-guard.sh`** (sourced by CLI, enqueue
  and `brsetup -action cluster_check` - one implementation, no disagreement
  possible): REST `/services/cluster/master/info` probe (clustering
  license-gate ERROR = definitive standalone; `cluster_name`/`master_guid` =
  clustered) + `server.conf [clustering]` operative-key positive; anything
  else = `unknown`, which FAILS SAFE. Stub hook
  `BUCKET_ROLLER_CLUSTER_PROBE_FILE` for harness tests 48/49.
- **CLI:** REAL runs are refused on non-clustered/unknown instances BEFORE
  any side effect (exit 1, actionable message); dry runs continue with a
  WARN; test mode is unaffected (it exits before the guard). Documented
  CLI-only escape hatch `--i-know-standalone` (flag-only - no env var, no UI
  path; logged loudly). Usage + docs/app.md document the policy.
- **Queue path:** enqueue refuses REAL jobs on non-clustered instances with
  NO override (the UI stays clean); dry-run/test-mode jobs queue normally.
- **brsetup:** new `cluster_check` action - CSV row
  `cluster_check,<mode>,<detail>` (detail semicolon-safe, no commas) feeding
  the Start Migration verdict table.
- **Views:** Start Migration gains the BIG brand-red cluster-guard banner +
  live verdict table (`<format type="color">`: clustered green,
  standalone/unknown red); Run History gains a **skipped-indexes panel**
  (run_end `skipped_indexes=` token; honest "(not recorded - pre-v2.7.1)"
  fallback). The run_end audit message now carries
  `skipped_indexes=<idx:nothing_to_migrate,...|none>` (additive token after
  `skipped=`; overview.xml rex + run_history outcome extraction unaffected -
  verified against both SPL strings); test-mode run_end carries
  `skipped_indexes=none`.
- Harness: default clustered probe stub exported harness-wide (existing
  REAL-path tests keep their meaning on dev boxes without Splunk); lib added
  to the test-7 shellcheck list + test-16/31 bin whitelists; test 44 gains
  banner/cluster_check/skipped-panel assertions; NEW test 48 (lib detection
  stubs + CSV-safe detail + refusal text) and test 49 (enqueue refusal /
  dry-run / test-mode / clustered pass).

## v2.7.0

Start Migration interaction rework + HEC out of the UI (steers 2026-12-10;
user on v2.6.4: "it says to select, but when i click on an index it just
opens the search"):

- **Legacy-only migration-candidate list:** step 1 now queries dbinspect
  (index=* all-time - unscoped returns 0 rows and rows are time-range
  filtered, v2.6.2 quirks) and lists ONLY indexes that actually carry stray
  legacy-format buckets: system indexes (^_*) never appear, legacy = the
  directory-name pattern matched in `path` (dbinspect's bucketId is
  "index~gen~GUID", NOT the dir name - live-verified), plus a per-index
  count column and an honest empty state ("nothing to migrate - all buckets
  carry the GUID suffix") via an appendpipe message row (mechanism
  probe-verified).
- **Honest interaction model, zero selection copy:** 9.2.1 dashboards cannot
  render clickable per-row links - two probe rounds on akasplunk proved URL
  cells (absolute + relative), link-named fields, eval'd html, drilldowns and
  the event-panel renderer ALL come out inert. Step 1 is now explicitly
  informational; step 2 is ONE accent-red static anchor (the only proven-
  clickable mechanism) preloading `| brqueue -index -dry_run true`: type or
  paste one index name after -index, review, Run. All "pick/select" copy
  killed; one-line flow explanation added.
- **HEC removed from the UI** per user decision 2026-12-10: Start Migration
  option list (-hec_url/-hec_index/-hec_token lines) and Setup (create_hec
  button/link/status/SPL line/advanced paragraph) no longer mention HEC.
  HEC remote forwarding remains fully available via CLI/SPL (advanced);
  removed from UI for now per user decision 2026-12-10 - code untouched
  (--hec-url/--hec-token flags, brsetup -action create_hec, worker token
  auto-discovery, spool path).
- Harness test 44 adapted: legacy-only query assertions (SPL-string level),
  empty-state string, no-selection-copy guard, HEC-absence guard across
  views + setup.js (comments stripped, word-boundary tokens so "Checking"
  cannot false-positive).

## v2.6.4

Stage-c options UX on Start Migration + Setup (wording only, no behavior
change except the queue-link preload below):

- **The queue link now actually preloads a DRY RUN:** the old wording claimed
  the preloaded search "ends in -dry_run true semantics", but the anchor
  omitted -dry_run entirely and the enqueue default is a REAL run
  (dry_run=false). The anchor now preloads `| brqueue -index -dry_run true`,
  so the safe path is the literal one; a REAL run stays a deliberate edit.
- **Options reference restructured (Start Migration step 3):** grouped
  sections (core / rehearsal / advanced), one plain-language line per option,
  defaults + ranges inline (-roll_wait 10, -test_buckets 3 [1-50],
  -test_events 200 [1-10000], auto-detect splunk_home), and the real-run
  danger marked with icon + word (never color alone - brand rule).
- **Setup actions, one line each:** grouped read-only (status = default
  action, detect) vs creates (create_indexes, create_hec); create_hec states
  plainly what it does (a LOCAL HEC input = extra ingest listener on this
  instance; optional, not required). Stale "tick test mode" wording fixed to
  the actual preloaded-search flow; safety reminder now names the preloaded
  -dry_run true default. Button status slots kept as JS feedback targets
  (ids unchanged); new .br-optgroup/.br-opts CSS uses existing brand tokens.

## v2.6.3

- **brqueue / brsetup now actually dispatch on Splunk 9.2.1:** splunkd refuses
  to exec an extension-less bash custom search command from an app's bin/
  (live-verified: even a `#!/bin/sh; exit 0` probe leaves zero side effects,
  dispatch dies "error code 1"), but it DOES exec a `type = python` stanza with
  a `.py` filename (minimal probe wrote its side-effect file). Each command is
  now a thin Python launcher (`bin/brqueue.py`, `bin/brsetup.py`) that execs the
  existing bash adapter with argv unchanged - still exactly ONE implementation
  of the enqueue / setup logic, nothing duplicated.
- **Command output now parses as real columns:** the legacy CSC protocol is
  CSV, and the stanzas' `outputheaders = <list>` attribute was never valid;
  the adapters emitted TSV, which splunkd mis-parsed (first row eaten as a
  field name). Both adapters now emit `header line + CSV rows` (no blank
  line) and the stanzas set NO output-header attribute - live probe commands
  on 9.2.1 proved the documented `outputheader = true` + blank-line form
  SWALLOWS single-row output (renders zero results), while header+rows
  without it renders single- and multi-row output correctly. Harness test 37
  updated to the CSV rows, test 7 (shellcheck gate) now also covers
  bucket_roller_setup.
- Live-proven post-deploy on akasplunk: `| brqueue -index bucket_roller ...`
  lands a real job file in the queue and the worker drains it; `| brsetup
  -action status` returns its rows as proper step/result/detail columns.

## v2.6.2

Fix round for the user-reported "start-migration index list + progress UI
broken" on Splunk 9.2.1 (akasplunk); every item live-verified:

- **migration_progress raw tokens / stuck panels:** `expected_peers` was a
  Simple-XML `<input type="text">` form control. Form controls never
  materialize on 9.2.1 (same breakage class as the start_migration fieldset
  renderer crash), so the token stayed UNSET - the raw `$expected_peers$`
  leaked into panel titles and every `eval expected=$expected_peers$` query
  hung on "Search is waiting for input...". Replaced with the honest
  single-instance literal `1` throughout (indexer-cluster override documented
  inline). No view ships a `$token$` or a form control now.
- **migration_progress "Total buckets 0":** unscoped `| dbinspect` returns
  ZERO buckets on this build (live-verified: `index=*` -> 618 buckets,
  unscoped -> 0) even though buckets exist on disk. All 11 dbinspect queries
  are now scoped `index=* | where NOT match(index, "^_")` - system indexes are
  never migrated, so counting them would make the "complete" verdict
  unreachable.
- **start_migration index list never populated:** the interim version filled
  the list from `start_migration.js`, but the 9.2.1 dashboard sanitizer strips
  `<script>`, so it stayed empty ("Indexes to migrate field broken"). The view
  is now a plain form-free dashboard whose list is a server-side
  `| rest /services/data/indexes` table - populates with zero JS.
- Token-safety audit across all six views: zero raw `$token$`, zero
  "waiting for input" panels.

## v2.6.1

Fix round after v2.6.0, every item live-verified on Splunk 9.2.1 (akasplunk):

- **run_splunk:** the helper invokes the resolved `$SPLUNK_BIN` (was a bare
  name that broke on instances whose binary path differs from PATH).
- **Overview tiles (tile-0):** HEC events carry a NESTED `event` object and
  bare `| spath` does not flatten it on 9.2.x - all dashboard queries now
  extract explicit keys (`| spath output=f path=event{}.k`); `run_end` now
  always carries `total_legacy_buckets` (dry-run and test-mode included) so
  the latest-run tile always has a number. Two more 9.2.1 pipeline quirks
  fixed: `| search isnotnull(f)` silently filters every row, and named-group
  rex patterns written as XML entities reach the engine UNDECODED - tiles use
  `search f="*"` plus entity-free split/mvindex extraction instead.
- **Test-mode reliability:** ingestion verified via indexed `testdata` count,
  roll-hot-buckets retried up to 3x with waits, and a final zero still ends
  with a clear ERROR (state dump + manual trigger command) - never silent-zero.
- **Splunk base-dir auto-detection:** `resolve_splunk_home` order explicit
  flag > env > app-relative layout > splunkd /proc exe > defaults; setup
  command gains `-action detect`; the view base-dir field is optional.
- **count_hot_buckets:** glob loop is pipefail-safe; recounts after the
  indexing lag window.
- **Command registration:** custom commands NEVER registered while their
  names contained an underscore (9.2.1: `brqprobe` runs, `br_qprobe2` ->
  UNKNOWN_OP) and app command registration requires `metadata/default.meta`.
  Commands renamed `brqueue` / `brsetup`; default.meta shipped.
- **Renderer crash fix:** Simple-XML `<fieldset>`/`<input>` form controls make
  the 9.2.1 client renderer throw "Already have instance with id: submit"
  mid-materialization (permanent "Loading..."). All views are fieldset-free;
  Start Migration interim-reverted to the pre-54f4bf6 markup.
- **appLogo 404:** ships `static/appLogo.png` (bundled-app location pattern).

## v2.6.0

Feature release: Calaguard UI restyle + tagline removal, motion/graphics,
app-side TEST MODE end-to-end, UI-only setup (zero manual file edits), and
the ingestion rework (oneshot default, HEC optional).

- **Ingestion rework:** on-instance `splunk add oneshot` is the DEFAULT
  event-ingestion path (test seeding + audit/job events; zero configuration;
  splunk user, no auth — verified on Splunk 9.2.1). HEC REMAINS as the
  OPTIONAL remote-forwarding path: flag/env/config, plus auto-discovery of
  the Setup-view-created `bucket_roller_app` input from
  `splunk_httpinput/local/inputs.conf` (hec_url default
  `https://localhost:8088` — verified live: the collector on management port
  8089 answers 401 on 9.2.1, so the steered 8089 default is corrected).
  Spool-on-failure semantics preserved for BOTH paths (oneshot spool:
  `<app>/state/spool/oneshot.ndjson`, drained after Splunk start like the
  HEC spool). Test-mode runs tag events `test_mode=true` so dashboards can
  filter synthetic activity.
- **App-side test mode (steer 3):** view → CSC → enqueue → worker → CLI with
  the CLI's semantics: `-test_mode true|false`, `-test_buckets N` (1..50,
  default 3), `-test_events N` (1..10000, default 200); index selection is
  mandatory in test mode (exit-2-style clear errors); the worker re-validates
  the knobs and passes `--test-mode --test-buckets N --test-events N` to the
  CLI. The Start Migration view gets a Calaguard-styled Test-mode checkbox +
  numeric inputs + helper text, with a pure-CSS reveal fallback (Splunk 9.2
  strips `<script>` from Simple XML — verified live) and JS-driven
  index-mandatory CTA gating where scripts run.
- **UI-only setup (steer 4):** new `bucket_roller_setup` search command
  (`status` / `create_indexes` / `create_hec`; idempotent; local management
  REST as the splunk user — no auth needed, verified on 9.2) + Setup-view
  buttons (browser-session REST via jQuery, CSRF-safe) + SPL fallback
  snippet. ALL "copy the example conf / mode 600 / paste token" instructions
  removed from Setup view, README and docs; the HEC conf override is
  documented as ADVANCED-optional (remote collectors), never required.
- **UI restyle (Calaguard branding) + tagline removal.** The app UI is fully
  rebranded: aubergine gradient header bands with animated ridge contours,
  Archivo / JetBrains Mono type, card surfaces on a grained snow ground, one
  Swiss-red CTA per view, calm staggered entrances and micro-interactions — all
  pure CSS/SVG and disabled under `prefers-reduced-motion`. The brand tagline
  ("Informationssicherheit aus Graubünden." / "Information security from the
  Swiss Alps.") is **removed from every user-facing surface** (views, CLI
  banner/`--version`/usage, README, NOTICE); brand references ("Calaguard")
  remain. Mechanism note: Splunk 9.2 Simple XML strips `<script>`/`<link>` and
  does **not** autoload `application.css`, so each view loads the theme via an
  inline `<style>` `@import` (verified live on 9.2.1).
- **Custom in-view navigation (steer 8):** every view now carries a Calaguard
  nav bar (logo left, view pills with an aubergine-fill + red-underline active
  state, version + Splunk-home right) rendered inside the view markup, so the
  app navigates like a standalone webapp instead of through Splunk's app-nav
  dropdown. Splunk's global chrome (`#header.splunk-header`) is hidden inside
  the app via `css/webapp-chrome.css` (selectors verified live on 9.2.1); if a
  future Splunk changes them the bar simply remains and the custom nav keeps
  working. **Escape hatch:** delete the one `@import url("css/webapp-chrome.css");`
  line in `application.css` to keep Splunk's chrome (env-style toggle is not
  possible: Simple XML ships no JS on this build). `<nav>` tags are avoided in
  views — the 9.2 sanitizer strips them (verified live); the nav is a
  `div role="navigation"`. `nav/default.xml` stays valid for deep links.
- **Reliable test-mode bucket generation (fast-ship):** after seeding, test
  mode now (a) VERIFIES ingestion via the local management REST (indexed
  `bucket_roller:testdata` count; zero => actionable ERROR diagnosing spool /
  Splunk-up / db-writable), (b) retries roll-hot-buckets up to 3 attempts with
  waits + hot-dir re-polling when legacy buckets are still 0, (c) on final
  zero emits a clear ERROR with the exact tried steps, index state (hot dirs,
  db/ entries, Splunk up?, spool lines) and the manual trigger command -
  never silent-zero; the run exits 1 with a loud summary. A failing roll POST
  no longer aborts the seed loop. Tests 42 (retry path / zero-event
  diagnostics / final-zero ERROR) added.
- **Splunk base dir auto-detection (fast-ship):** `resolve_splunk_home`
  (CLI + worker fallback) - explicit flag/option > env `BUCKET_ROLLER_SPLUNK_HOME`
  > env `SPLUNK_HOME` > app-relative `APP_ROOT/../../..` > running splunkd
  process path (`/proc/<pid>/exe`) > `/opt/splunk`, `/opt/splunkforwarder`,
  `$HOME/splunk`; validation = `etc/instance.cfg` + executable `bin/splunk`;
  invalid candidates are skipped, none-valid => clear ERROR listing what was
  tried. Worker: empty job `splunk_home` => worker flag (trusted) or validated
  default wins, else on-instance detection at job execution. New
  `bucket_roller_setup -action detect` prints the resolved dir + source.
  Tests 43 (order / precedence / rejection / error text) + test 37 extended.
- **Version:** `SCRIPT_VERSION` + `app.conf` → 2.6.0. Suite: 44 passed (new
  since v2.5.0 draft: 37 setup-CSC actions/status (+detect), 38 CSC test-mode
  validation + job schema, 39 worker test-mode argv passthrough, 40 nav
  markup guard, 41 run_splunk binary-prefix regression, 42 test-mode bucket
  generation reliability, 43 splunk-home detection order).
- **Fix (live bug):** `run_splunk`'s direct-exec branch (running as the
  splunk user) executed the bare subcommand without prepending `$SPLUNK_BIN`,
  so splunkd subcommands died with "_internal: command not found" and the
  run aborted (reproduced live on 9.2.1 during test-mode seeding; latent
  since the function was introduced — earlier runs aborted before reaching
  it). The su branch always prepended the binary. Fix: direct branch now
  execs `"${SPLUNK_BIN}" "${cmd[@]}"`; all three callers audited (stop /
  start / `_internal` roll-hot) — bare-subcommand convention everywhere, no
  double prefixing; `oneshot_ingest` prefixes correctly on its own. New
  regression test forces the direct branch via SPLUNK_USER/SPLUNK_BIN stubs.

## v2.5.0

- **Breaking:** the `/opt/splunk-bucket-roller` tool dir and `packaging/`
  (systemd unit + cron) are **REMOVED** — there is no OS integration and no
  install step anymore; the app folder is the whole product. Upgrading from
  v2.4.x: copy the new app folder over the old one, move your
  `conf/bucket-roller.conf` into `$SPLUNK_HOME/etc/apps/bucket_roller/conf/`,
  stop/remove any old worker unit/cron, and optionally delete
  `/opt/splunk-bucket-roller` (the run hints at it once; it never deletes
  anything itself).
- (The UI restyle + tagline removal that landed during v2.5.0 development
  ships as part of **v2.6.0** — see above.)

### Self-contained app — the app folder IS the product

- **Deployment is ONE copy**: `sudo cp -r bucket_roller "$SPLUNK_HOME/etc/apps/"`
  and nothing else. The `/opt/splunk-bucket-roller` tool dir is **removed**;
  all three scripts derive `APP_ROOT` from their own location
  (`bucket_roller/bin/..`, `readlink -f` resolved; override
  `BUCKET_ROLLER_HOME`) and write runtime files under the app folder:
  `conf/` (`bucket-roller.conf` — created by the operator, mode 600 when it
  holds a HEC token; ships `conf/bucket-roller.conf.example`), `log/`
  (`bucket_roller.log`, `worker.log`, `bucket_roller.hec-spool/`), `state/`
  (`queue/ inprogress/ done/ failed/`, lock file, `<job_id>.state.json`) —
  created on first run. The repo-root `bin/` and `conf/` are gone (the
  scripts and example config moved into the app), and **`packaging/` is
  deleted**: no systemd unit, no cron, no apt-style install — zero OS
  integration.
- **Worker auto-spawn replaces systemd/cron**: `bucket-roller-enqueue`
  (called by the CSC after writing the job file — manual enqueues included)
  launches the worker DETACHED and ONE-SHOT: `setsid` + `nohup`, stdio →
  `<app dir>/log/worker.log`, then the worker drains the queue and exits —
  nothing stays resident. New worker flags: `--quiet-secs N` (quiet-period
  recheck between empty rounds; two empty rounds ⇒ exit) and
  `--lock-wait-max N` (bounded lock-held retry rounds — a job enqueued
  during a long migration is drained by the spawned worker instead of being
  orphaned; if the cap is reached the jobs stay in `queue/`, never lost).
  `--daemon` remains for operators who *want* a resident drainer, but
  nothing installs it. Env: `BUCKET_ROLLER_QUIET_SECS`,
  `BUCKET_ROLLER_LOCK_WAIT_MAX`; disable the auto-spawn with
  `BUCKET_ROLLER_NO_SPAWN=1`.
- **Flag rename**: `--print-tool-dir` → `--print-app-dir` (the old name is
  kept as an alias on all three scripts).
- **Legacy `/opt` hint**: the first run now also hints (once) if a non-empty
  `/opt/splunk-bucket-roller` still exists — nothing is moved or deleted.
- **Upgrade note (from v2.4.x)**: copy the new app folder over the old one;
  move your `conf/bucket-roller.conf` into
  `$SPLUNK_HOME/etc/apps/bucket_roller/conf/`; stop/remove any old worker
  unit/cron; optionally delete `/opt/splunk-bucket-roller` (the run hints,
  never deletes). **Self-contained caveat**: runtime files
  (`conf/ log/ state/`) live INSIDE `$SPLUNK_HOME/etc/apps/bucket_roller/` —
  replacing/reinstalling the app folder wipes them, and bundle / SHC
  deployment may propagate or clobber them. Treat the app folder as
  immutable-after-deploy or back up `conf/` + `state/` first.
- **bin/ safety**: the extra executables in the app's `bin/` (CLI, enqueue,
  worker) are inert as search commands — registration is stanza-driven; this
  app declares exactly ONE command (`[bucket_roller_queue]`). Verified
  against the commands.conf spec:
  <https://docs.splunk.com/Documentation/Splunk/latest/Admin/Commandsconf>.

## v2.4.0

### Single self-contained tool dir

- **All tool-written files now live under ONE folder** — the tool's install
  root, derived from each script's own location (`bin/..`, symlinks
  resolved); override with `BUCKET_ROLLER_HOME` (documented default install:
  `/opt/splunk-bucket-roller`). Layout: `bin/` (scripts), `conf/`
  (`bucket-roller.conf` — the default config read path; **no `/etc` lookup
  anymore**), `log/` (`bucket_roller.log`, `worker.log`,
  `bucket_roller.hec-spool/`), `state/` (`queue/ inprogress/ done/ failed/`,
  lock file, `<job_id>.state.json`). All three scripts (CLI, enqueue,
  worker) resolve `TOOL_DIR` identically. Defaults:
  `LOG_FILE=<tool dir>/log/bucket_roller.log` (HEC spool follows),
  `STATE_DIR=<tool dir>/state`, lock at `<tool dir>/state/bucket-roller.lock`
  (the old `/run/lock` + `/var/lock` fallback pair is gone — one location,
  a held lock always fails fast). Upgrade-window note: a v2.3 process still
  in flight during the upgrade locks `/run/lock` while the new binary locks
  `<tool dir>/state/` — for that brief window the two share no lock file;
  within-version mutual exclusion is unchanged (and stricter).
- **Legacy locations are hinted, never touched**: the first run prints a
  one-line INFO for each pre-v2.4.0 location that still holds data — the old
  log (`/var/log/bucket_roller.log`), the old state/queue root
  (`/var/lib/bucket-roller`) and the old config (`/etc/bucket-roller.conf`) —
  pointing at the new `<tool dir>` paths. Nothing is moved or deleted.
- **Upgrade note:** existing installs should move `conf/bucket-roller.conf`
  into `<tool dir>/conf/` (or pass `--config`), and either migrate old
  state/queue files into `<tool dir>/state/` or accept the hints; the tool
  never does this automatically.

### Auto-chown under sudo

- **Root-run artifact net**: whenever the CLI or the worker runs as **root
  (euid 0 — with or without `--as-root`)**, every artifact the run *creates
  or renames* ends up `splunk:splunk`-owned: log file + dirs, lock file, HEC
  spool dir/file, the bucket dirs renamed by this run (exactly those paths,
  tracked in `RENAMED_PATHS` — no recursive sweeps of untouched trees), and
  the worker's state files. Best effort: a failed chown WARNs and never
  aborts; a missing `splunk` user/group WARNs once and is skipped. Non-root
  runs never chown anything. The recursive **stray-dir** sweep stays
  `--as-root`-only on purpose (it touches dirs the run did not create). Env
  overrides for the owner: `BUCKET_ROLLER_SPLUNK_USER` / `_GROUP`.

### App folder renamed + app-first positioning

- **`splunk-app/` renamed to `bucket_roller/`** (via `git mv`): deployment is
  one clearly-named folder — `sudo cp -r bucket_roller "$SPLUNK_HOME/etc/apps/"`.
  Every reference fixed (docs, tests, packaging, views, CSC).
- **App-first:** the Splunk app (Start Migration view → CSC → enqueue → file
  queue → worker → CLI) is the primary way to start and monitor migrations;
  installing the worker is now STANDARD/required for app-triggered runs
  (without it, jobs queued from the UI never run). The CLI ships in `bin/`
  and is the engine the worker invokes; direct CLI invocation is documented
  as the **fallback/legacy** path (headless instances, troubleshooting).
  README install/usage sections, docs/app.md, docs/architecture.md and the
  app's Setup view repositioned accordingly. `docs/splunk-app.md` renamed to
  `docs/app.md`.

### Test mode (`--test-mode`)

- **Seed synthetic legacy buckets** into an explicitly selected, EXISTING
  index on a real (test) instance: ingest synthetic events via HEC
  (`sourcetype=bucket_roller:testdata`) + `roll-hot-buckets` per cycle —
  online, no splunk stop/start, and the tool **never creates indexes**.
  Flags: `--test-mode`, `--test-buckets N` (default 3), `--test-events M`
  (default 200); env `BUCKET_ROLLER_TEST_MODE/_TEST_BUCKETS/_TEST_EVENTS`;
  config keys `test_mode`/`test_buckets`/`test_events`. Requires
  `hec_url`+`hec_token`; an index selection is mandatory (usage error
  otherwise); loud banner + type-yes confirmation; `--dry-run` prints the
  seed plan only; mutually exclusive with `--as-root`. Cleanup of test data
  is an operator action (documented, never automated).

### Post-release delta-review fixes (same release)

- **TOOL_DIR resolution hardened**: CLI + enqueue now `readlink -f` the
  script path first (like the worker) — symlinked or PATH-invoked scripts
  derive the same tool dir as direct invocation; `--print-tool-dir` prints
  the resolved dir on all three scripts (support/debug).
- **Legacy-log hint fixed**: the hint check ran after the log file was
  created, so it could never fire — existence is now captured first.
- **Spool-append can no longer abort a run**: both `hec_spool_append` call
  sites are `|| true` (logging never fails the migration, as documented).
- **Worker root-run chown covers the four state subdirs** (`queue/`,
  `inprogress/`, `done/`, `failed/`): a one-off `sudo worker` on a fresh
  install no longer leaves them root-owned against the splunk-user enqueue.
- **Test mode**: interactive selection now lists ALL existing index dirs
  (a fresh throwaway index has no legacy buckets and must be selectable);
  `--test-buckets`/`--test-events` are validated only in test mode (a stray
  config value can no longer kill a normal run); clear up-front `curl`
  requirement error; dry-run prints "plan only, nothing seeded" instead of
  a completion summary.
- **`RENAMED_PATHS` is now consumed**: the end-of-run log lists exactly the
  bucket dirs this run renamed (the "tracked paths" claim, made observable).
- **Docs**: `worker.log` location corrected in README troubleshooting +
  architecture diagram (it lives in `<tool dir>/log/`, not the state dir);
  README flags table gains the missing `--no-color` (and `--print-tool-dir`)
  rows.

### Versioning

- CLI `SCRIPT_VERSION` and `bucket_roller/default/app.conf` both bumped to
  **2.4.0**.

## v2.3.0

### Packaging & docs — public-repo rework

- **Dropped the setup script** (`splunk-app/bin/setup_hec.sh`) and its
  references everywhere (docs, views, test gate lists). Index/token creation
  is now documented as a **manual, cluster-aware** procedure: indexes are
  created cluster-wide by the operator (Splunk Web → Settings → Indexes, or
  REST `POST /data/indexes/<name>` per their cluster process), and the HEC
  token is created in Splunk Web (Settings → Data → HTTP Event Collector),
  scoped to `bucket_roller`. Exact index stanzas + citations live in
  docs/app.md; the app's Setup view mirrors the steps.
- **Dropped the bundled `splunk-app/default/indexes.conf`**: index
  definitions must not be implied by app deployment — the customer creates
  them in the cluster. `savedsearches.conf` stays shipped (enabled); its
  prerequisite (`bucket_roller_snapshot` index) is documented, not bundled.
  Until that index exists, the scheduled snapshot errors harmlessly.
- **README reworked for a public audience**: cluster-aware install/setup
  flow (CLI per instance → app deploy → indexes cluster-wide → HEC token →
  worker per instance), setup-script instructions removed, all claims
  re-verified against the code.
- **Versioning:** `splunk-app/default/app.conf` bumped to **2.3.0**. The CLI
  `SCRIPT_VERSION` intentionally stays at **2.2.0** — the packaging rework
  changes no CLI behavior; the delta-review CLI touches below (spool perm
  re-tightening, drain documentation) are hardening/documentation, not a
  feature or schema change. The split is deliberate, not an oversight.

### Delta-review fixes (same release)

- **Snapshot search fixed to two-pass aggregation** (blocker): the old single
  `stats … by index, peers` grouped on an OUTPUT alias of the same stats and
  summed `sizeOnDiskMB` across replica copies (clustered dbinspect returns one
  row per bucket per copy). Now: pass 1 `… by index, bucketId` (dc peers,
  max migrated, max sizeOnDiskMB), pass 2 `count/sum … by index, peers`.
- **Defensive nested-event extraction** in every view/query that parses
  `bucket_roller:cli` (overview, run_history, audit, start_migration JS):
  `| spath | spath input=event` (bare spath may yield dotted keys). Audit
  subsearch also fixed to filter `action="run_start"` AFTER extraction.
- **Spool hardening:** dir 0700 / file 0600 re-tightened on EVERY append (not
  just at creation); partial-drain duplication documented (code comment +
  architecture.md failure-modes row — audit duplication tolerable, local log
  stays source of truth).
- migration_progress.xml: consistent `tostring(...)` in the human-readable
  volume eval; trailing newline at EOF. audit.xml comment: dropped an
  unverified subsearch-limit claim.

## v2.2.0

### Features — replication-complete visibility (`migration_progress.xml`)

- **Verdict row (top):** single-value panels answering "have ALL buckets
  arrived on ALL expected peers?" — status word+icon (`(✓) COMPLETE` /
  `(…) IN PROGRESS`), % complete with the transparent formula in the title,
  total / migrated / fully-replicated / pending counts, and remaining
  pending volume in human-readable GB/MB from the real `sizeOnDiskMB`
  dbinspect field (capital B — verified in the search reference). Status
  colors ride the % panel via numeric thresholds (`rangeColors` are
  numeric-only in SimpleXML): warning amber < 100%, success green at 100%.
- **"Buckets not yet replicated" table:** every bucket with
  `peers < $expected_peers$` or not migrated — index, bucketId, peers n/m,
  server list, sizeOnDiskMB, path; sorted by size desc; capped at the first
  1000 rows with a visible truncation note in the title.
- **Trend:** a shipped scheduled snapshot (`default/savedsearches.conf`,
  every 10 min) stores per-(index, peers) bucket counts + volume via
  `| collect` into `index=bucket_roller_snapshot` (stanza in the new
  `default/indexes.conf`; an index definition takes effect on a splunkd
  restart). Two timechart panels: complete % over time and pending
  buckets/volume over time. The chart-time SPL applies the view's
  `$expected_peers$` token (saved searches cannot see view tokens).
- **Reorder:** replication leads; the rename-% chart is demoted to the
  bottom, labeled informational ("the rename phase completes in seconds").
  The v1-compatible SPL snippet panel is kept.

### Features — audit-grade logging hardening (CLI + worker)

- **HEC spool & replay:** events that cannot be delivered — because Splunk
  is stopped during the rename phase (spooled immediately, no retry sleeps)
  or because delivery failed — are appended as NDJSON to
  `<log-dir>/bucket_roller.hec-spool/events.ndjson` (dir 0700, file 0600).
  After `splunk start` succeeds on the NORMAL path the spool is re-POSTed
  and truncated (never inside the failure trap's fast path). Failed drains
  keep the spool for the next run and WARN with its path; a >10 MB spool
  WARNs once. The spooled payload never contains the HEC token. Spooling
  can be disabled with `--hec-spool-dir ""` (env `BUCKET_ROLLER_HEC_SPOOL_DIR`).
- **Audit-rich events (additive schema — no renames, old dashboards keep
  working):** `run_start` gains `operator` (effective user; `SUDO_USER`
  under sudo), `hostname`, `splunk_home`, `tool_version`, `requested_via`
  and (app runs) `job_id`; every `guid_append` rename gains `old_name` +
  `new_name` (plus the existing index/bucket/guid keys); `run_end` gains
  `legacy_counted`, `renamed`, `skipped` and states that the expected
  fully-replicated count equals the renamed total. The worker now passes
  `--requested-via`/`--job-id` down to the CLI so CLI run events correlate
  with the queue job.
- **New Audit Trail view** (`audit.xml`, nav entry): every `bucket_roller:cli`
  event of the last 7 days with the operator resolved per `run_id` from
  `run_start` (left join, explicit fallback marker), plus an actions-over-
  time chart. No red in this view (one-red-per-view budget).
- **Version:** CLI `SCRIPT_VERSION` 2.2.0; app.conf 2.2.0 aligned.

## v2.1.0

### Features

- **Replication progress tracking** (`migration_progress.xml`): live
  per-index replication summary + chart + per-bucket detail (peers holding
  each bucket vs an `expected_peers` form input — default 1 for standalone,
  label points cluster deployments at their peer count), on top of the
  existing migration-% panels; historical-tracking snippet documented.
- **Choose the Splunk base dir per job**: `splunk_home` job option end to
  end — `bucket-roller-enqueue --splunk-home`, CSC `-splunk_home`, Start
  Migration UI field (default `/opt/splunk`), worker passes it to the CLI
  (job value wins over the worker default) and uses it for the Splunk-up
  check. The CLI fails fast with guidance when the base dir/data dir does
  not exist. Path policy: charset allowlist WITHOUT `~` (it is never
  expanded here), and `..` path components rejected component-wise in both
  enqueue and worker re-validation.
- **Fat warning modal** in the Start Migration UI: blocking dialog listing
  the dangers (Splunk stopped during renames, `mv` on live data, no undo,
  backup first, one instance at a time, dry-run first) that must be clicked
  away ("I understand the risks") before the Queue Migration CTA is enabled;
  plus a persistent warning strip (icon + word) that survives JS failure.

### Security & robustness hardening (fix pass)

- **CLI index allowlist**: every selected index is validated (charset, no
  `_` prefix, no system indexes) — `--index`/env/config previously bypassed
  the interactive listing's exclusions and could inject into the `su -c`
  string, traverse paths, or target a system index.
- **Overlapping-worker safety**: the worker re-checks the job file under the
  pickup lock (concurrent pickup -> skip, never run a stale job) and probes
  the migration lock before touching Splunk after a failed job — a run that
  is mid-rename is never sabotaged by a second worker starting Splunk.
- **HEC token hygiene**: the CSC no longer accepts `-hec_token` (search
  history would capture it); enqueue charset-validates tokens and writes job
  files 0600; the worker blanks `options.hec_token` before filing jobs into
  `done/`+`failed/`; Authorization headers now go through `curl --config`
  (stdin) so tokens are not visible in `ps` argv (CLI + worker).
- **Trap-path HEC fast-fail**: inside `on_error`/`on_exit`, HEC delivery is
  a single 3s attempt with no retries/sleeps — logging can no longer delay
  the exit (and the Splunk restart) by ~40s per event.
- **GUID validation**: a corrupted `instance.cfg` guid that is not a valid
  UUID fails loudly instead of suffixing garbage onto every bucket.
- **Monitor one-liner guard**: with `TOTAL_LEGACY=0` the printed paste-line
  would divide by zero; it now prints "nothing to monitor" instead.
- **Arg parsing hardening**: `setup_hec.sh` and the worker reject value-less
  options with a clean usage error (no unbound-variable crash); the HEC port
  hint replaces only a trailing `:8089`; CSC success output no longer prints
  a duplicate header row (commands.conf `outputheaders` owns it).
- **Portability**: empty-array expansions use the `${arr[@]+"${arr[@]}"}`
  idiom (bash < 4.4 safe); bash 4.4+ documented as the supported baseline.

### Delta-review fixes (second round, on the unrequested additions)

- **Warning modal actually renders**: the modal markup was a bare `<div>`
  direct child of `<form>`; SimpleXML only renders content inside
  row/panel/html, so it would have been dropped and the CTA (born disabled)
  would never arm. Now wrapped in `<row><panel><html>`; ids/handlers
  unchanged.
- **initModal degraded path is loud**: if the modal markup never appears
  (poll exhaustion), a br-status warn (icon + word) explains the UI cannot
  arm and points at the plain-SPL fallback `| bucket_roller_queue …`; the
  CTA stays disabled.
- **splunk_home traversal defense in depth**: `..` components rejected
  component-wise (enqueue + worker re-validation); `~` dropped from the
  charset (never expanded in this context). Covered by extended tests 10/12.
- **Replication chart colors**: three series now map to three Brand Book
  tokens — granite-600 `#5f5360` (total), aubergine-800 `#3a1030`
  (migrated), red-600 `#d8232a` reserved for the single key series
  (replicated); `expected_peers` default corrected to 1 (standalone-first).

## v2.0.0

Full rewrite of the v1 bash utility ("Splunk Hot-to-Warm & GUID Append
Utility") into a packaged repository: CLI + config + optional Splunk app +
optional HEC logging + test harness. v1 flow and UX are preserved; the fixes
and behavior changes below are the deltas.

### Privilege model (splunk user, no sudo)

- **No blanket root requirement.** The standard case runs as the `splunk`
  user: splunk owns its instance, can stop/start it, and bucket renames
  preserve splunk ownership. The CLI verifies exactly that with a capability
  check (`check_capabilities`: rename perms on index `db/`+`colddb/`, who
  owns the Splunkd process) instead of an EUID check.
- **Optional root path `--as-root`** for documented edge cases only (root-
  managed systemd unit, aggressive `Restart=always`, stray root-owned files):
  `systemctl stop/start` on the service unit, runtime `Restart=` masking +
  restore, and the chown safety net.
- **chown is conditional.** Standard mode never chowns (renames keep splunk
  ownership); stray non-splunk-owned dirs are WARNed + skipped. Only the root
  path fixes them, and a failed chown never fails the migration.
- **Splunk-up safety net.** The EXIT trap tracks `SPLUNK_STOPPED`/
  `SPLUNK_STARTED`: any exit path after a stop ends with Splunk restarted
  (even on failure); the worker double-checks on failed non-dry-run jobs.

### Queue + worker bridge (Splunk app)

- `bin/bucket-roller-enqueue` (unprivileged): validates index names against an
  allowlist (charset, no `_` prefix, no system indexes), writes a job JSON to
  `<state-dir>/queue/`, prints `job_id`. ONE enqueue implementation.
- `bin/bucket-roller-worker` (unprivileged, splunk user; systemd `User=splunk`
  or cron fallback in `packaging/`): `--daemon`/`--once`; re-validates every
  job file, takes the same flock only for the queue→inprogress move, invokes
  the CLI non-interactively, files `done/`|`failed/` + `<job_id>.state.json`,
  emits HEC `job_start`/`job_step`/`job_end` (with `job_id` +
  `requested_via`). Survives `splunk stop` (separate process from splunkd).
- Custom search command `bucket_roller_queue` (`splunk-app/bin/`,
  `commands.conf` + `searchbnf.conf`) delegates to the enqueue script; the
  **Start Migration** dashboard view (SWF JS + Calaguard CSS) dispatches it.
  State dir subdirs: `queue/ inprogress/ done/ failed/`.
- Security posture: file-based on localhost only — no network listener, no
  HTTP service, no tunnel/port-forward; nothing eval'd; worker re-validates.

### Calaguard branding

- Brand kit vendored into the repo (`brand/` + `splunk-app/appserver/static/`:
  logos, ridge pattern, Archivo + JetBrains Mono fonts woff2 + OFL LICENSE,
  token CSS). `calaguard.css` + `application.css` theme the app (snow ground,
  granite ink, aubergine brand moments, ONE accent-red CTA per view, hairlines).
- CLI banner + `--help`/`--version` carry the Calaguard line and attribution;
  `--no-color`/`NO_COLOR` respected. README header/footer, LICENSE attribution
  ("Copyright 2026 Calaguard"), top-level `NOTICE`, app `[launcher]`
  (author=Calaguard, doc_url). German uses Swiss spelling.

### Bug fixes vs v1

- **`findIdxPath` leak (fixed).** In v1, `roll_hot_buckets` accumulated a
  global `findIdxPath` across indexes without resetting it, and the final
  monitor command printed whatever had leaked in (including paths of indexes
  from previous runs/invocations). v2 builds a clean per-run list
  (`RUN_INDEX_PATHS`) from the actually-selected indexes only.
- **`$buckcount` uninitialized (fixed).** v1 summed per-index counts into an
  unset variable and `count_legacy_buckets` echoed a running total per index
  (plus a duplicate final echo), corrupting the total. v2: `count_legacy_buckets`
  takes one index and returns its count; the caller sums into an initialized
  `TOTAL_LEGACY`.
- **Dead DEBUG comments removed** (v1 had commented-out `echo "DEBUG: ..."`
  lines in both listing functions).
- **Unused `shopt -s extglob` removed** (v1 enabled extglob in
  `microwave_cold` but never used an extglob pattern; the `find -regex` there
  was POSIX ERE anyway).
- **Inconsistent GUID detection standardized (behavior change).** v1 listed
  "non-clustered" indexes using an *unanchored* `grep -Eqv <uuid>` (any valid
  UUID anywhere in the name disqualified the bucket), while appending used a
  *suffix* regex (`_<guid>$`) — so listing and renaming disagreed on edge
  cases. v2 defines one shared predicate, `is_legacy_bucket`: a bucket is
  legacy iff its name matches `^(db|rb|tb)_` AND does **not** end with
  `_<uuid>` (uuid = `[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}`).
  Listing, counting, cold promotion, and renaming all use it.

### Behavior changes vs v1

- **Roll wait: blind `sleep 4` → polling `--roll-wait` (default 10s).** After
  the roll-hot-buckets POST, v2 polls until no `hot_v1_*` directories remain
  in the index's `db/` (documented non-clustered hot-bucket naming; the
  polling technique is an inference from it — labeled in code with the doc
  URL). On timeout it proceeds with a warning instead of failing.
- **Cold promotion uses the shared predicate.** v1's `microwave_cold` moved
  only `db_*` dirs via `find -regex`; v2 (`promote_cold`) moves every legacy
  `db_*`/`rb_*`/`tb_*` dir from `colddb/`. On a standalone instance `colddb`
  normally contains only `db_*`, so this is equivalent in practice.
- **Concurrency lock.** v2 takes a `flock` on `/run/lock/bucket-roller.lock`
  (fallback `/var/lock/bucket-roller.lock`) and fails fast if held. v1 had no
  locking.
- **`--yes` / config / env can skip the confirmation** (v1 always required
  typing `yes`). Interactive default flow is unchanged.
- **Exit semantics.** v2 uses `set -Eeuo pipefail` with ERR/EXIT traps:
  failures log an ERROR event, release the lock, and log a final summary.
- **Logs.** Same console + `[ts] [LEVEL] msg` file format as v1 (colors on
  console only), plus optional HEC JSON events (below) and a `run_id`
  printed at start.

### New features

- **Flags + config + env** with precedence flag > env (`BUCKET_ROLLER_*`) >
  config file (`--config`, default `/etc/bucket-roller.conf`, safe key=value
  parse, never eval'd) > default: `--dry-run`, `--index` (repeatable,
  non-interactive), `--yes`, `--exclude` (repeatable), `--splunk-home`,
  `--splunk-user`, `--splunk-group`, `--log-file`, `--lock-file`,
  `--hec-url`, `--hec-token`, `--hec-index`, `--roll-wait`, `-m/--multi`,
  `-h/--help`, `-V/--version`.
- **`--dry-run`**: prints the full plan (rolls, cold promotions, renames,
  stop/start, chown) and changes nothing — no Splunk stop, no renames, no
  `colddb` moves.
- **HEC logging**: per-event JSON POST to `<hec-url>/services/collector/event`
  with a stable event schema and `run_id` correlation; best-effort (3 retries,
  then WARN + continue); local log remains the source of truth.
- **Splunk app** (`splunk-app/`, installs as `etc/apps/bucket_roller`):
  Overview / Run History / Migration Progress / Setup dashboards and
  `bin/setup_hec.sh` (idempotent index + HEC token creation via REST,
  bash+curl only).
- **Test harness** (`tests/run-tests.sh`): fixture-based tests for the legacy
  predicate, index listing/exclusion, counting, dry-run immutability, rename
  exactness, HEC JSON validity, shellcheck gate, XML well-formedness.

### Migration notes from v1 (flag mapping)

| v1 | v2 equivalent |
|---|---|
| (hardcoded `/opt/splunk`) | `--splunk-home` / `BUCKET_ROLLER_SPLUNK_HOME` / `splunk_home=` |
| (hardcoded `/var/log/bucket_roller.log`) | `--log-file` / `BUCKET_ROLLER_LOG_FILE` / `log_file=` |
| (interactive only) | `--index NAME` (repeatable) for non-interactive runs |
| (always type `yes`) | `--yes` / `BUCKET_ROLLER_YES` / `yes=` |
| (blind `sleep 4`) | `--roll-wait SECONDS` polling (default 10) |
| (no exclusions control) | always-exclude list fixed; `--exclude NAME` adds more |
| (no preview) | `--dry-run` |

No config migration is required: v1 had no config file. If you scripted v1,
note that v1's positional `-m` argument still works as `-m/--multi`, and v1
exited non-zero on a declined confirmation (unchanged in v2).
