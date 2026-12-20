# bucket_roller — FULL AUDIT STORY (v3.0.x → v3.1.x, through 2026-12-16)

Consolidated narrative of every decision, defect, probe, fix, verification, deploy and
click-test. Working log: /tmp/opencode/v310-build/13-rehearsal-findings.md (section-per-event).
This document is the story; that one is the raw trail.

## 0. Mission and hard constraints
- Product: `bucket_roller`, Splunk 9.4.x bucket-migration app (roll hot buckets, promote cold,
  rename legacy dirs with instance GUID so the indexer cluster adopts/replicates them).
- Customer (bnw777p): install position = **legacy indexer only**; **zero credentials** for
  self-proof; **cannot run CLI remotely** from indexer to CM. Every proof must come from the
  app's own read-back machinery writing to indexes `bucket_roller` + `bucket_roller_snapshot`.
- Proof promise: every migrated bucket = event-count match (pre-rename == post-replication)
  AND placement proof (member node: cluster acknowledgment + rf intent; measured replica counts
  are master-side only — honest gap, see §8.6).
- Locked spec: /tmp/opencode/v310-SPEC.md (§7 line 218: "spool ends empty or honestly pending").

## 1. Lab topology and standing policies (user orders, all PERMANENT)
- CM `172.20.20.91` = bundle distribution only, serves NO UI. p1 `172.20.20.92` = THE test
  node, UI http://172.20.20.92:8000 (admin / lab pw in /tmp/.brlabpw on mgmt). p2
  `172.20.20.93` = replication witness only. akasplunk `.90` not a test node.
- ONLY test on p1, ONLY with the UI (browser). CLI-over-SSH = evidence gathering, never a
  substitute for UI testing.
- Ship-immediately: one commit per feature; ship as soon as targeted checks pass.
- Version numbering: single source of truth; bump per shipped change; running version visible
  in UI + health endpoint. Fix rounds on an unreleased version = no bump.
- Git: commit only; user runs `/push-all`. No tunnels/public exposure without per-task approval.
- Command hand-off: EXACTLY ONE shell command per message to the user; wait for output.
- GPU (akallm Basalt engine, `http://10.66.67.200:8094` — LAN IP bind, NOT loopback): keep busy
  while orchestrating; gap-filler `/tmp/opencode/gpu-fill/fill-loop.sh` fires only on ≥240 s
  engine quiet; real backlog artifacts only, never junk load.
- Calaguard brand discipline for all UI/docs.

## 2. The defect chain (commits, mechanisms, tests, verification)
Pre-v3.1.0 fix batch (suite 85): d6b6a6f (F-M3LOCALID + F-DEDUPE + sed collision-walk),
41b7606 (F4 env sanitize of splunkd service-control spawns + F3 doQueue ok-check),
291a039 (orphan-marker comment + test-82 stanza regex).

v3.1.0 rounds on branch feat-v310 (all independently verified by read-only subagent verifiers
in removed worktrees, each with live falsification against the pre-fix code):
1. `efacd5f` round 1 — delivery-gap + sourcetype fixes (rehearsal 2, p1 2026-12-13).
2. `97518ac` round 2 — stanza defects C/D/E/F: valid `where isnotnull(vbucket)` x3, basename
   join keys, range-symmetric post counts, `dbinspect index=*` scope.
3. `4a48f64` round 3 — DEFECT H: keyed export branch carries `-k` (self-signed local certs).
4. `2ca2ce4` round 4 — DEFECTS J/I/K: dispatch-safe base filter (`earliest=-7d | search
   sourcetype=...` dodge x3), string-branch evals (`cluster_ack=="true"` case; no boolean-result
   eval), whitelist `| table ...` before collect (counts/placement/ack).
5. `d6c683c` M — verify read-back carries `cluster_ack/search_state/status` (UI ack rendering).
6. `c70f17b` N — confirm read-back rebuilt: balanced OR-chain, `spath` projection to unescaped
   `event_key`, exact `where ==`, dedup, head 500; flat chain builder (old per-key-open builder
   removed).
7. `1bdea27` doc-fix — test 98/99 corrections + changelog revert claims (verifier finding).
8. `a1c7954` O — drain per-row family grouping (mixed rename+verify families no longer tail
   forever) + bounded `CONFIRM_RETRIES` with doubling delay; dual-spacing keyless diagnostics.
   Tests 101–105; suite 105; verifier ALL PASS incl. falsification (`100 passed, 5 failed`).
