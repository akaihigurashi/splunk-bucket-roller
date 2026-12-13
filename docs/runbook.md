# Operator runbook — install, unblock, run, verify

Consolidated procedures for **v3.0.6**. Cross-references:
[index-schema.md](index-schema.md) (what the indexes store) ·
[cluster-durability.md](cluster-durability.md) (what survives deployment) ·
[app.md](app.md) (views, queue bridge) · [architecture.md](architecture.md)
(internals, failure modes) · README (flags, privileges, safety).

---

## 1. Install on an indexer cluster

**The app belongs on the PEERS, not (only) the manager.** The migration
renames **local** bucket directories under `var/lib/splunk/<index>/db/`. The
cluster manager has no local buckets to migrate; installing only under the
manager's `etc/apps/` distributes nothing and migrates nothing.

Pick ONE deployment path per cluster:

### Path A — per-peer direct install

On **every peer that holds legacy buckets**:

```bash
# 1. REMOVE old copies first — a dual copy shadows the new one:
rm -rf "$SPLUNK_HOME/etc/apps/bucket_roller"
#    also remove peer-app copies under the cluster peer-app dirs
#    (e.g. $SPLUNK_HOME/etc/apps/…-bundle/… app copies pushed earlier)

# 2. Install the fresh app (unzip the variant zip or copy the folder):
cp -r bucket_roller "$SPLUNK_HOME/etc/apps/"
chown -R splunk:splunk "$SPLUNK_HOME/etc/apps/bucket_roller"

# 3. RESTART that peer's splunkd — statics/views load at startup:
su - splunk -c "$SPLUNK_HOME/bin/splunk restart"
```

### Path B — manager app + cluster bundle

```bash
# on the manager: install under manager-apps/, then
splunk apply cluster-bundle
```

Peers pick the app up and restart. **Remove any direct per-peer copies
FIRST** — a peer holding both a bundled and a direct copy can load the stale
one. Remember the bundle path overwrites app-local runtime files on every
push: back up `conf/ log/ state/` first and read
[cluster-durability.md](cluster-durability.md) before you apply.

### Then, once per cluster

1. **Create both indexes cluster-wide** (`bucket_roller`,
   `bucket_roller_snapshot`) through your cluster process so the definition
   reaches all peers. From the app on a single instance: Setup view →
   *Create … indexes*, or `| brsetup -action create_indexes` (idempotent;
   acts on the instance it runs on). Set retention per your policy — the app
   ships no retention guess.
2. Optional: local HEC input for remote forwarding (`| brsetup -action
   create_hec`) — NOT required; default ingestion is on-instance
   `splunk add oneshot`, zero configuration.
3. Run the migration **per peer that holds legacy buckets** (§5). One
   instance at a time; the lock only guards a single host.

---

## 2. Pre-run safety (every run)

- **Backup / VM snapshot first.** Renames are `mv` on live index data; no undo.
- **`--dry-run` first** (or the Start Migration view's dry-run default): prints
  the full plan, changes nothing, never stops Splunk.
- The run **stops Splunk** during the rename phase; indexing/search on that
  instance are unavailable for the window. A failed run always ends with
  Splunk restarted (EXIT trap + worker double-check).
- Internal/system indexes are always excluded.

---

## 3. Cluster guard & force-past-guard

REAL runs (dry-run off, not test mode) are refused unless the instance is
detected `clustered`; `standalone` and `unknown` fail safe. Detection is
evidence-rich (REST probe with auth-wall classification, `server.conf`
`[clustering]` scan, btool signal — key NAMES only, never values).

**See the full evidence chain:**

```spl
| brsetup -action cluster_check
```

**Operator bypass when detection is wrong or auth-walled (`unknown`):**

| Path | Bypass | Notes |
|---|---|---|
| CLI | `--force` | Flag-only (no env/config path on purpose); works against ANY verdict |
| Queue / API / UI | `force=true` (Start Migration checkbox + confirm; `brqueue`/enqueue `--force`) | Recorded in the job spec; worker invokes the CLI with `--force` |
| CLI, standalone verdicts only | `--i-know-standalone` | Older escape hatch; logged loudly |

Every bypass is **audited loudly** (`cluster_force` WARN with the verdict and
the operator decision) — never a silent override. On clustered peers the
verdict is normally `clustered` and REAL runs are allowed by default; you
should not need force there.

---

## 4. Service-user auto-detect & the enterprise auth wall

### 4a. Service identity (rcas & friends)

Since v3.0.4 the Splunk service identity is **auto-detected from the running
`splunkd` process owner** (`br_splunkd_owner`) when no flag/env/config pins it.
Corporate deployments where the service user is not literally `splunk`
(e.g. `rcas`) work without configuration; the detected identity + its source
are logged at INFO. Fallback to `splunk` only when no splunkd is found.
Overrides: `--splunk-user` / `--splunk-group`, env, config.

Check what the tool will see:

```bash
ps -o user= -p "$(pgrep -f Splunkd | head -1)"
```

### 4b. Roll-hot-buckets fallback chain (enterprise auth wall)

On enterprise instances, unauthenticated local management REST and
`splunk _internal call` demand auth. The roll step tries, in order:

1. **Unauthenticated local REST** POST `https://127.0.0.1:8089`
   (override: `BUCKET_ROLLER_MGMT_REST_BASE`) — works where local unauth is
   allowed (e.g. the Free lab).
2. **Operator session key** — `--auth KEY` / `BUCKET_ROLLER_AUTH`. The **app
   queue path threads the operator's session automatically** (view → job →
   worker → CLI env); the key is never stored or logged, and the worker blanks
   it at terminal job moves.