9. `f1d8f7c` O-3 decision — keyless legacy spool rows (pre-v3.1.0 upgrades) = option (c)
   DOCUMENT AS KNOWN LIMITATION (user's answer); test 104 pins semantics; CHANGELOG bullet.
   Lab's 2 dev-era keyless rows quarantined OUT of the spool dir operationally
   (`/opt/splunk/var/lib/bucket_roller/quarantine/oneshot-keyless-20261215-154938.txt`).
10. `08d2ebb` P — confirm read-back window DERIVED FROM RECORD AGE. Root cause (Probe M A/B):
    spaced-JSON oneshot records land at their own old `"time"` field, compact at ingestion time;
    hardcoded `earliest=-24h` could therefore never see old landings = permanent tail. Fix:
    `confirm_earliest_token` from oldest record age (+1 h margin, no cap, skew-safe), fresh rows
    keep `-24h` exactly; SPL varies ONLY in the earliest token; `PENDING_TIMES` parallel array;
    save/restore of the token on every exit path. Tests 106–108; suite 108; verifier 8/8
    (empirical window math, boundary -86400s→-25h, SPL byte-identity, falsification
    `105 passed, 3 failed` pre-fix). Nits accepted: garbage-epoch widening is per-design no-cap;
    fractional-time truncation unreachable; adversarial regex non-exploitable.
11. `55539bc` Q — status role probe never authenticated: `br_api._node_role()` spawned the guard
    probe without the operator session key → unauth master/buckets+peer/buckets 401x2 → designed
    fail-safe `unknown` despite authenticated operator. Fix: thread `self.sessionKey` into probe
    env as `BR_ROLE_SESSION_KEY` (env-only; no-key path byte-identical). Tests 109–110; suite
    110; verifier verdict SHIP (7/7; F4 scrutiny: transient probe env is acceptable residual,
    NOT a reintroduction; minor pre-existing finding: index transport passed `--session-key` in
    ARGV, ps-visible → became v3.1.1 commit 1).

v3.1.1 (published; suite 117; verifier 8/8 zero findings):
- `118e197` — argv hygiene: index-transport session key via `BUCKET_ROLLER_AUTH` env
  (`queue_env()`), explicit flag still wins for direct callers, worker spawn strips credential
  env (`env -u BUCKET_ROLLER_AUTH -u BR_SESSION_KEY -u SESSION_KEY`), worker re-threads per-job
  key. Tests 111–113.
- `7f8452e` — cosmetics #1–#4 + bump: run_start carries conditional `; test_mode=1` token →
  history TEST chip (old rows render legacy labels unchanged); classic views render `"app"` in
  INDEX only for null/empty (never fabricate); honest terminal lifecycle states on ALL exit
  paths (`complete` for test-mode/cleanup; trap-emitted `aborted` on early exit; silent where
  nothing announced; no double-terminal; ⏹ marker instead of "awaits"). Tests 114–117.
  Releases trees regenerated (lockstep byte-identical sweep).

v3.1.2 (IN FLIGHT at time of writing, user order "fix both"):
- commit 1 — member caveat for test-mode stop window: migration.js + start_migration.xml said
  "Splunk is NOT stopped"; FALSE on cluster members (bin:4369/:4575 document brief M3 fixture
  stop-window; live E2E proved the restart). Wording fixed on every live surface incl. releases.
- commit 2 — node_role fallback: header-auth REST contexts get falsy `self.sessionKey` from
  splunkd dispatch (empirically proven) → status showed `unknown` for authenticated API clients;
  fallback to the node's cached local CLI session (same identity the CLI autoloads), operator key
  keeps precedence, env-only, honest unknown when nothing exists. + version bump 3.1.2.

## 3. Probe log (the two probes that closed the tail mystery)
- Probe L (log-30, Dec 15 15:52 UTC): the 9 snapshot verify keys had ZERO exact-key matches under
  their own families (-24h) and zero run-id rows across all families, while the drain's own
  compact run_end landed fresh → ingest-lag theory DEAD; oneshot channel + auth healthy.
- Probe M (log-31, 15:54–15:55): A/B controlled POST (same object, spacing only): SPACED JSON
  lands `_time` = record's own old time (Dec-13); COMPACT lands at ingestion time. -30d search
  proves the run's verify rows ARE in the index at Dec-13 → P root cause confirmed; customer
  impact: ANY spool record older than the confirm window hits the permanent tail.
- Also explained lab noise: `:snapshot` 45 mis-filed copies + 9 `sourcetype={` rows (pre-F-SOURCETYPE
  era) — accepted, age out.

## 4. Deploys and drain passes (p1)
- v310h deploy+drain (logs 24–25): spool 252 → 12; honest keeps; partial confirmation.
- v310i deploy+drain (log 29, 15:48–15:50): quarantine of keyless rows; delivered=5 kept=9
  (snapshot family unconfirmed = P symptom); restart guard added to deploy pattern.
- v310j deploy + PASS-2 drain (log 32, 16:38–16:39): FIRST CLEAN DRAIN EVER — delivered=14,
  kept=0 (audit=0 snapshot=0); the 9 Dec-13 rows confirmed under P's age-derived window;
  spool ended at EXACTLY 1 line (the run's own run_end = honest pending, spec §7).
  Spool journey: 252 → 12 → 10 → 1.
- proof-check GREEN (log 33, 16:20): match ×3 + pending ×3, cluster_ack=true ×3, clean
  sourcetypes, 4 crons healthy. P5 rows:0 = known */10-vs-15m-window timing artifact (NOTE).
- v311 deploy (log 34, ~17:45): markers rounds 1–9 + C1 + C2; restart ~3 s; version visible:
  served version.js + status endpoint both 3.1.1; spool survived at 1.
- E2E test-mode run (Dec 15 19:08–19:15 node UTC): queued from UI; stepper flowed
  queued→running→restarting with honest RESTARTING + DEGRADED-NO-MOCK banner; completed in 54 s
  emitting `lifecycle state=complete`; records spool honestly (stop-window restart killed the
  session); documented `--drain-spool` remedy after `splunk login`: delivered=28 kept=1 own tail;
  history then showed the run as "TEST OK rehearsal — synthetic only".
- Overnight health (Dec 16 ~07:3x UTC): proof-check fresh — cluster_ack ticks at 07:30, clean
  sourcetypes, counts flowing.

## 5. Test progression and verification rhythm
85 → 105 (O) → 108 (P) → 110 (Q) → 117 (v3.1.1). Every round: implementer subagent commits →
read-only verifier subagent in a removed worktree → live falsification (revert product hunk,
expect exactly the new tests to fail) → findings delegated back if any. Verifiers: O (6/6),
P (8/8), Q (SHIP 7/7), v3.1.1 (8/8). Falsification receipts: O `100/5`, P `105/3`, Q `108/2`,
v3.1.1 C1 `0/3` + C2 `0/4`.

## 6. Click-testing (UI-only, p1)
- Screens 01–18: Dec 13 rehearsal (test-mode + REAL runs, queues, history).
- Screens 19–23 (v310j, 17:40): all seven screens on v3.1.0-era build; Proofs CLUSTER-ACKED
  chips + match·Δ0 + record links; Setup version row; honest pending.
- Screens 24–34 (v311): cache gotcha bit once (stale assets rendered v3.1.0) → CDP
  Network.clearBrowserCache + fresh goto (documented p1 remedy); all screens v3.1.1; live E2E
  above; classic views EVENT_INDEX `app` on app-level rows, real index on fixture rows; old
  history rows unchanged (backward compat).
- Findings from click-through: member stop-window text (fixed in v3.1.2); node_role header-auth
  nuance (fixed in v3.1.2); GPU-draft runbook's stop-window sentence was CORRECT (my earlier
  flag retracted; adoption list corrected).

## 7. User decision register (chronological)
- O-3 keyless legacy rows: option (c) DOCUMENT AS KNOWN LIMITATION.
- CM placement mode: census (option B) via master/buckets — DEFERRED post-gate (customer installs
  indexer-only; CM install not part of delivery).
- GPU 100% utilization order (2026-12-15): never make the user repeat it.
- Ship-immediately + one-command hand-off + versioning rules: permanent orders.
- v3.1.0 published via user `/push-all` (feat-v310 8 commits; main 31 commits incl. local FF).
- "Go" → v3.1.1 round (cosmetics + argv hygiene). Published (2 commits).
- "fix both" → v3.1.2 round (member text + node_role fallback). In flight at time of writing.
- This document: "I NEED THE FULL AUDIT STORY".

## 8. Incidents, gotchas, accepted noise
- p1 Chromium caches webapp assets across splunkd restarts → always CDP cache clear + hard
  reload after deploy (bit us twice; now in the runbook of practice).
- splunkd restart kills web sessions AND cached CLI token → browser re-login + `splunk login`
  on p1 after every restart/deploy.
- KV store broken on p1 (lab hygiene only, not product).
- splunkd.log TLS "unknown CA" client alerts during drains = benign keyed-channel fallback.
- Lab index noise: 45 `:snapshot` mis-filed copies + 9 `sourcetype={` rows (age out); 10 failed
  runs in history = dev-era noise, documented.
- Steady-state spool: every run spools its OWN run_end after computing the tally → pending=1
  after any run, never absolute 0 (spec §7 compliant; claim reframed accordingly).
- safelight repo push FAILED on this box = read-only credential (unrelated to bucket_roller;
  user-side: Mac or gh auth login).
- Member-node proof gap: measured per-indexer replica counts are master-side only; member shows
  ack + rf + honest note. Measured ≥2 exists via CM census install (deferred) or one-off
  operator-side check (spends zero-credential stance; lab did it via p2 witness CLI).

## 9. Open at time of writing
- v3.1.2 round: fixer running → verifier → deploy v312 → header-auth probe should flip
  node_role to member → click-check the new wording → publish gate (user /push-all).
- Customer package adoption pass on GPU-filler drafts: strike invented Setup spool counter,
  keep the (correct) stop-window sentence, test-count sweep, evidence rows 32–34, version sweep
  to 3.1.2; then customer install scheduling for bnw777p.
- CM census: deferred post-gate by decision.

## 9a. Addendum (Dec 16, post-audit-story): the mismatch verdict
Requirement-2 audit pull surfaced `verify_verdict` rows flipping `match → mismatch` (pre=2 post=3 delta=1) on the three renamed br_fixtures buckets. READ-ONLY investigator verdict: **DEFECT — false positives from range-sum measurement misattribution**, not real data change.
- Mechanism: PRE = registration-time range SUM (bucket-roller:3650-3695, br_eventcount.py:549-550); POST = range SUM via `eventstats sum(own_count) by index,startEpoch,endEpoch` (savedsearches.conf:158, br_verify.py:254-257). Test-mode M3 fixture seeding creates synthetic dirs SHARING registered ranges → every test run adds +1/range on untouched buckets.
- Truth: renamed dirs each eventCount=1, untouched since Dec 13 13:20 rename (ctime-verified). Flip began Dec 15 19:15 (first E2E test run), NOT overnight; second fixture batch Dec 16 08:03 (post=4 delta=2, likely the owner's own UI test run). br_fixtures events physically present but unsearchable (no cols) — delta is pure dbinspect state.
- Ruled out: basename prefix join (exact vbucket equality), hot-bucket inclusion, window drift.
- Secondary findings: (a) `| collect` renames `index`→`orig_index` on metadata collision; (b) audit-index visibility oddity — 1552 `bucket_roller:cli` events tsidx-only/cols-less, tstats-visible but plain-search-invisible (CLI sees 40). Determination task assigned with the fix.
- Fix dispatched (worktree `fix/verify-per-dir-symmetry`, rides v3.1.2): per-dir verdict symmetry (exact-basename pre/post), legacy co-range rows get honest in-code corrective note on next cycle (no fabrication), test pins fixture-pollution guard.
- Also dispatched same day: owner orders logged — background scene REMOVED entirely (speed; commit 3 of v3.1.2 round), volume `0.0 GB` units bug identified (overview.js:173 `D.gb()` one-decimal GB-only; auto-scale fix queued), history EVENTS `UNAVAILABLE` = honest no-backfill gap (v3.2.0 backfill join), CM census un-deferred for measured ≥2 (requirement 3), headless census install = bundle copy + restart on CM, no UI ever.

## 9b. Addendum (Dec 16, ~09:30 UTC): per-dir symmetry fix SHIPPED + proven on p1
The false-mismatch defect (§9a) is fixed, merged, deployed, and live-proven.
- **Fix**: branch `fix/verify-per-dir-symmetry` (d639157 per-dir symmetry + 79645e3 rec_index read-back), rebased onto afac0e3, union-merged with the concurrent scene-removal round (run-tests.sh + CHANGELOG conflicts resolved by union: test 123 + tests 130-135 coexist). Main tip **79645e3**, suite **129/0**, version stays 3.1.2 (rides the unreleased train, no bump — correct).
- **Verifier**: SHIP, zero findings. Falsification exact (stanza revert → 74/94/131; br_verify revert → 74/131/132/133); mirror lockstep 10/10 cmp; legacy-honesty branch confirmed (`pending` + delta `None`, never fabricated).
- **Mechanism fixed**: POST is now per-dir (`stats max(db_count) by index, vbucket` — the co-range `eventstats sum` is gone from the verdict path); PRE captures `per_dir` joined on the EXACT old basename (`pre_scope=per_dir`); legacy co-range rows (no marker) render honest `pending` + SUPERSEDED-SCOPE note. Secondary (a) `collect` index→orig_index fixed via `rec_index`; secondary (b) audit-visibility scare = probe artifact (bare leading `search` keyword = full-text filter), not a defect.
- **Deployed to p1** (deploy-p1-v312b.sh, tarball 79645e3): all per-dir markers passed, version 3.1.2 on every surface, scene 404, status endpoint healthy (deploy-time parse fail was transient post-restart), spool drained (delivered=7 kept=0, tail=1).
- **Live proof (09:30 cycle + `bucket-roller --verify`)**: every renamed bucket now shows **post=1** (its own true count, was the inflated co-range 4); all nine legacy rows → **pending + SUPERSEDED-SCOPE** (33 corrective notes landed); the false match/mismatch are GONE from the latest per-bucket verdict (the match=6/mismatch=3 still in a 10-min window are stale pre-fix 09:25 rows, which age out). delta=-1/-3 is a scope artifact (legacy co-range pre vs per-dir post) — verdict correctly refuses to judge rather than fabricate.
- **Honest end-state**: the nine lab fixtures are legacy-scope pending because their per-dir PRE was never persisted (registered before the fix; old PRE files pruned, range-sums only — not re-derivable, no number invented). NEW migration runs register `pre_scope=per_dir` → true 1-vs-1 match. A real customer migration registers per-dir from the first run, so it never sees the legacy-scope state. To show a clean per-dir match live, a fresh migration cycle re-registers baselines.

## 9c. Addendum (Dec 16, ~11:30 UTC): v3.1.3 SHIPPED — ship-first split, deployed on p1
The three owner-requested fixes shipped separately from the census round (ship-first split, ETA compressed after owner "SIX HOURS??").
- **Commits**: `ccca99c` (round B: history event backfill join `_run_verify_summary` + `run_verify` payload; `D.vol()` auto-scaling across overview/migration/progress — the "always 0.0 GB" lie gone; legacy-scope delta suppression `pending · n/a · legacy scope` in proofs) + `d9b4e37` (version sweep 3.1.2→3.1.3 all surfaces incl. 14 ?v= busters ×3 trees + view nav pills, CHANGELOG `## v3.1.3`). Tests 136-149, suite **143/0** post-bump, falsification receipts clean (A-E), lockstep 3/3 trees.
- **Worktree collision incident**: a steering follow-up resumed the wrong child session, which woke in `/tmp/opencode/v320-roundB-wt` mid-implementation by the real agent and reported a concurrent-writer conflict (correctly HOLDing). Resolution: real agent landed `ccca99c` (143/0), reporter's comment-only v3.1.3 retags were absorbed harmlessly, bump dispatched to the same session as sole writer once quiescent. No commits lost, no push by either.
- **Merged + deployed**: FF main 79645e3→d9b4e37; deploy-p1-v313.sh all markers green, version 3.1.3 on every surface (REST/version.js/status endpoint), role overlay carried, drain delivered=5 kept=0 tail=1.
- **DL mirror incident + manual push**: shouldipanic.ch/dl was stale at 3.1.1/7f8452e because akaDMZ→GitHub egress timed out repeatedly (dl-sync logs). Owner ordered manual push: built codeload-format zip from the pushed commit locally, ran the tool's own `sync_once` on akaDMZ with injected fetch → both zips v3.1.2/79645e3 staged, public download hash-verified from mgmt.akai (65a998bb… matches page+meta). v3.1.3 reaches the DL on the next owner push (loop or same manual path).
- **Customer download status**: https://shouldipanic.ch/dl/ serves classic + webapp flavors; v3.1.2 at time of writing, v3.1.3 after push+sync.

## 9d. Addendum (Dec 16, ~14:30 UTC): v3.2.0 shipped + CM census LIVE — requirement-3 first measured proof; clicktest catches note-precedence bug (v3.2.1 in flight)
- **v3.2.0 train out the door**: main `151e431` (census `5f3e558` + merge `40ce74a` + seam-decision `3c4c0fe` + bump `4e27878` + stanza-note fix `151e431`), suite 153/0 at both stages, owner pushed (5 commits). DL mirror re-pushed manually the moment of push (owner order, now permanent in AGENTS.md): classic `345f3dba…` + webapp `bbdd2858…`, both v3.2.0/151e431; public download hash from mgmt.akai == staged hash; page shows v3.2.0 ×2.
- **p1 deployed** (`deploy-p1-v320.sh`): all markers green (census stanza/seam/guard + owner-decision wording + no-stale-phrase + round-B + per-dir + legacy), version 3.2.0 on every surface, role overlay keeps census DISABLED on member, drain clean, spool intact.
- **Clicktest** (new permanent policy: NO SHIPPING OF NEW FEATURES WITHOUT CLICKTEST — codified same day after owner order): evidence 35-overview / 36-history / 37-proofs (rehearsal-evidence/). Overview confirms v3.2.0 + the `D.vol()` units fix visually (823.0 KB / 1.1 MB / 117.3 KB — "always 0.0 GB" gone). **Two findings**: Proofs legacy rows render plain `pending` with raw Δ-3/Δ-1 (the v3.1.3 "pending · n/a · legacy scope" pill never appears), and History renders "N not yet measured" instead of "N legacy scope".
- **Root cause — product bug, index-vs-payload proven**: `br_api.py _join_verify` merges row notes placement-first (`pl.note or ct.note or vd.note`); on member nodes the ack-mode placement note ("cluster master acknowledged bucket; per-indexer replica count is only measurable on the master node…") ALWAYS masks the verdict leg's SUPERSEDED-SCOPE note. Index truth on p1: `verify_verdict` rows DO carry the SUPERSEDED note (counts stanza ran 14:10 UTC; 9 legacy rows + 1 "baseline NEVER fabricated"); the merged API payload carries only ack notes → `proofs.js isLegacyScope()` can never fire and `_run_verify_summary` counts legacy_pending=0 / not_measured=6+3+3. All 12 rows are pre-v3.1.2 registrations (the 08:07 REAL run predates the 08:57 v3.1.2 deploy on p1). Consequence: the §9b "pending + SUPERSEDED-SCOPE" end-state held IN THE INDEX but was unreachable through the merged UI payload on member nodes since the ack leg landed — a design-intent gap no probe had caught (the v3.1.3 pills item went to the owner's test list un-clicked).
- **Fix SHIPPED as v3.2.1 (`f6c599a` fix+test 160, `bde6a9d` bump; suite 154/0; lockstep via the test-146 byte-identical pin caught the first unsynced run)**: note precedence verdict-first (`vd → ct → pl`; match rows keep falling through to the ack context via empty-note falsy). No existing pin asserted the old order; consumers checked (proofs.js pill, `_run_verify_summary`, record.js notes). **Deployed p1** (`deploy-p1-v321.sh`: all markers green incl. the new precedence guard; version 3.2.1 every surface; census stays DISABLED on member; drain delivered=5 kept=0 after the known session-refresh retry; mid-deploy chrome CDP crash recovered — headless shell relaunched on :9222). **CLICKTEST PASSED (evidence 38-proofs-v321-pills / 39-history-v321-backfill)**: Proofs renders **9× "pending · n/a · legacy scope" pills + 3 honest plain pendings** (the baseline-NEVER-fabricated rows), 0 mismatch; History REAL runs render **"count unavailable · 6 legacy scope"** (was "6 not yet measured"), zero "not yet measured" strings in view, TEST rows "(not recorded)" by design; console 0 errors / 0 warnings; header v3.2.1.
- **CM .91 headless census install — LIVE, requirement 3 MEASURED**:
  - Install path: headless copy (no UI, ever) → splunkd restart → CLI run #1 role probe inconclusive (fail-safe, overlay untouched) → login + CLI run #2 → `node role=master; wrote role-managed block (census disabled=0)`. First manual dispatch failed "cannot be executed because it is disabled" — the overlay was written AFTER splunkd start, so the loaded config still said disabled; restart activated it (loaded state verified: `disabled: False | is_scheduled: True`).
  - Census produced 0 rows twice with job DONE. Root causes: **(1)** neither `bucket_roller` nor `bucket_roller_snapshot` existed on the CM (the app ships no index definitions — docs: operator-created; `brsetup -action create_indexes` failed HTTP 401 because its "splunk user needs no auth for local management REST" trust, verified on 9.2, does NOT hold on CM 9.4.16) → created both via REST with admin auth (HTTP 201 ×2). CM-LOCAL (repFactor=0) is exactly right per the owner decision ("everything needs to be inside of indexes. no hec" — census rows land CM-local; requirement-3 proof read by searching the CM at audit time); the app wrapper's own cluster warning documents the manager-POST semantics. **(2)** Benign distribution noise: the CM carries p1/p2 as distributed SEARCH peers (REST `/services/search/distributed/peers` → 172.20.20.92/.93), so the stanza's `rest /services/cluster/master/buckets` also executes ON the peers, which answer 503 ("cluster manager is not enabled" — peers never serve the master endpoint). The CM's own local execution still contributes: discriminator ad-hoc `| rest … | stats count` = **298** rows despite the peer 503s.
  - **First measured proof (CM-local `bucket_roller_snapshot`, sourcetype `bucket_roller:census_placement`)**: 298 master-view rows → scope rule excludes 223 internal (`_internal` 110, `_audit` 105, `_telemetry` 8) → **75 census rows; peers_total histogram {2: 75} — EVERY non-internal bucket measured on exactly 2 indexers; ok=true ×75; status Searchable/Complete**. By rec_index: bucket_roller 39, bucket_roller_snapshot 22, br_fixtures 12, main 2. Rows carry rec_index + guid + verbatim master-view title in bucket_new (the `collect` index-metadata collision workaround holds). **Requirement 3 is now proven in the logs**, searchable on the CM at audit time per the owner decision.
  - Gaps/notes: **(a)** exclusion tally — `br_census.py census_rows` returns an honest `skipped {internal, out_of_scope, unparsable}` count ("never silently dropped"), but the SPL stanza that actually runs filters internally and emits NO tally → follow-up feature (next train; stanza + reference-impl parity + tests), not folded into the v3.2.1 bugfix (run-tests.sh tail conflict risk). **(b)** peer 503 ERROR messages appear in every census job log (noise, documented; CM-local rows unaffected). **(c)** `bucket_roller`/`bucket_roller_snapshot` on the CM are operator-created defaults — retention is operator policy (docs §1).
- Owner orders codified in AGENTS.md this session: DL re-push is automatic on every splunk-bucket-roller push; push-all replies = compact list only; NO SHIPPING OF NEW FEATURES WITHOUT CLICKTEST (browser proof on p1, agent's job, not the owner's).
- Open after this addendum: owner push of v3.2.1 (`bde6a9d`) → auto DL re-push (permanent rule); census exclusion-tally feature in flight (v3.2.2, worktree `fix/v322-exclusion-tally`); customer-window scheduling (bnw777p) + GPU-draft adoption pass.

## 9e. Addendum (Dec 16, ~16:15 UTC): v3.2.2 census exclusion tally SHIPPED — verifier caught a fabrication, live CM proof caught a timestamp defect, both fixed before merge
- **Feature**: the CM census stanza silently filtered 223/298 internal-index buckets with no record (`br_census.py census_rows` computes an honest `skipped` tally; the stanza never emitted it). v3.2.2 makes every exclusion visible: one `census_summary` event per run carrying total_master_rows + the reference impl's same three skip buckets + emitted/ok split.
- **Verification rhythm earned its keep — FAIL #1 (fabricated zeros)**: the first implementation (`550ef8c`) emitted the tally via an `append [ makeresults | eval <counts>=0 ... ]` subsearch — a subsearch is a DISTINCT job and cannot see parent-stream eventstats values, so every summary event would have carried literal zeros while its note claimed derived counts. Read-only verifier caught it pre-merge (test 161 was string-presence-only = false assurance). **Fix `0b8b9b1`**: `collect` is non-transforming — events pass through — so ONE pipeline now does eventstats(all 7 counts over the full classified stream) → where in_scope → row table CARRYING the tally fields → collect placement → `stats max()` over the same stream → collect summary. One `rest`, no zeros, no second endpoint read. Live-proved on p1 before committing (collect pass-through s=3 + end-to-end stanza-shape probe with exact tallies; note: `collect append=t` is FATAL on 9.4.16 — plain collect is what ships). Test 161 strengthened to pin DERIVATION (zeros-init regex ban + makeresults/append ban) and self-falsified. Re-check verdict SHIP + one wording finding → `839b163` qualified "ONE summary event per run" (all-excluded edge emits none — honest empty census). FF-merged.
- **FAIL #2 (caught by live CM proof, not the suite)**: first CM deploy's tally numbers were REAL (305 = 77 emitted + 228 internal + 0 + 0; ok_true 77/77) but `_time` was stamped **window-start (−15 min)** — `_raw` metadata proved it (`search_now`=15:50:00 cron, `info_min_time`=now−900 s, `_time`=`info_min_time`; the manual dispatch's event = its epoch 15:48:44 − 900 s exactly). Mechanism: `eval _time=now()` sat BEFORE the summary `table`, whose field list omits `_time` → dropped → collect falls back to window-earliest. The placement branch in the same stanza proves the fix (table → eval _time=now() → collect; rows stamp at dispatch epochs to the second). **Fix `03bdaf2`**: mirror the placement order + test 161 ordering pin (`i_sum_table < i_sum_time < i_sum_collect`), self-falsified. FF-merged; worktrees/branches cleaned.
- **Live re-verification (CM redeploy)**: new summary event `_time` = **16:07:50 UTC = the dispatch epoch exactly**; counts still real and stable across runs (305/228/77 twice); cumulative placement proof **1070/1070 rows on ≥2 indexers** (ticks since 14:17 all ok=true); pre-fix summary events remain in the index as honest history.
- **p1 (v3.2.2)**: deploy markers all green (tally + v3.2.1 precedence + census + round-B + per-dir + legacy + anti-zeros guards), version 3.2.2 every surface, census DISABLED on member (role overlay), drain delivered=5 kept=0 first pass. **Smoke** (v3.2.2 changes no screens — CM-side backend stanza; the applicable gate): UI loads at v3.2.2, console 0 errors/0 warnings.
- **CM hygiene**: spool cleaned after login (kept=16→0, delivered read-back confirmed); role probe now resolves master on a cached session (fail-safe overlay carry covered the inconclusive run — deploy script should `splunk login` before the CLI run next time).
- **Environment note**: the headless-shell CDP chrome died twice with the opencode server restarts (ECONNREFUSED :9222); recovery = relaunch chrome-headless-shell on :9222 with the persistent profile. Clicktest evidence 38/39 unaffected.
- **Unpushed at time of writing**: main `03bdaf2` (7 commits over origin `151e431`: v3.2.1 fix+bump, v3.2.2 feature+bump+2 fixes+wording). Owner push → DL mirror re-push fires automatically (permanent rule), then customer-window scheduling (bnw777p) + GPU-draft adoption pass.

## 10. Evidence inventory
- Logs: /tmp/opencode/v310-build/{24..34}-*.log (deploys, drains, probes, proof-checks).
- Screenshots: /home/code/projects/general/rehearsal-evidence/01–37*.png (35-overview / 36-history / 37-proofs = the v3.2.0 clicktest that caught the note-precedence bug).
- Findings working log: /tmp/opencode/v310-build/13-rehearsal-findings.md.
- Deploy scripts: /tmp/opencode/lab-reconfig/deploy-p1-v310{h,i,j}.sh, deploy-p1-v31{1,2b,3}.sh, deploy-p1-v32{0,1,2}.sh, deploy-cm-v32{0,2}.sh, cm-census-proof.sh, cm-census-diag.sh, cm-index-census2.sh (index creation + discriminator + census re-run), cm-census-breakdown.sh (298→75 scope split), cm-summary-time-probe.sh + cm-summary-provenance.sh (_time defect: _raw search_now/info_min evidence), p1-verify-legs-diag.sh (note-precedence evidence).
- Drain proofs: /tmp/opencode/lab-reconfig/v310j-drain-pass2.sh; proof-check.sh.
- Repo: /home/code/projects/splunk-bucket-roller (main; v3.1.2 commits land here).
- GPU drafts: /tmp/opencode/gpu-fill/out/task-{a,b,c}*.md (reviewed; adoption fixes pending).