3. **`splunk _internal call`** as the service user — rides the service user's
   saved CLI session (see 4c).

A failure names the command + auth reason and aborts cleanly — **nothing is
renamed**.

### 4c. `splunk login` — immediate unblock (no restart, no reconfig)

When step 3 is refused because the service user has no CLI session, log in
**once, as the service user, on that instance**:

```bash
su - rcas -c "$SPLUNK_HOME/bin/splunk login"     # or splunk / your service user
# prompts for a Splunk username + password (an account with admin rights)
```

- Live-verified (9.2.1 lab, `splunk help login`, 2026-12-11): *"Login stores
  authentication information in the .splunk subdirectory of SPLUNK_OS_USER's
  home directory (so, on UNIX, ~/.splunk/)"*. Subsequent CLI management calls
  (`splunk _internal call …`) ride that saved session — the documented purpose
  of `splunk login` (CLI admin commands reference:
  <https://docs.splunk.com/Documentation/Splunk/latest/Admin/CLIadmincommands>).
- **Immediate:** no splunkd restart, no app reinstall, no config edit. Re-run
  the migration (or let the worker drain) right after login.
- Run it as the **same OS user the tool runs as** — the session store is
  per-home (`~/.splunk/`), so a login as your personal account does not help
  the service user. Sessions expire; repeat when the auth wall returns.
- Alternative without an interactive login: thread a session key explicitly
  (`--auth KEY`), or use the app path which threads it for you.

### 4d. Authenticated delivery (audit events)

Default delivery is on-instance `splunk add oneshot` as the service user. On
an auth-walled enterprise instance that can be refused too (401/403): the
event is **spooled** (`state/spool/oneshot.ndjson`), a WARN names the auth
wall, and the local log stays the source of truth. Options, in order of
preference:

1. Run as the real service user with a saved CLI session (4c) — oneshot then
   authenticates.
2. Configure HEC (`| brsetup -action create_hec`, auto-discovered token; or
   `hec_url`/`hec_token` in `<app>/conf/bucket-roller.conf` for a remote
   collector).

Spooled events re-deliver on a later successful run. **Do not wipe the app
folder before the spool drains** — see
[cluster-durability.md §2](cluster-durability.md).

---

## 5. Run the migration

**App-first:** Bucket Roller → **Start Migration** (index multi-select,
dry-run by default, warning modal, one-click queue). The enqueue auto-spawns
a detached one-shot worker as the service user; nothing stays resident.

**CLI equivalent (fallback / headless):**

```bash
BR="$SPLUNK_HOME/etc/apps/bucket_roller/bin"
su - splunk -c "$BR/bucket-roller --dry-run"             # preview
su - splunk -c "$BR/bucket-roller --index main --yes"    # real, non-interactive
# auth-walled enterprise, explicit key:
su - splunk -c "$BR/bucket-roller --index main --yes --auth <SESSION_KEY>"
```

Manual queue from any shell: `bucket-roller-enqueue --index main [--dry-run]`
(prints the job id; worker auto-spawns).

Watch progress: Migration Progress / Run History / Audit Trail views, or the
webapp — or query the indexes directly
([cluster-durability.md §4](cluster-durability.md)).

---

## 6. Verify after the run

1. **Event-count audit:** one `event_count` event per index with
   `events_before` / `events_after` / `event_delta` / `event_verdict`.
   `pass` + delta 0 = no legacy events lost across the rename.
   `unavailable` ≠ 0 — investigate, don't assume.
2. **Replication:** the tool prints a peer-side progress one-liner and this
   search-head SPL (buckets not yet on all expected peers):

   ```spl
   | dbinspect index=<index>
   | stats dc(splunk_server) AS indexer_count values(splunk_server) AS indexers
           values(index) AS indexes values(path) AS paths BY bucketId
   | where indexer_count < <expected_peers>
   ```

   Renaming makes buckets *replication-ready*; actual peer receipt is proven
   by dbinspect copy counts / the manager, not by the rename itself.
3. **Durable trail:** run history + renames are queryable from
   `index=bucket_roller` alone — verify once after any app replacement.
4. **Placement proof (v3.1.0):** the placement leg is role-aware — the cluster
   master node measures hard `peers_total` numbers; a member node proves the
   cluster ACKNOWLEDGMENT (per-indexer replica counts are only measurable on
   the master); a standalone node shows placement N/A and the counts leg still
   runs. The node role is probed + re-asserted on every CLI call / worker drain /
   UI verification dispatch. Details: README "Placement proof & cluster topology".

---

## 6a. Fixture rehearsal cycle (cluster members, v3.1.0 §3A)

On a cluster member splunkd natively writes GUID-suffixed warm buckets, so
test fixtures cannot be seeded online there. The rehearsal cycle:

1. **Create a throwaway clustered index** (manager-side + `splunk apply
   cluster-bundle`; verify presence on EVERY peer — a bare CM
   `POST /services/data/indexes` yields a CM-local repFactor=0 index the
   peers never see).
2. **Generate fixtures:** `bucket-roller --test-mode --dry-run -i <idx>`
   (plan), then `bucket-roller --test-mode -i <idx>`. On the member this
   runs the M3 path: source bucket(s) chosen (or seeded), `expected_count`
   captured via dbinspect in an authenticated window FIRST (no session =
   loud failure — counts are never fabricated), brief verified splunkd stop,
   copy to fresh no-GUID names, start, verify. Each fixture is audited as a
   `fixture_bucket` event + recorded in `<app>/state/fixtures/manifest.ndjson`.
3. **Dry run:** `bucket-roller --dry-run -i <idx>` — the fixtures must be
   listed as migration candidates (0 candidates = something is off; stop).
4. **REAL scoped migration:** `bucket-roller -i <idx> --auth KEY` (or the
   service user's cached login). The rename registers `verify_target` audit
   records; the scheduled verification stanzas (≤5 min cron, or the CLI
   `bucket-roller --verify`, or the app's "Run verification now") land
   `verify_placement` / `verify_count` / `verify_verdict` records in
   `bucket_roller_snapshot`: ≥2 indexers per fixture + post-replication
   count == manifest `expected_count`.
5. **Cleanup:** `bucket-roller --cleanup-fixtures -i <idx>` (verified stop
   window; deletes only recorded legacy-named fixture dirs; renamed dirs are
   kept and reported). Test events age out with the throwaway index.

---

## 7. Recovery quick reference

| Symptom | Action |
|---|---|
| Guard refuses a REAL run (`unknown`, auth-walled probe) | Evidence: `\| brsetup -action cluster_check`. Then §4c login / `--auth`, or the audited bypass `--force` / `force=true` (§3). |
| Roll step aborts with an auth ERROR | §4b chain: `splunk login` as the service user (immediate), or `--auth KEY`. Nothing was renamed; re-run. |
| Worker killed mid-migration (systemd cgroup cleanup) | Job file persists in `state/inprogress/`: `mv …/inprogress/<job>.json …/queue/ && …/bin/bucket-roller-worker --once`. Splunk may be DOWN until then (or `splunk start`). Details: [architecture.md](architecture.md). |
| "another bucket-roller run holds the lock" | A run is in progress (or a stale lock). Check `ps`; lock releases on exit. |
| Audit events missing after a run | Check spools + delivery WARNs (§4d); local log has everything; events re-deliver next successful run. |
| Records stuck in the spool after a restart run (`index_drained=0`, Setup UI "spool pending" > 0) | The run's own splunkd restart killed the cached session, so the post-restart drains hit the 401 wall. Refresh the service user's session (`splunk login`), then `bucket-roller --drain-spool` — delivery only, NO restart needed (re-running a migration would restart splunkd again and re-kill the session). |
| History empty after reinstall/bundle push | Expected — app-local state is ephemeral. Query the indexes ([cluster-durability.md](cluster-durability.md)); restore your `conf/` backup if you had overrides. |
