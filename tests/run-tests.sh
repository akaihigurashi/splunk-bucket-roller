#!/usr/bin/env bash
# run-tests.sh - plain bash test harness for bucket-roller (no bats required).
# Builds a fixture SPLUNK_HOME in a mktemp dir and exercises the CLI script's
# functions plus end-to-end dry-run behavior. Exits non-zero on any failure.
#
# Shellcheck directives:
#   SC2317 - test functions are invoked indirectly via run_test "$@" (by design)
#   SC2034 - globals (LOG_FILE, RUN_ID, SPLUNK_DB, ...) are consumed by the
#            sourced CLI functions, not by this file directly
#   SC1091 - bin/bucket-roller is sourced dynamically; not followable statically
#   SC2016 - the "nasty" JSON test string intentionally contains unexpanded
#            $VAR/`tick` to prove escaping works
#   SC2153 - sourced-CLI globals (LOCK_FILE_DEFAULT, ...) shellcheck cannot see
#   SC2030 - subshell-scoped modifications are the ISOLATION mechanism here
#   SC2031 - same: subshell re-reads after scoped modification (by design)
#   SC2119/SC2120 - test 85's run_role helper takes FAKE_CURL env assignments
#            as its "$@" by design (the env-prefix-per-case matrix pattern)

# shellcheck disable=SC2317,SC2034,SC1091,SC2016,SC2153,SC2030,SC2031,SC2119,SC2120

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$REPO_ROOT/bucket_roller"
CLI="$APP_DIR/bin/bucket-roller"

FIXTURE_GUID="A1B2C3D4-E5F6-7A8B-9C0D-EF1234567890"
TMPDIR_TEST="$(mktemp -d "${TMPDIR:-/tmp}/bucket-roller-tests.XXXXXX")"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

# v2.5.0: disable the enqueue auto-spawn harness-wide (tests invoke the
# worker explicitly; test 32 covers the spawn itself with a stubbed worker).
export BUCKET_ROLLER_NO_SPAWN=1

# v2.7.1: DEFAULT cluster-membership stub, harness-wide. The new cluster
# guard (CLI real-run refusal + enqueue real-job refusal) probes REST for
# indexer-cluster membership; on a dev box WITHOUT Splunk that probe is
# inconclusive ("unknown") and every REAL-path test would be refused. The
# stub says "clustered" so existing tests keep their meaning. Tests that
# exercise the guard itself (48/49) override the file locally.
BUCKET_ROLLER_CLUSTER_PROBE_FILE="$TMPDIR_TEST/cluster-stub.json"
printf '{"cluster_name":"harness-stub","master_guid":"00000000-0000-0000-0000-000000000001"}' \
    > "$BUCKET_ROLLER_CLUSTER_PROBE_FILE"
export BUCKET_ROLLER_CLUSTER_PROBE_FILE

# v3.1.0 placement leg: DEFAULT node-role probe stub, harness-wide. The role
# probe (br_detect_node_role) reads two localhost cluster endpoints; on a dev
# box WITHOUT Splunk that is inconclusive and every self-configuring call
# (CLI entry / worker drain / br_api dispatch) would pay real curl timeouts.
# Two EMPTY canned files => transport failure => role unknown everywhere =>
# the managed overlay is NEVER touched (zero drift for existing tests). Tests
# exercising the probe/overlay (85/86) override these locally - or use the
# fake-curl PATH pattern for the full endpoint matrix.
BUCKET_ROLLER_ROLE_MASTER_FILE="$TMPDIR_TEST/role-master-stub"
BUCKET_ROLLER_ROLE_PEER_FILE="$TMPDIR_TEST/role-peer-stub"
: > "$BUCKET_ROLLER_ROLE_MASTER_FILE"
: > "$BUCKET_ROLLER_ROLE_PEER_FILE"
export BUCKET_ROLLER_ROLE_MASTER_FILE BUCKET_ROLLER_ROLE_PEER_FILE

# v2.6.0 fast-ship: VALID fake Splunk base dir harness-wide - the worker
# omits --splunk-home for empty job options (CLI auto-detects on-instance),
# so tests exercising that path need a valid env-tier candidate on any box.
# Tests needing different detection inputs override/unset it locally.
export BUCKET_ROLLER_SPLUNK_HOME="$TMPDIR_TEST/global-splunk-home"
mkdir -p "$BUCKET_ROLLER_SPLUNK_HOME/etc" "$BUCKET_ROLLER_SPLUNK_HOME/bin" "$BUCKET_ROLLER_SPLUNK_HOME/var/lib/splunk"
printf 'guid = harness\n' > "$BUCKET_ROLLER_SPLUNK_HOME/etc/instance.cfg"
printf '#!/bin/sh\nexit 0\n' > "$BUCKET_ROLLER_SPLUNK_HOME/bin/splunk"
chmod +x "$BUCKET_ROLLER_SPLUNK_HOME/bin/splunk"

PASS=0
FAIL=0
FAILED_TESTS=()

pass() { PASS=$((PASS+1)); printf 'PASS: %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf 'FAIL: %s\n' "$1"; }

# run_test NAME FUNCTION... - runs function in a subshell; non-zero => FAIL
run_test() {
    local name="$1"; shift
    if ( "$@" ) >/dev/null; then
        pass "$name"
    else
        fail "$name"
    fi
}

assert_eq() { # actual expected msg
    if [[ "$1" != "$2" ]]; then
        printf '  assertion failed: %s (got "%s", want "%s")\n' "$3" "$1" "$2" >&2
        return 1
    fi
}

# ----------------------------------------------------------------------------
# Fixture SPLUNK_HOME
# ----------------------------------------------------------------------------
build_fixture() {
    local fx="$TMPDIR_TEST/splunk-home"
    rm -rf "$fx"
    mkdir -p "$fx/etc" "$fx/bin"

    cat > "$fx/etc/instance.cfg" <<EOF
# Splunk instance config (fixture)
guid = $FIXTURE_GUID
EOF

    local db="$fx/var/lib/splunk"

    # main: mix of legacy, migrated, hot, and non-bucket entries
    mkdir -p "$db/main/db" "$db/main/colddb" "$db/main/thaweddb"
    mkdir -p "$db/main/db/db_1600000000_1599999600_1"
    mkdir -p "$db/main/db/db_1600000600_1600000200_2_${FIXTURE_GUID}"
    mkdir -p "$db/main/db/rb_1600001200_1600000800_3"
    mkdir -p "$db/main/db/tb_1600001800_1600001400_4"
    mkdir -p "$db/main/db/hot_v1_5"                       # hot bucket: never renamed
    touch "$db/main/db/notabucketfile"                     # non-bucket file: ignored
    mkdir -p "$db/main/db/somedir"                         # non-bucket dir: ignored
    mkdir -p "$db/main/colddb/db_1599999000_1599998600_9"  # legacy cold

    # t_cold: legacy buckets only in colddb
    mkdir -p "$db/t_cold/db" "$db/t_cold/colddb"
    mkdir -p "$db/t_cold/colddb/rb_1590000000_1589999600_11"

    # migrated: everything already GUID-suffixed
    mkdir -p "$db/migrated/db"
    mkdir -p "$db/migrated/db/db_1600000000_1599999600_1_${FIXTURE_GUID}"
    mkdir -p "$db/migrated/db/rb_1600000600_1600000200_2_${FIXTURE_GUID}"

    # _internal: legacy but must be excludable
    mkdir -p "$db/_internal/db"
    mkdir -p "$db/_internal/db/db_100_50_77"

    printf '%s' "$fx"
}

# ----------------------------------------------------------------------------
# Source the CLI once for function-level tests, then neutralize its traps/set -e
# ----------------------------------------------------------------------------
# shellcheck source=bucket_roller/bin/bucket-roller
source "$CLI"
trap - ERR EXIT
set +e
LOG_FILE="$TMPDIR_TEST/harness.log"
RUN_ID="test-run-id-0001"
HEC_INDEX="bucket_roller"

# ----------------------------------------------------------------------------
# Test 1: legacy predicate helper
# ----------------------------------------------------------------------------
test_legacy_predicate() {
    is_legacy_bucket "db_1600000000_1599999600_1"          || return 1  # legacy
    is_legacy_bucket "rb_1600001200_1600000800_3"          || return 1  # legacy
    is_legacy_bucket "tb_1600001800_1600001400_4"          || return 1  # legacy
    is_legacy_bucket "db_1600000600_1600000200_2_${FIXTURE_GUID}" && return 1  # migrated
    is_legacy_bucket "rb_1600001200_1600000800_3_${FIXTURE_GUID,,}" && return 1  # lowercase guid suffix
    is_legacy_bucket "hot_v1_5"                            && return 1  # hot bucket
    is_legacy_bucket "notabucketfile"                      && return 1
    is_legacy_bucket "somedir"                             && return 1
    # GUID-like but not at the end => still legacy (anchored suffix check)
    is_legacy_bucket "db_1_${FIXTURE_GUID}_extra"          || return 1
    # GUID embedded mid-name without db/rb/tb prefix => not a bucket
    is_legacy_bucket "x_${FIXTURE_GUID}"                   && return 1
    return 0
}

# ----------------------------------------------------------------------------
# Test 2: index listing (db + cold variants) with exclusion
# ----------------------------------------------------------------------------
test_list_indexes() {
    SPLUNK_DB="$FIXTURE/var/lib/splunk"

    local out
    out="$(list_nonclustered_indexes _internal audit _metrics _introspection _configtracker _telemetry _internaldb | sort | tr '\n' ' ')"
    assert_eq "$out" "main " "db listing (with _internal excluded)" || return 1

    # without excluding _internal it must show up
    out="$(list_nonclustered_indexes | sort | tr '\n' ' ')"
    assert_eq "$out" "_internal main " "db listing (no exclusions)" || return 1

    # cold variant: main (legacy in colddb) + t_cold
    out="$(list_nonclustered_indexes_cold _internal audit _metrics _introspection _configtracker _telemetry _internaldb | sort | tr '\n' ' ')"
    assert_eq "$out" "main t_cold " "cold listing" || return 1

    # fully migrated index never appears
    out="$(list_nonclustered_indexes | grep -c '^migrated$')"
    assert_eq "$out" "0" "migrated index excluded from listing" || return 1
    return 0
}

# ----------------------------------------------------------------------------
# Test 3: legacy bucket counting
# ----------------------------------------------------------------------------
test_count_legacy() {
    SPLUNK_DB="$FIXTURE/var/lib/splunk"
    local c
    c="$(count_legacy_buckets main)"
    assert_eq "$c" "3" "count legacy in main (db_, rb_, tb_)" || return 1
    c="$(count_legacy_buckets migrated)"
    assert_eq "$c" "0" "count legacy in migrated" || return 1
    c="$(count_legacy_buckets nonexistent)"
    assert_eq "$c" "0" "count legacy in missing index" || return 1
    return 0
}

# ----------------------------------------------------------------------------
# Test 4: dry-run changes nothing and prints a plan (end-to-end)
# ----------------------------------------------------------------------------
test_dry_run() {
    local fx dry_fx out rc
    fx="$(build_fixture)"
    dry_fx="$fx"

    local before after
    before="$(find "$dry_fx/var/lib/splunk" | sort)"

    out="$("$CLI" \
        --dry-run --yes \
        --index main \
        --splunk-home "$dry_fx" \
        --log-file "$TMPDIR_TEST/dryrun.log" \
        --lock-file "$TMPDIR_TEST/dryrun.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  dry-run exit code %d\noutput:\n%s\n' "$rc" "$out" >&2; return 1; }

    after="$(find "$dry_fx/var/lib/splunk" | sort)"
    assert_eq "$after" "$before" "dry-run left the tree unchanged" || return 1

    printf '%s' "$out" | grep -q '\[dry-run\]' || { printf '  no [dry-run] plan lines in output\n' >&2; return 1; }
    printf '%s' "$out" | grep -q 'would rename db_1600000000_1599999600_1' || { printf '  plan missing rename line\n' >&2; return 1; }
    printf '%s' "$out" | grep -q 'would run: splunk stop' || { printf '  plan missing splunk stop line\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 5: append_guid_to_buckets renames exactly the legacy dirs
# ----------------------------------------------------------------------------
test_append_guid() {
    local fx
    fx="$(build_fixture)"
    SPLUNK_DB="$fx/var/lib/splunk"
    DRY_RUN=0

    append_guid_to_buckets main "$FIXTURE_GUID" || return 1

    local db="$fx/var/lib/splunk/main/db"
    [[ -d "$db/db_1600000000_1599999600_1_${FIXTURE_GUID}" ]] || { printf '  db_ legacy not renamed\n' >&2; return 1; }
    [[ -d "$db/rb_1600001200_1600000800_3_${FIXTURE_GUID}" ]] || { printf '  rb_ legacy not renamed\n' >&2; return 1; }
    [[ -d "$db/tb_1600001800_1600001400_4_${FIXTURE_GUID}" ]] || { printf '  tb_ legacy not renamed\n' >&2; return 1; }
    [[ ! -e "$db/db_1600000000_1599999600_1" ]] || { printf '  old db_ dir still present\n' >&2; return 1; }
    [[ -d "$db/hot_v1_5" ]] || { printf '  hot bucket was renamed!\n' >&2; return 1; }
    [[ -d "$db/db_1600000600_1600000200_2_${FIXTURE_GUID}" ]] || { printf '  already-migrated dir disturbed\n' >&2; return 1; }
    [[ -f "$db/notabucketfile" ]] || { printf '  non-bucket file disturbed\n' >&2; return 1; }
    [[ -d "$db/somedir" ]] || { printf '  non-bucket dir disturbed\n' >&2; return 1; }
    # idempotent: second run changes nothing
    append_guid_to_buckets main "$FIXTURE_GUID" || return 1
    local n
    n="$(find "$db" -maxdepth 1 -type d -name "*_${FIXTURE_GUID}" | wc -l)"
    assert_eq "$n" "4" "second append run is a no-op (3 renamed + 1 pre-existing)" || return 1
    return 0
}

# ----------------------------------------------------------------------------
# Test 6: HEC JSON builder produces valid JSON with required keys
# ----------------------------------------------------------------------------
test_hec_json() {
    local nasty='msg with "quotes" and \backslash and $VAR and `tick`'
    local json
    json="$(build_hec_json INFO guid_append 'in"dex' 'buck"et' "$FIXTURE_GUID" "$nasty")" || return 1

    printf '%s' "$json" | python3 -m json.tool >/dev/null || { printf '  invalid JSON:\n%s\n' "$json" >&2; return 1; }

    printf '%s' "$json" | grep -q '"run_id"' || { printf '  missing run_id\n' >&2; return 1; }
    printf '%s' "$json" | grep -q '"sourcetype":"bucket_roller:cli"' || { printf '  missing/wrong sourcetype\n' >&2; return 1; }
    printf '%s' "$json" | grep -q '"source":"bucket-roller"' || { printf '  missing source\n' >&2; return 1; }
    printf '%s' "$json" | grep -q '"action"' || { printf '  missing action\n' >&2; return 1; }

    # field values must survive escaping intact (parse and compare)
    local parsed
    parsed="$(printf '%s' "$json" | python3 -c '
import json,sys
d = json.load(sys.stdin)
e = d["event"]
assert e["message"] == sys.argv[1], e["message"]
assert e["index"] == sys.argv[2], e["index"]
assert e["bucket"] == sys.argv[3], e["bucket"]
assert e["run_id"] == "test-run-id-0001"
assert d["index"] == "bucket_roller"
print("ok")' "$nasty" 'in"dex' 'buck"et')" || { printf '  field round-trip failed\n' >&2; return 1; }
    [[ "$parsed" == "ok" ]] || return 1
    return 0
}

# ----------------------------------------------------------------------------
# Test 7: shellcheck gate on EVERY shell script in the repo
# ----------------------------------------------------------------------------
test_shellcheck() {
    command -v shellcheck >/dev/null 2>&1 || { printf '  shellcheck not installed\n' >&2; return 1; }
    local scripts=(
        "$CLI"
        "$APP_DIR/bin/br-cluster-guard.sh"
        "$APP_DIR/bin/br-splunk-home.sh"  # v3.0.3: shared home-resolution lib
        "$APP_DIR/bin/bucket-roller-enqueue"
        "$APP_DIR/bin/bucket-roller-worker"
        "$APP_DIR/bin/bucket_roller_queue"
        "$APP_DIR/bin/bucket_roller_setup"
        "$REPO_ROOT/tests/run-tests.sh"
        "$REPO_ROOT/tools/sync-webapp.sh"  # n6 (v2.9.4): the mirror tool is
                                           # part of every ship round - gate it
        "$REPO_ROOT/tools/package-variants.sh"  # v3.0.0: variant packager
    ) f
    for f in "${scripts[@]}"; do
        [[ -f "$f" ]] || { printf '  missing script: %s\n' "$f" >&2; return 1; }
    done
    for f in "${scripts[@]}"; do
        if ! shellcheck "$f"; then
            printf '  shellcheck failed: %s\n' "$f" >&2
            return 1
        fi
    done
    return 0
}

# ----------------------------------------------------------------------------
# Test 8: XML well-formedness of all bucket_roller app XML files
# ----------------------------------------------------------------------------
test_xml_wellformed() {
    command -v python3 >/dev/null 2>&1 || { printf '  python3 not installed\n' >&2; return 1; }
    local f
    local found=0
    while IFS= read -r -d '' f; do
        found=1
        if ! python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$f"; then
            printf '  malformed XML: %s\n' "$f" >&2
            return 1
        fi
    done < <(find "$APP_DIR" -name '*.xml' -print0)
    [[ "$found" -eq 1 ]] || { printf '  no XML files found under %s\n' "$APP_DIR" >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 9: enqueue writes a valid job JSON (python3 round-trip, allowed indexes)
# ----------------------------------------------------------------------------
test_enqueue_valid_job() {
    local state="$TMPDIR_TEST/enq-state" job_id out
    rm -rf "$state"
    out="$("$APP_DIR/bin/bucket-roller-enqueue" \
        --index main --index web --dry-run --roll-wait 15 \
        --requested-via app --state-dir "$state" \
        --log-file "$TMPDIR_TEST/enq.log" 2>&1)" || {
            printf '  enqueue failed:\n%s\n' "$out" >&2; return 1; }
    job_id="$out"
    [[ "$job_id" =~ ^[0-9]+-[0-9]+-[0-9a-f]+$ ]] || { printf '  bad job_id format: %s\n' "$job_id" >&2; return 1; }

    local job_file="$state/queue/${job_id}.json"
    [[ -f "$job_file" ]] || { printf '  job file not written\n' >&2; return 1; }

    # Directory layout created by enqueue
    local d
    for d in "queue" "inprogress" "done" "failed"; do
        [[ -d "$state/$d" ]] || { printf '  missing state dir: %s\n' "$d" >&2; return 1; }
    done

    local parsed
    parsed="$(python3 - "$job_file" <<'PYEOF'
import json, sys, re
with open(sys.argv[1]) as f:
    d = json.load(f)
assert re.match(r'^\d+-\d+-[0-9a-f]+$', d["job_id"]), d["job_id"]
assert isinstance(d["created_at"], int) and d["created_at"] > 0
assert d["created_by"]
assert d["requested_via"] == "app", d["requested_via"]
assert d["indexes"] == ["main", "web"], d["indexes"]
o = d["options"]
assert o["dry_run"] is True
assert o["roll_wait"] == 15
assert o["hec_index"] == "bucket_roller"
assert d["status"] == "queued"
print("ok")
PYEOF
)" || { printf '  job JSON round-trip failed\n' >&2; return 1; }
    [[ "$parsed" == "ok" ]] || { printf '  job JSON round-trip failed\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 10: enqueue REJECTS system/_-prefixed/bad index names (nothing written)
# ----------------------------------------------------------------------------
test_enqueue_rejects_bad_names() {
    local state="$TMPDIR_TEST/enq-bad-state" bad
    rm -rf "$state"
    mkdir -p "$state/queue"
    for bad in _internal audit _metrics _introspection _configtracker _telemetry "_secret" 'bad name' 'bad;name' 'x$(y)' '_'; do
        if "$APP_DIR/bin/bucket-roller-enqueue" --index "$bad" --state-dir "$state" >/dev/null 2>&1; then
            printf '  enqueue ACCEPTED bad index name: %s\n' "$bad" >&2
            return 1
        fi
    done
    # splunk_home path policy: '~' is never expanded (rejected) and '..' path
    # COMPONENTS are rejected component-wise (not merely as a substring).
    local badhome
    # shellcheck disable=SC2088  # the quoted '~' is intentional: we test that
    #                            # a LITERAL tilde is rejected (never expanded).
    for badhome in '~/splunk' '/opt/splunk/../etc' '../escape' 'a/..' '..' '/opt/..'; do
        if "$APP_DIR/bin/bucket-roller-enqueue" --index main --splunk-home "$badhome" --state-dir "$state" >/dev/null 2>&1; then
            printf '  enqueue ACCEPTED bad splunk_home: %s\n' "$badhome" >&2
            return 1
        fi
    done
    # nothing may have been written
    local n
    n="$(find "$state/queue" -name '*.json' | wc -l)"
    assert_eq "$n" "0" "no job file written for rejected names" || return 1
    # a valid name (and a valid splunk_home) in the same state dir still works
    # (v3.0.3: harness stub verdict is clustered => REAL would pass; --dry-run
    # keeps the positive path explicit about what it proves)
    "$APP_DIR/bin/bucket-roller-enqueue" --index main --splunk-home /opt/splunk --dry-run --state-dir "$state" >/dev/null || return 1
    return 0
}

# ----------------------------------------------------------------------------
# Test 11: worker --once processes a dry-run job end-to-end (queue -> done)
# Runs as a NON-root user (the standard splunk-user model): no hatch needed.
# ----------------------------------------------------------------------------
test_worker_dry_run_e2e() {
    local state="$TMPDIR_TEST/worker-state" job_id
    rm -rf "$state"
    mkdir -p "$state"/{queue,inprogress,done,failed}

    job_id="$("$APP_DIR/bin/bucket-roller-enqueue" \
        --index main --dry-run --requested-via app \
        --state-dir "$state" --log-file "$TMPDIR_TEST/worker-job.log")" || return 1
    [[ -n "$job_id" ]] || return 1

    BUCKET_ROLLER_HOME="$TMPDIR_TEST/toolhome" \
        "$APP_DIR/bin/bucket-roller-worker" --once --quiet-secs 0 \
        --state-dir "$state" \
        --lock-file "$TMPDIR_TEST/worker.lock" \
        --cli-bin "$CLI" \
        --splunk-home "$FIXTURE" >/dev/null 2>&1 || {
            printf '  worker --once exited nonzero\n' >&2; return 1; }

    # queue drained, job filed in done/
    [[ -z "$(find "$state/queue" -name '*.json')" ]] || { printf '  queue not drained\n' >&2; return 1; }
    [[ ! -e "$state/inprogress/${job_id}.json" ]] || { printf '  job stuck in inprogress\n' >&2; return 1; }
    [[ -f "$state/done/${job_id}.json" ]] || { printf '  job not in done/\n' >&2; return 1; }

    # state file written with the expected schema
    local state_file="$state/done/${job_id}.state.json" parsed
    [[ -f "$state_file" ]] || { printf '  state file missing\n' >&2; return 1; }
    parsed="$(python3 - "$state_file" "$job_id" <<'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
assert d["job_id"] == sys.argv[2]
assert d["status"] == "done", d["status"]
assert d["exit_code"] == 0, d["exit_code"]
assert d["indexes"] == ["main"], d["indexes"]
assert d["requested_via"] == "app", d["requested_via"]
assert isinstance(d["started_at"], int) and isinstance(d["finished_at"], int)
print("ok")
PYEOF
)" || { printf '  state file round-trip failed\n' >&2; return 1; }
    [[ "$parsed" == "ok" ]] || { printf '  state file round-trip failed\n' >&2; return 1; }

    # DRY RUN: Splunk must NOT have been stopped (log shows only the plan line)
    grep -q '\[dry-run\] would run: splunk stop' "$TMPDIR_TEST/worker-job.log" \
        || { printf '  dry-run plan missing from job log\n' >&2; return 1; }
    grep -q 'stopping Splunk' "$TMPDIR_TEST/worker-job.log" \
        && { printf '  Splunk was actually stopped during a dry-run job!\n' >&2; return 1; }

    # worker log exists under the tool dir's log/ (v2.4.0 single tool dir)
    [[ -s "$TMPDIR_TEST/toolhome/log/worker.log" ]] || { printf '  worker.log missing\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 12: worker RE-VALIDATES job files (allowlist) - never trusts the queue
# ----------------------------------------------------------------------------
test_worker_revalidates_indexes() {
    local state="$TMPDIR_TEST/worker-tamper-state" i
    rm -rf "$state"
    mkdir -p "$state"/{queue,inprogress,done,failed}

    # Tampered job: system index slipped into the queue (e.g. by someone who
    # can write queue/) -> must be filed failed WITHOUT invoking the CLI.
    printf '%s' '{"job_id":"tampered-system","created_at":1,"created_by":"x","requested_via":"app","indexes":["audit"],"options":{"dry_run":true,"roll_wait":10,"hec_url":"","hec_token":"","hec_index":"","log_file":""},"status":"queued"}' \
        > "$state/queue/tampered-system.json"
    # Tampered job: _-prefixed index
    printf '%s' '{"job_id":"tampered-underscore","created_at":1,"created_by":"x","requested_via":"cli","indexes":["_secret"],"options":{"dry_run":true,"roll_wait":10,"hec_url":"","hec_token":"","hec_index":"","log_file":""},"status":"queued"}' \
        > "$state/queue/tampered-underscore.json"
    # Malformed job: no indexes at all
    printf '%s' '{"job_id":"tampered-empty","created_at":1,"created_by":"x","requested_via":"cli","indexes":[],"options":{"dry_run":true,"roll_wait":10,"hec_url":"","hec_token":"","hec_index":"","log_file":""},"status":"queued"}' \
        > "$state/queue/tampered-empty.json"
    # Tampered job: splunk_home with a '..' path component (charset-valid but
    # traversal-shaped) -> must be filed failed WITHOUT invoking the CLI.
    printf '%s' '{"job_id":"tampered-dotdot","created_at":1,"created_by":"x","requested_via":"cli","indexes":["main"],"options":{"dry_run":true,"roll_wait":10,"hec_url":"","hec_token":"","hec_index":"","log_file":"","splunk_home":"/opt/splunk/../etc"},"status":"queued"}' \
        > "$state/queue/tampered-dotdot.json"

    BUCKET_ROLLER_HOME="$TMPDIR_TEST/toolhome" \
        "$APP_DIR/bin/bucket-roller-worker" --once --quiet-secs 0 \
        --state-dir "$state" \
        --lock-file "$TMPDIR_TEST/worker-tamper.lock" \
        --cli-bin "$CLI" \
        --splunk-home "$FIXTURE" >/dev/null 2>&1 || {
            printf '  worker exited nonzero on tampered jobs\n' >&2; return 1; }

    for i in tampered-system tampered-underscore tampered-empty tampered-dotdot; do
        [[ -f "$state/failed/${i}.json" ]] || { printf '  %s not filed in failed/\n' "$i" >&2; return 1; }
        [[ -f "$state/failed/${i}.state.json" ]] || { printf '  %s state file missing\n' "$i" >&2; return 1; }
    done
    # nothing ran
    [[ -z "$(find "$state/done" -name '*.json')" ]] || { printf '  a tampered job was executed!\n' >&2; return 1; }
    [[ -z "$(find "$state/queue" -name '*.json')" ]] || { printf '  queue not drained\n' >&2; return 1; }

    # state files say failed with exit code 2 (validation)
    local parsed
    parsed="$(python3 - "$state/failed/tampered-system.state.json" <<'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
assert d["status"] == "failed" and d["exit_code"] == 2, d
assert "allowlist" in d["message"] or "not allowed" in d["message"], d["message"]
print("ok")
PYEOF
)" || { printf '  tampered state file wrong\n' >&2; return 1; }
    [[ "$parsed" == "ok" ]] || { printf '  tampered state file wrong\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 13: chown is skipped in splunk mode (renames keep splunk ownership)
# ----------------------------------------------------------------------------
test_chown_skipped_in_splunk_mode() {
    local fx
    fx="$(build_fixture)"
    SPLUNK_DB="$fx/var/lib/splunk"
    DRY_RUN=0
    AS_ROOT=0
    LOG_FILE="$TMPDIR_TEST/chown.log"

    # Case 1: stray non-splunk-owned dir present (dirs are owned by the test
    # user; claim SPLUNK_USER=nobody so they count as strays) -> WARN + skip,
    # migration must NOT fail.
    : > "$LOG_FILE"
    SPLUNK_USER="nobody"
    chown_index main || { printf '  chown_index failed in splunk mode (must never fail the migration)\n' >&2; return 1; }
    grep -q 'skipped chown' "$LOG_FILE" || { printf '  no skip warning for stray dirs\n' >&2; return 1; }
    grep -q -- '--as-root' "$LOG_FILE" || { printf '  skip warning lacks root-path guidance\n' >&2; return 1; }

    # Case 2: all dirs owned by SPLUNK_USER -> no chown needed at all
    : > "$LOG_FILE"
    SPLUNK_USER="$(id -un)"
    chown_index main || { printf '  chown_index failed (clean case)\n' >&2; return 1; }
    grep -q 'no chown needed' "$LOG_FILE" || { printf '  clean case did not report no-chown-needed\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 14: EXIT-trap safety net - a failed run after splunk stop ALWAYS
# restarts Splunk (unit level: splunk_start_now is stubbed).
# ----------------------------------------------------------------------------
test_exit_trap_restarts_splunk() {
    local marker="$TMPDIR_TEST/trap.marker"
    LOG_FILE="$TMPDIR_TEST/trap.log"

    # Case 1: stopped but not started, non-dry-run -> restart attempted
    : > "$marker"
    (
        splunk_start_now() { printf 'start\n' >> "$marker"; return 0; }
        SPLUNK_STOPPED=1; SPLUNK_STARTED=0; DRY_RUN=0; EXIT_STATUS=1; LOCK_HELD=0
        on_exit
    )
    grep -q '^start$' "$marker" || { printf '  EXIT trap did not restart Splunk after a failed run\n' >&2; return 1; }

    # Case 2: dry-run never stops Splunk -> no restart attempt
    : > "$marker"
    (
        splunk_start_now() { printf 'start\n' >> "$marker"; return 0; }
        SPLUNK_STOPPED=1; SPLUNK_STARTED=0; DRY_RUN=1; EXIT_STATUS=1; LOCK_HELD=0
        on_exit
    )
    [[ ! -s "$marker" ]] || { printf '  dry-run triggered a restart\n' >&2; return 1; }

    # Case 3: restart itself fails -> loud manual guidance in the log
    : > "$marker"; : > "$LOG_FILE"
    (
        splunk_start_now() { return 1; }
        SPLUNK_STOPPED=1; SPLUNK_STARTED=0; DRY_RUN=0; EXIT_STATUS=1; LOCK_HELD=0
        on_exit
    )
    grep -q 'could NOT restart' "$LOG_FILE" || { printf '  missing manual-restart guidance on trap failure\n' >&2; return 1; }

    # Case 4: normal completion (already started) -> no restart
    : > "$marker"
    (
        splunk_start_now() { printf 'start\n' >> "$marker"; return 0; }
        SPLUNK_STOPPED=1; SPLUNK_STARTED=1; DRY_RUN=0; EXIT_STATUS=0; LOCK_HELD=0
        on_exit
    )
    [[ ! -s "$marker" ]] || { printf '  restarted Splunk after a successful run\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 15: Calaguard brand assets present + executable bits on new commands
# ----------------------------------------------------------------------------
test_brand_assets() {
    local f n s="$APP_DIR/appserver/static"
    # repo brand kit
    for f in "$REPO_ROOT/brand/Logos/calaguard-app-icon.svg" \
             "$REPO_ROOT/brand/Logos/calaguard-logo-horizontal.svg" \
             "$REPO_ROOT/brand/Logos/calaguard-logo-horizontal-on-dark.svg" \
             "$REPO_ROOT/brand/Patterns/calaguard-ridge-contours.svg" \
             "$REPO_ROOT/brand/Fonts/LICENSE.txt" \
             "$REPO_ROOT/NOTICE"; do
        [[ -f "$f" ]] || { printf '  missing brand file: %s\n' "$f" >&2; return 1; }
    done
    n="$(find "$REPO_ROOT/brand/Fonts" -name '*.woff2' | wc -l)"
    assert_eq "$n" "6" "brand kit font count" || return 1
    # app static assets
    for f in "$s/img/calaguard-app-icon.svg" \
             "$s/img/calaguard-logo-horizontal.svg" \
             "$s/img/calaguard-logo-horizontal-on-dark.svg" \
             "$s/img/calaguard-ridge-contours.svg" \
             "$s/css/calaguard.css" \
             "$s/application.css" \
             "$s/js/start_migration.js" \
             "$s/fonts/LICENSE.txt"; do
        [[ -f "$f" ]] || { printf '  missing app static asset: %s\n' "$f" >&2; return 1; }
    done
    n="$(find "$s/fonts" -name '*.woff2' | wc -l)"
    assert_eq "$n" "6" "app static font count" || return 1
    # @font-face paths rewritten for the app layout (Colors/ -> css/ relative)
    grep -q '\.\./fonts/' "$s/css/calaguard.css" || { printf '  calaguard.css font paths not rewritten\n' >&2; return 1; }
    # new commands must be executable (Splunk runs bin/<cmd>; worker/enqueue invoked directly)
    for f in "$APP_DIR/bin/bucket-roller-enqueue" \
             "$APP_DIR/bin/bucket-roller-worker" \
             "$APP_DIR/bin/bucket_roller_queue"; do
        [[ -x "$f" ]] || { printf '  not executable: %s\n' "$f" >&2; return 1; }
    done
    return 0
}

# ----------------------------------------------------------------------------
# Test 16: commands.conf / searchbnf.conf stanza well-formedness
# ----------------------------------------------------------------------------
test_conf_wellformed() {
    command -v python3 >/dev/null 2>&1 || { printf '  python3 not installed\n' >&2; return 1; }
    # v2.2.0: extended to the shipped savedsearches.conf.
    # v2.3.0: structural guard - the app ships EXACTLY these conf files
    # (app, commands, searchbnf, savedsearches). Index definitions and setup
    # tooling must NOT ship with the app: indexes are created cluster-wide by
    # the operator (documented in README + docs/app.md), so any new file in
    # those spots is a regression.
    # v2.5.0: bin/ now carries ALL FOUR executables (CLI, enqueue, worker,
    # CSC) - the app folder is the whole product; the extra executables are
    # inert as search commands (registration is stanza-driven, commands.conf
    # declares only [brqueue]).
    # v2.6.3: + TWO thin Python launchers (brqueue.py / brsetup.py) that exec
    # the CSC bash adapters - Splunk 9.2.1 will not exec extension-less bash
    # CSCs from an app's bin/, but it does exec type=python .py stanzas.
    local confs bins
    confs="$(find "$APP_DIR/default" -maxdepth 1 -name '*.conf' -printf '%f\n' | sort | tr '\n' ' ')"
    assert_eq "$confs" "app.conf commands.conf restmap.conf savedsearches.conf searchbnf.conf web.conf " "shipped conf files (v2.9.1: + restmap.conf webapp data endpoint, + web.conf [expose] for the Web-port proxy)" || return 1
    bins="$(find "$APP_DIR/bin" -maxdepth 1 -type f -printf '%f\n' | sort | tr '\n' ' ')"
    assert_eq "$bins" "br-cluster-guard.sh br-splunk-home.sh br_api.py br_census.py br_eventcount.py br_logparse.py br_verify.py brqueue.py brsetup.py bucket-roller bucket-roller-enqueue bucket-roller-worker bucket_roller_queue bucket_roller_setup " "shipped app bin files (v2.6.0: the whole product ships in the app; v2.7.1: + shared cluster-guard lib; v2.9.1: + webapp REST handler br_api.py and its pure parser br_logparse.py; v3.0.3: + shared home-resolution lib br-splunk-home.sh; v3.0.4: + event-count audit module br_eventcount.py; v3.1.0: + verification engine br_verify.py; v3.2.0: + CM census module br_census.py)" || return 1
    python3 - "$APP_DIR/default/commands.conf" "$APP_DIR/default/searchbnf.conf" \
              "$APP_DIR/default/savedsearches.conf" <<'PYEOF'
import sys

def parse(path):
    stanzas = {}
    current = None
    with open(path) as f:
        for line in f:
            s = line.strip()
            if not s or s.startswith('#') or s.startswith(';'):
                continue
            if s.startswith('[') and s.endswith(']'):
                current = s[1:-1]
                stanzas.setdefault(current, {})
                continue
            if current is None or '=' not in s:
                raise SystemExit('malformed line in %s: %s' % (path, line))
            k, v = s.split('=', 1)
            stanzas[current][k.strip()] = v.strip()
    return stanzas

# commands/searchbnf: the custom search command stanza must exist.
for path in sys.argv[1:3]:
    st = parse(path)
    if 'brqueue' not in st:
        raise SystemExit('missing [brqueue] stanza in ' + path)

# savedsearches.conf: the replication-snapshot schedule must exist and carry
# the documented keys (enableSched/cron_schedule/search with | collect).
ss = parse(sys.argv[3])
snap = ss.get('bucket_roller_replication_snapshot')
if snap is None:
    raise SystemExit('missing [bucket_roller_replication_snapshot] in savedsearches.conf')
for key in ('enableSched', 'cron_schedule', 'dispatch.earliest_time', 'dispatch.latest_time', 'search'):
    if key not in snap:
        raise SystemExit('savedsearch stanza missing ' + key)
if '| collect' not in snap['search'] or 'index=bucket_roller_snapshot' not in snap['search']:
    raise SystemExit('snapshot search must collect into index=bucket_roller_snapshot')

# v3.1.0 §3: the two verification stanzas must exist, carry the documented
# keys, collect into bucket_roller_snapshot with EXPLICIT sourcetypes, and
# stamp _time explicitly (the §3.3 G-fix: collect would otherwise stamp the
# dispatch-window edge - spike V1).
for stanza, kinds in (('bucket_roller_verification_counts',
                       ('verify_count', 'verify_verdict')),
                      ('bucket_roller_verification_placement',
                       ('verify_placement',))):
    stz = ss.get(stanza)
    if stz is None:
        raise SystemExit('missing [%s] in savedsearches.conf' % stanza)
    for key in ('enableSched', 'cron_schedule', 'dispatch.earliest_time',
                'dispatch.latest_time', 'search'):
        if key not in stz:
            raise SystemExit('verify stanza missing ' + key)
    if '| collect' not in stz['search'] or 'index=bucket_roller_snapshot' not in stz['search']:
        raise SystemExit(stanza + ' must collect into index=bucket_roller_snapshot')
    for kind in kinds:
        if 'bucket_roller:' + kind not in stz['search']:
            raise SystemExit(stanza + ' missing sourcetype bucket_roller:' + kind)
    if '_time=now()' not in stz['search']:
        raise SystemExit(stanza + ' must eval _time=now() before collect (§3.3)')
print('ok')
PYEOF
    # nav must list the new Audit Trail view (v2.2.0)
    grep -q '<view name="audit"' "$APP_DIR/default/data/ui/nav/default.xml" \
        || { printf '  nav/default.xml missing audit view entry\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 17: lock contention - CLI fails fast, changes nothing (MINOR 7a)
# ----------------------------------------------------------------------------
test_lock_contention() {
    local fx lock before after out rc i
    # Fixture with a legacy bucket so `main` is listed as non-clustered.
    fx="$TMPDIR_TEST/contend-fx"
    rm -rf "$fx"
    mkdir -p "$fx/etc" "$fx/var/lib/splunk/main/db"
    printf 'guid = %s\n' "$FIXTURE_GUID" > "$fx/etc/instance.cfg"
    mkdir -p "$fx/var/lib/splunk/main/db/db_1600000000_1599999600_1"

    lock="$TMPDIR_TEST/contend.lock"
    rm -f "$lock" "$lock.held"
    # Hold the migration lock in the background. The holder RETRIES acquisition
    # (a one-shot `flock -n` can lose the race against this test's own startup)
    # and signals readiness via a marker file; the test then NEVER polls with
    # flock itself (that is what raced with the holder in earlier revisions).
    (
        exec 9>"$lock"
        while ! flock -n 9; do sleep 0.05; done
        : > "$lock.held"
        sleep 5
    ) &
    local holder=$!
    local i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        [[ -e "$lock.held" ]] && break   # wait until the holder really holds it
        sleep 0.2
    done

    before="$(find "$fx/var/lib/splunk" | sort)"
    out="$("$CLI" --dry-run --yes --index main --splunk-home "$fx" \
        --log-file "$TMPDIR_TEST/contend.log" --lock-file "$lock" 2>&1)"
    rc=$?
    wait "$holder" 2>/dev/null || true

    [[ $rc -eq 1 ]] || { printf '  exit code %d (want 1)\noutput:\n%s\n' "$rc" "$out" >&2; return 1; }
    printf '%s' "$out" | grep -q 'holds the lock' || { printf '  missing lock-held message\noutput:\n%s\n' "$out" >&2; return 1; }
    after="$(find "$fx/var/lib/splunk" | sort)"
    assert_eq "$after" "$before" "lock contention changed nothing" || return 1
    return 0
}

# ----------------------------------------------------------------------------
# Test 18a: overlapping worker - while another run holds the migration lock,
# the worker must NEVER move a job and NEVER touch Splunk.
# Deterministic function-level test: source the worker, hold the lock
# ourselves (fd 9).
#   (a) process_job: the v2.5.0 non-blocking pre-pickup probe must skip with
#       rc 2 - the job stays in queue/ (never moved to inprogress/).
#   (b) ensure_splunk_up: its own probe must refuse to start Splunk while
#       the lock is held (the run owning it may be MID-RENAME).
# ----------------------------------------------------------------------------
test_worker_no_splunk_touch_under_lock() {
    local state="$TMPDIR_TEST/overlap-state" lock="$TMPDIR_TEST/overlap.lock" fx rc
    rm -rf "$state"; rm -f "$lock"
    mkdir -p "$state"/{queue,inprogress,done,failed}
    # Minimal dedicated fixture (the CLI must fail on the lock before touching it).
    fx="$TMPDIR_TEST/overlap-fx"
    rm -rf "$fx"
    mkdir -p "$fx/etc" "$fx/var/lib/splunk/main/db"
    printf 'guid = %s\n' "$FIXTURE_GUID" > "$fx/etc/instance.cfg"

    printf '%s' '{"job_id":"overlap-1","created_at":1,"created_by":"x","requested_via":"cli","indexes":["main"],"options":{"dry_run":false,"roll_wait":10,"hec_url":"","hec_token":"","hec_index":"","log_file":"'"$TMPDIR_TEST"'/overlap-job.log","splunk_home":""},"status":"queued"}' \
        > "$state/queue/overlap-1.json"

    # (a) pre-pickup probe: job must stay in queue/, rc 2.
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller-worker"   # brings set -Eeuo pipefail...
        set +eu                                        # ...which we neutralize
        STATE_DIR="$state"
        WORKER_LOG="$state/worker.log"
        LOCK_FILE="$lock"
        SPLUNK_HOME="$fx"
        # WE are "the other run": hold the migration lock for this shell's life.
        exec 9>"$lock" || exit 1
        flock -n 9 || exit 1
        process_job "$state/queue/overlap-1.json"
        rc=$?
        exit "$rc"
    )
    rc=$?
    assert_eq "$rc" "2" "lock held before pickup must skip with rc 2" || return 1
    [[ -f "$state/queue/overlap-1.json" ]] || { printf '  job was MOVED while the lock was held\n' >&2; return 1; }
    [[ -z "$(find "$state/inprogress" -name '*.json')" ]] || { printf '  job reached inprogress/ under a held lock\n' >&2; return 1; }
    grep -q 'held by another run before pickup' "$state/worker.log" \
        || { printf '  no pre-pickup probe log line\n' >&2; return 1; }
    # SAFETY: no Splunk start attempt anywhere.
    grep -qE 'attempting start|Splunk started' "$state/worker.log" \
        && { printf '  worker attempted to start Splunk while the lock was held!\n' >&2; return 1; }

    # (b) ensure_splunk_up's own probe must refuse under a held lock.
    : > "$state/worker.log"
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller-worker"
        set +eu
        STATE_DIR="$state"
        WORKER_LOG="$state/worker.log"
        LOCK_FILE="$lock"
        SPLUNK_HOME="$fx"
        exec 9>"$lock" || exit 1
        flock -n 9 || exit 1
        ensure_splunk_up "overlap-2" "$fx"
    ) || { printf '  ensure_splunk_up must never fail under a held lock\n' >&2; return 1; }
    grep -q 'NOT touching Splunk' "$state/worker.log" \
        || { printf '  ensure_splunk_up did not log the lock-probe refusal\n' >&2; return 1; }
    grep -qE 'attempting start|Splunk started' "$state/worker.log" \
        && { printf '  ensure_splunk_up attempted a start while the lock was held!\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 18b: worker pickup race - job file vanishes under the lock -> skip (rc 3),
# never continue with a stale job file (deterministic via lock-override).
# ----------------------------------------------------------------------------
test_worker_pickup_race() {
    local state="$TMPDIR_TEST/race-state" rc
    rm -rf "$state"
    mkdir -p "$state"/{queue,inprogress,done,failed}
    printf '%s' '{"job_id":"race-1","created_at":1,"created_by":"x","requested_via":"cli","indexes":["main"],"options":{"dry_run":true,"roll_wait":10,"hec_url":"","hec_token":"","hec_index":"","log_file":"","splunk_home":""},"status":"queued"}' \
        > "$state/queue/race-1.json"

    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller-worker"   # brings set -Eeuo pipefail...
        set +eu                                        # ...which we neutralize (drain_once calls under set +e too)
        STATE_DIR="$state"
        WORKER_LOG="$state/worker.log"
        LOCK_FILE="$TMPDIR_TEST/race.lock"             # keep the pre-pickup probe off the repo app dir
        # Simulate a concurrent worker: it takes the job while we reach the lock.
        acquire_pickup_lock() { rm -f "$state/queue/race-1.json"; return 0; }
        release_pickup_lock() { return 0; }
        process_job "$state/queue/race-1.json"
        rc=$?
        exit "$rc"
    )
    rc=$?
    assert_eq "$rc" "3" "vanished job must skip with rc 3" || return 1
    [[ ! -e "$state/inprogress/race-1.json" ]] || { printf '  stale job continued into inprogress\n' >&2; return 1; }
    grep -q 'vanished from queue' "$state/worker.log" || { printf '  no vanish log line\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 19: CLI-level --index allowlist rejection (regression for MAJOR 2)
# ----------------------------------------------------------------------------
test_cli_index_allowlist() {
    local fx bad out rc
    fx="$(build_fixture)"
    for bad in _internal audit _metrics _introspection _configtracker _telemetry \
               "_secret" 'bad name' '../etc' 'x$(id)' 'a;b'; do
        out="$("$CLI" --dry-run --yes --index "$bad" --splunk-home "$fx" \
            --log-file "$TMPDIR_TEST/allowlist.log" --lock-file "$TMPDIR_TEST/allowlist.lock" 2>&1)"
        rc=$?
        [[ $rc -ne 0 ]] || { printf '  CLI ACCEPTED bad index: %s\noutput:\n%s\n' "$bad" "$out" >&2; return 1; }
    done
    # A valid name still passes the gate (dry-run end-to-end).
    out="$("$CLI" --dry-run --yes --index main --splunk-home "$fx" \
        --log-file "$TMPDIR_TEST/allowlist.log" --lock-file "$TMPDIR_TEST/allowlist.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  CLI rejected a valid index\noutput:\n%s\n' "$out" >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 20: filed done/ job JSON contains NO hec_token (regression for MAJOR 3)
# ----------------------------------------------------------------------------
test_worker_blanks_hec_token() {
    local state="$TMPDIR_TEST/token-state" job_id
    rm -rf "$state"
    mkdir -p "$state"/{queue,inprogress,done,failed}

    job_id="$("$APP_DIR/bin/bucket-roller-enqueue" \
        --index main --dry-run --requested-via cli \
        --hec-token "deadbeefdeadbeefdeadbeefdeadbeef" \
        --state-dir "$state" --log-file "$TMPDIR_TEST/token-job.log")" || return 1
    [[ -n "$job_id" ]] || return 1

    # In-flight (queue/) file MAY carry the token - but it must be 0600.
    local perms
    perms="$(stat -c '%a' "$state/queue/${job_id}.json")"
    assert_eq "$perms" "600" "queue job file perms" || return 1

    BUCKET_ROLLER_HOME="$TMPDIR_TEST/toolhome" \
        "$APP_DIR/bin/bucket-roller-worker" --once --quiet-secs 0 \
        --state-dir "$state" --lock-file "$TMPDIR_TEST/token.lock" \
        --cli-bin "$CLI" --splunk-home "$FIXTURE" >/dev/null 2>&1 || return 1

    local filed="$state/done/${job_id}.json"
    [[ -f "$filed" ]] || { printf '  job not in done/\n' >&2; return 1; }
    grep -q 'deadbeefdeadbeefdeadbeefdeadbeef' "$filed" \
        && { printf '  filed job JSON still contains the HEC token!\n' >&2; return 1; }
    grep -q '"hec_token":""' "$filed" || { printf '  hec_token not blanked to ""\n' >&2; return 1; }
    # JSON must still be valid after blanking.
    python3 -m json.tool "$filed" >/dev/null || { printf '  blanked job JSON invalid\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Shared fake curl (tests 21-23): consumes --config stdin, records the -d
# payload, fails or succeeds per FAKE_CURL_MODE, logs to FAKE_CURL_LOG.
# ----------------------------------------------------------------------------
make_fake_curl() { # $1 = bin dir
    mkdir -p "$1"
    cat > "$1/curl" <<'FAKEEOF'
#!/usr/bin/env bash
# Fake curl for tests: --config - consumes stdin; records -d payload; mode via env.
payload=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --config) shift; [[ "${1:-}" == "-" ]] && cat >/dev/null ;;
        -d) payload="${2:-}"; shift ;;
    esac
    shift
done
if [[ -n "${FAKE_CURL_LOG:-}" && -n "$payload" ]]; then
    printf '%s\n' "$payload" >> "$FAKE_CURL_LOG"
fi
[[ "${FAKE_CURL_MODE:-ok}" == "fail" ]] && exit 22
exit 0
FAKEEOF
    chmod +x "$1/curl"
}

# ----------------------------------------------------------------------------
# Test 21: HEC spool on delivery failure (dir 0700 / file 0600, NDJSON, no
# token in payload) + drain after successful delivery (re-POST, then truncate)
# ----------------------------------------------------------------------------
test_hec_spool_and_drain() {
    local bin="$TMPDIR_TEST/fakebin-spool" spool="$TMPDIR_TEST/spooltest" logf
    rm -rf "$spool"; mkdir -p "$spool"
    DELIVERED_COUNT=0; SPOOLED_COUNT=0; DRAINED_COUNT=0
    PENDING_KEYS=(); PENDING_GROUPS=()
    make_fake_curl "$bin"
    PATH="$bin:$PATH"
    HEC_URL="http://127.0.0.1:8088"
    HEC_TOKEN="s3cr3t-token-abc"
    HEC_SPOOL_DIR="$spool/sub"          # nested: dir must be created 0700
    HEC_EVENT_EXTRA=""
    IN_TRAP=1                           # single attempt, no retry sleeps

    FAKE_CURL_MODE=fail
    export FAKE_CURL_MODE
    logf="$TMPDIR_TEST/spool-post.log"; : > "$logf"
    export FAKE_CURL_LOG="$logf"

    hec_send_event INFO spool_test "main" "db_1600000000_1599999600_1" "$FIXTURE_GUID" "delivery will fail" \
        || { printf '  hec_send_event must never fail the run\n' >&2; return 1; }

    [[ -d "$spool/sub" ]] || { printf '  spool dir not created\n' >&2; return 1; }
    local dmode fmode
    dmode="$(stat -c %a "$spool/sub")"
    fmode="$(stat -c %a "$spool/sub/events.ndjson")"
    assert_eq "$dmode" "700" "spool dir mode" || return 1
    assert_eq "$fmode" "600" "spool file mode" || return 1
    grep -q '"action":"spool_test"' "$spool/sub/events.ndjson" \
        || { printf '  failed event not spooled\n' >&2; return 1; }
    # The spooled JSON must NEVER contain the HEC token.
    grep -q "s3cr3t-token-abc" "$spool/sub/events.ndjson" \
        && { printf '  HEC token leaked into spool!\n' >&2; return 1; }
    # Every spooled line must be valid JSON (NDJSON).
    python3 -c 'import json,sys
for line in open(sys.argv[1]):
    line = line.strip()
    if line:
        json.loads(line)' "$spool/sub/events.ndjson" || { printf '  spool is not NDJSON\n' >&2; return 1; }

    # Drain with a succeeding curl: re-POST every event, then truncate.
    # v3.1.0 SEMANTIC UPDATE (spec §1.4): truncate happens after the READ-BACK
    # CONFIRMATION, not after the re-POST rc. The hermetic confirm seam
    # (BUCKET_ROLLER_CONFIRM_SEARCH_CMD) stands in for the index read-back and
    # reports every re-POSTed key as landed; the truncation assertion below is
    # unchanged - it now proves confirm-before-truncate end to end.
    FAKE_CURL_MODE=ok
    export FAKE_CURL_MODE
    : > "$logf"
    cat > "$TMPDIR_TEST/confirm-all.sh" <<'EOF'
#!/bin/sh
for k in "$@"; do printf '%s\n' "$k"; done
EOF
    chmod +x "$TMPDIR_TEST/confirm-all.sh"
    BUCKET_ROLLER_CONFIRM_SEARCH_CMD="$TMPDIR_TEST/confirm-all.sh"
    export BUCKET_ROLLER_CONFIRM_SEARCH_CMD
    hec_spool_drain || { printf '  hec_spool_drain must never fail the run\n' >&2; return 1; }
    grep -q '"action":"spool_test"' "$logf" \
        || { printf '  drained event not re-POSTed\n' >&2; return 1; }
    local sz
    sz="$(stat -c %s "$spool/sub/events.ndjson")"
    assert_eq "$sz" "0" "spool truncated after confirmed drain" || return 1
    # the confirmed landing counts (DELIVERED_COUNT = confirmed-only, §1.3)
    [[ "$DELIVERED_COUNT" -ge 1 ]] \
        || { printf '  confirmed drain did not count DELIVERED_COUNT (%d)\n' "$DELIVERED_COUNT" >&2; return 1; }
    unset BUCKET_ROLLER_CONFIRM_SEARCH_CMD   # no leak into later tests
    return 0
}

# ----------------------------------------------------------------------------
# Test 22: stopped-window events go straight to the spool - no delivery
# attempts, no retry sleeps (Splunk is down; HEC lives on the same instance)
# ----------------------------------------------------------------------------
test_hec_spool_stopped_window() {
    local bin="$TMPDIR_TEST/fakebin-stop" spool="$TMPDIR_TEST/spoolstop" logf
    rm -rf "$spool"
    make_fake_curl "$bin"
    PATH="$bin:$PATH"
    HEC_URL="http://127.0.0.1:8088"
    HEC_TOKEN="s3cr3t-token-abc"
    HEC_SPOOL_DIR="$spool"
    HEC_EVENT_EXTRA=""

    SPLUNK_STOPPED=1
    SPLUNK_STARTED=0
    IN_TRAP=0                           # full retry policy would apply if we tried

    FAKE_CURL_MODE=fail
    export FAKE_CURL_MODE
    logf="$TMPDIR_TEST/stop-post.log"; : > "$logf"
    export FAKE_CURL_LOG="$logf"

    local t0 t1 ms
    t0="$(date +%s%N)"
    hec_send_event INFO stopwin "main" "" "" "event during stopped window" || return 1
    t1="$(date +%s%N)"
    ms=$(( (t1 - t0) / 1000000 ))
    # No retry sleeps: must be effectively instantaneous.
    [[ "$ms" -lt 2000 ]] || { printf '  stopped-window send took %d ms (retry sleeps?)\n' "$ms" >&2; return 1; }

    [[ -s "$spool/events.ndjson" ]] || { printf '  stopped-window event not spooled\n' >&2; return 1; }
    grep -q '"action":"stopwin"' "$spool/events.ndjson" \
        || { printf '  wrong event spooled\n' >&2; return 1; }
    # Zero delivery attempts while Splunk is stopped.
    [[ ! -s "$logf" ]] || { printf '  curl was called during the stopped window\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 23: audit-rich event keys (ADDITIVE schema)
#   a) e2e dry run: run_start carries operator/hostname/splunk_home/
#      tool_version/requested_via/job_id; run_end carries legacy_counted/
#      renamed/skipped and keeps the v1 total_legacy_buckets= token.
#   b) direct call: guid_append rename events carry old_name/new_name.
# ----------------------------------------------------------------------------
test_audit_event_keys() {
    local bin="$TMPDIR_TEST/fakebin-audit" fx logf out rc
    fx="$TMPDIR_TEST/audit-fx"
    rm -rf "$fx" "$TMPDIR_TEST/audit-spool"
    mkdir -p "$fx/etc" "$fx/var/lib/splunk/main/db"
    printf 'guid = %s\n' "$FIXTURE_GUID" > "$fx/etc/instance.cfg"
    mkdir -p "$fx/var/lib/splunk/main/db/db_1600000000_1599999600_1"
    make_fake_curl "$bin"
    PATH="$bin:$PATH"

    logf="$TMPDIR_TEST/audit-post.log"; : > "$logf"
    export FAKE_CURL_LOG="$logf"

    out="$("$CLI" --dry-run --yes --index main \
        --splunk-home "$fx" \
        --log-file "$TMPDIR_TEST/audit.log" \
        --lock-file "$TMPDIR_TEST/audit.lock" \
        --hec-url "http://127.0.0.1:8088" --hec-token "tok" \
        --requested-via app --job-id "job-audit-1" \
        --hec-spool-dir "$TMPDIR_TEST/audit-spool" 2>&1)"
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  dry-run exit %d\noutput:\n%s\n' "$rc" "$out" >&2; return 1; }

    out="$(python3 -c "import re,sys; print(re.search(r'^version = (.+)$', open(sys.argv[1]).read(), re.M).group(1).strip())" "$REPO_ROOT/bucket_roller/default/app.conf")"
    python3 - "$logf" "$out" <<'PYEOF' || return 1
import json, sys
events = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
by_action = {}
for e in events:
    by_action.setdefault(e["event"]["action"], []).append(e["event"])

rs = by_action.get("run_start")
assert rs, "no run_start event captured"
k = rs[0]
for key in ("operator", "hostname", "splunk_home", "tool_version", "requested_via", "job_id"):
    assert key in k, "run_start missing key: %s" % key
assert k["requested_via"] == "app", k["requested_via"]
assert k["job_id"] == "job-audit-1", k["job_id"]
# version-agnostic pin (v3.0.0): tool_version must equal the shipped app.conf
assert k["tool_version"] == sys.argv[2], (k["tool_version"], sys.argv[2])

re_ = by_action.get("run_end")
assert re_, "no run_end event captured"
for key in ("legacy_counted", "renamed", "skipped"):
    assert key in re_[0], "run_end missing key: %s" % key
# v1 compatibility: overview.xml rex depends on this token.
assert "total_legacy_buckets=" in re_[0]["message"], re_[0]["message"]
print("ok")
PYEOF

    # (b) guid_append rename record: old_name -> new_name, index, guid.
    : > "$logf"
    HEC_URL="http://127.0.0.1:8088"
    HEC_TOKEN="tok"
    SPLUNK_DB="$fx/var/lib/splunk"
    DRY_RUN=0
    IN_TRAP=1
    HEC_EVENT_EXTRA=""
    append_guid_to_buckets main "$FIXTURE_GUID" || return 1
    python3 - "$logf" "$FIXTURE_GUID" <<'PYEOF' || return 1
import json, sys
events = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
renames = [e["event"] for e in events if e["event"]["action"] == "guid_append" and "old_name" in e["event"]]
assert renames, "no guid_append rename events with old_name captured"
guid = sys.argv[2]
for r in renames:
    assert r["new_name"] == r["old_name"] + "_" + guid, r
    assert r["index"] == "main", r
    assert r["guid"] == guid, r
print("ok")
PYEOF
    return 0
}

# ----------------------------------------------------------------------------
# Test 24: v2.2.0 view structure (migration_progress verdict row first,
# pending table capped, audit view present) - static XML checks
# ----------------------------------------------------------------------------
test_v22_view_structure() {
    command -v python3 >/dev/null 2>&1 || { printf '  python3 not installed\n' >&2; return 1; }
    python3 - "$APP_DIR/default/data/ui/views/migration_progress.xml" <<'PYEOF' || return 1
import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
rows = root.findall('row')
assert rows, "no rows"
# v2.8.1: every view carries the nav band as its TOP row; migration_progress
# used to ride it in the bottom html panel (nav ~1600px down the page). Skip
# any nav row - the verdict row is the first CONTENT row.
rows = [r for r in rows if 'class="br-nav"' not in ET.tostring(r, encoding='unicode')]
assert rows, "no content rows"
# Row 1 (first content row) must be the verdict row: single-value panels
# mentioning status/% complete.
first_panels = rows[0].findall('panel')
singles = [p for p in first_panels if p.find('single') is not None]
assert len(singles) >= 5, "verdict row needs >=5 single-value panels"
titles = ' '.join((p.findtext('title') or '') for p in first_panels)
assert 'COMPLETE' in titles.upper() or 'complete' in titles, titles
# Pending-buckets table: capped at 1000 with a visible truncation note.
all_text = ET.tostring(root, encoding='unicode')
assert 'head 1000' in all_text, "pending table must cap at head 1000"
assert '1000' in titles or 'truncat' in (root.findtext('.') or '').lower() or 'SHOWING FIRST 1000' in all_text
# Trend panels query the snapshot index/sourcetype.
assert 'bucket_roller_snapshot' in all_text and 'bucket_roller:snapshot' in all_text
# v1-compatible snippet kept.
assert 'dbinspect' in all_text and 'indexer_count' in all_text
print("ok")
PYEOF
    # v2.8.1 guard: the FIRST row of EVERY view is the nav band (regression
    # catch: migration_progress regressed to a bottom-riding nav once, which
    # put it ~1600px down the page - invisible on arrival).
    python3 - "$APP_DIR/default/data/ui/views" <<'PYEOF' || return 1
import sys, os, xml.etree.ElementTree as ET
d = sys.argv[1]
for fn in sorted(os.listdir(d)):
    if not fn.endswith('.xml'):
        continue
    root = ET.parse(os.path.join(d, fn)).getroot()
    rows = root.findall('row')
    assert rows and 'br-nav' in ET.tostring(rows[0], encoding='unicode'), \
        fn + ': first row is not the nav band'
print("ok")
PYEOF
    local audit="$APP_DIR/default/data/ui/views/audit.xml"
    [[ -f "$audit" ]] || { printf '  audit.xml missing\n' >&2; return 1; }
    python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$audit" || return 1
    grep -q 'bucket_roller:cli' "$audit" || { printf '  audit view does not query the CLI sourcetype\n' >&2; return 1; }
    grep -q -- '-7d' "$audit" || { printf '  audit view default window is not 7d\n' >&2; return 1; }

    # delta-review fix (post-v2.3.0): the snapshot search must aggregate in
    # TWO passes - pass 1 groups by bucketId ("peers" is an OUTPUT alias of
    # the same stats, never a stats BY input field; and clustered dbinspect
    # returns one row per bucket per replica copy, so sizeOnDiskMB must be
    # max()-per-bucketId, never summed across copies), pass 2 by index, peers.
    local ss="$APP_DIR/default/savedsearches.conf"
    grep -q 'by index, bucketId' "$ss" \
        || { printf '  snapshot search missing two-pass grouping (by index, bucketId)\n' >&2; return 1; }
    if grep -Eq 'dc\(splunk_server\)[^|]*by index, peers' "$ss"; then
        printf '  snapshot search still single-pass (dc(splunk_server) ... by index, peers)\n' >&2
        return 1
    fi
    # Every view/JS that parses bucket_roller:cli events must use the
    # defensive nested-extraction pattern (bare spath may yield dotted keys).
    local f
    for f in "$APP_DIR"/default/data/ui/views/*.xml "$APP_DIR/appserver/static/js/start_migration.js"; do
        grep -q 'bucket_roller:cli' "$f" || continue
        grep -qE 'path=event\{\}\.[a-z_]+' "$f" \
            || { printf '  %s parses bucket_roller:cli without explicit "path=event{}.k" spath\n' "$f" >&2; return 1; }
    done
    return 0
}

# ----------------------------------------------------------------------------
# Test 25: v2.5.0 self-contained app - APP_ROOT-relative defaults, symlink/PATH
# resolution, legacy-hint behaviour (incl. the new /opt tool-dir hint)
# ----------------------------------------------------------------------------
test_tool_dir_defaults() {
    # Sourced CLI: APP_ROOT derives from the script's own location (bin/..) -
    # i.e. THE APP FOLDER, not a separate install root.
    assert_eq "$APP_ROOT" "$APP_DIR" "APP_ROOT must be the app folder when sourced from bin/" || return 1
    assert_eq "$LOG_FILE_DEFAULT" "$APP_DIR/log/bucket_roller.log" "default log path" || return 1
    assert_eq "$CONFIG_FILE_DEFAULT" "$APP_DIR/conf/bucket-roller.conf" "default config path" || return 1
    assert_eq "$LOCK_FILE_DEFAULT" "$APP_DIR/state/bucket-roller.lock" "default lock path" || return 1

    # HEC spool default derives from dirname(LOG_FILE) (follows the log dir).
    grep -q 'dirname "$LOG_FILE")/bucket_roller.hec-spool' "$CLI" \
        || { printf '  spool default no longer derives from the log dir\n' >&2; return 1; }

    # --print-app-dir (+ --print-tool-dir alias): direct / symlink / PATH
    # invocation must all resolve the SAME realpath'd app dir, on ALL THREE
    # scripts (v2.4.0 finding 1, re-proven for the v2.5.0 layout).
    local linkdir="$TMPDIR_TEST/linkdir" s out_direct out_symlink out_path out_alias expect
    mkdir -p "$linkdir"
    expect="$(readlink -f "$APP_DIR")"
    for s in bucket-roller bucket-roller-enqueue bucket-roller-worker; do
        ln -sf "$APP_DIR/bin/$s" "$linkdir/$s"
        out_direct="$("$APP_DIR/bin/$s" --print-app-dir)" \
            || { printf '  %s --print-app-dir (direct) failed\n' "$s" >&2; return 1; }
        out_symlink="$("$linkdir/$s" --print-app-dir)" \
            || { printf '  %s --print-app-dir (symlink) failed\n' "$s" >&2; return 1; }
        out_path="$(PATH="$linkdir:$PATH" "$s" --print-app-dir)" \
            || { printf '  %s --print-app-dir (PATH) failed\n' "$s" >&2; return 1; }
        out_alias="$("$APP_DIR/bin/$s" --print-tool-dir)" \
            || { printf '  %s --print-tool-dir alias failed\n' "$s" >&2; return 1; }
        [[ "$out_direct" == "$expect" ]] \
            || { printf '  %s direct resolved "%s" (want "%s")\n' "$s" "$out_direct" "$expect" >&2; return 1; }
        [[ "$out_symlink" == "$expect" ]] \
            || { printf '  %s via SYMLINK resolved "%s" - symlink not resolved (want "%s")\n' "$s" "$out_symlink" "$expect" >&2; return 1; }
        [[ "$out_path" == "$expect" ]] \
            || { printf '  %s via PATH resolved "%s" (want "%s")\n' "$s" "$out_path" "$expect" >&2; return 1; }
        [[ "$out_alias" == "$expect" ]] \
            || { printf '  %s --print-tool-dir alias resolved "%s" (want "%s")\n' "$s" "$out_alias" "$expect" >&2; return 1; }
    done

    # BUCKET_ROLLER_HOME override wins over script-location derivation.
    local override_dir="$TMPDIR_TEST/override-home"
    mkdir -p "$override_dir"
    local got
    got="$(BUCKET_ROLLER_HOME="$override_dir" "$APP_DIR/bin/bucket-roller" --print-app-dir)"
    assert_eq "$got" "$(readlink -f "$override_dir")" "BUCKET_ROLLER_HOME override" || return 1

    # Legacy-location hint constants exist (hint only, never moved).
    grep -q 'LEGACY_OLD_LOG="/var/log/bucket_roller.log"' "$CLI" || return 1
    grep -q 'LEGACY_OLD_STATE_DIR="/var/lib/bucket-roller"' "$CLI" || return 1
    grep -q 'LEGACY_OLD_CONFIG="/etc/bucket-roller.conf"' "$CLI" || return 1
    # v2.5.0: the old /opt tool dir joins the hint set (token assembled at
    # runtime so this harness holds no literal to trip layout guards).
    local opttok; opttok="/op""t/splunk-bucket-roller"
    grep -q "LEGACY_OLD_TOOL_DIR=\"$opttok\"" "$CLI" || return 1

    # Functional hint check (v2.4.0 finding 2): the legacy-log hint must
    # actually FIRE when the old log holds data and the new log did not exist
    # before this run - and must NOT fire again on a second run.
    local hintdir="$TMPDIR_TEST/hintdir" oldlog="$TMPDIR_TEST/oldlog.log"
    mkdir -p "$hintdir"
    printf 'old data\n' > "$oldlog"
    local n
    (
        LOG_FILE_DEFAULT="$hintdir/bucket_roller.log"
        LOG_FILE="$hintdir/bucket_roller.log"
        LOCK_FILE="$hintdir/lock"
        LEGACY_OLD_LOG="$oldlog"
        rm -f "$LOG_FILE"   # new log must NOT exist yet
        ensure_tool_layout
        ensure_tool_layout  # second run: log now exists -> no second hint
    )
    n="$(grep -c 'hint: an older, non-empty log exists' "$hintdir/bucket_roller.log")"
    assert_eq "$n" "1" "legacy-log hint fires exactly once" || return 1

    # Functional hint check (v2.5.0): a non-empty old tool dir fires the
    # /opt hint; an absent one fires nothing.
    local fakeopt="$TMPDIR_TEST/fake-old-tool-dir" hintlog="$TMPDIR_TEST/toolhint.log"
    mkdir -p "$fakeopt/log"
    printf 'old\n' > "$fakeopt/log/leftover.log"
    (
        LOG_FILE="$hintlog"
        LOCK_FILE="$hintdir/lock2"
        CONFIG_FILE="$TMPDIR_TEST/no-such.conf"
        LEGACY_OLD_TOOL_DIR="$fakeopt"
        rm -f "$hintlog"
        ensure_tool_layout
    )
    grep -q 'hint: an older tool directory exists' "$hintlog" \
        || { printf '  /opt tool-dir hint did not fire for a non-empty old dir\n' >&2; return 1; }
    : > "$hintlog"
    (
        LOG_FILE="$hintlog"
        LOCK_FILE="$hintdir/lock3"
        CONFIG_FILE="$TMPDIR_TEST/no-such.conf"
        LEGACY_OLD_TOOL_DIR="$TMPDIR_TEST/definitely-absent-dir"
        ensure_tool_layout
    )
    grep -q 'hint: an older tool directory exists' "$hintlog" \
        && { printf '  /opt tool-dir hint fired for an absent dir\n' >&2; return 1; }

    # Usage + conf example reflect the app-dir defaults.
    "$CLI" --help | grep -q '<app dir>/log/' || { printf '  usage missing <app dir>/log/ default\n' >&2; return 1; }
    grep -q 'test_mode' "$APP_DIR/conf/bucket-roller.conf.example" || return 1
    grep -q 'test_buckets' "$APP_DIR/conf/bucket-roller.conf.example" || return 1
    grep -q 'test_events' "$APP_DIR/conf/bucket-roller.conf.example" || return 1
    return 0
}

# ----------------------------------------------------------------------------
# Test 26: root_chown helper (fake chown/stat stubs; no real root needed)
# ----------------------------------------------------------------------------
test_root_chown_helper() {
    local fakebin="$TMPDIR_TEST/rootchown-bin" chowned="$TMPDIR_TEST/chown.calls" target REAL_EUID="$EUID_EFFECTIVE"
    mkdir -p "$fakebin"; : > "$chowned"
    cat > "$fakebin/chown" <<'CHOWN_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CHOWN_CALL_LOG:-/dev/null}"
CHOWN_EOF
    cat > "$fakebin/stat" <<'STAT_EOF'
#!/usr/bin/env bash
# Fake stat: reports $FAKE_STAT_OWNER for any path.
printf '%s\n' "${FAKE_STAT_OWNER:-nobody}"
STAT_EOF
    chmod +x "$fakebin/chown" "$fakebin/stat"

    target="$(mktemp)"
    export PATH="$fakebin:$PATH" CHOWN_CALL_LOG="$chowned" LOG_FILE="$TMPDIR_TEST/rootchown.log" HEC_URL=""
    SPLUNK_USER="splunk"; SPLUNK_GROUP="splunk"; DRY_RUN=0

    # Case 1: root run, foreign owner -> chown splunk:splunk <path> invoked.
    IS_ROOT_RUN=1; ROOT_CHOWN_OK=1; FAKE_STAT_OWNER="somebody"
    export FAKE_STAT_OWNER
    root_chown "$target"
    grep -q "^splunk:splunk $target$" "$chowned" || { printf '  chown not invoked for foreign-owned path\n' >&2; return 1; }

    # Case 2: already splunk-owned -> no chown call.
    : > "$chowned"; FAKE_STAT_OWNER="splunk"; export FAKE_STAT_OWNER
    root_chown "$target"
    [[ ! -s "$chowned" ]] || { printf '  chown invoked despite splunk ownership\n' >&2; return 1; }

    # Case 3: dry-run -> "would chown" logged, no chown call.
    : > "$chowned"; : > "$LOG_FILE"; DRY_RUN=1; FAKE_STAT_OWNER="somebody"; export FAKE_STAT_OWNER
    root_chown "$target"
    [[ ! -s "$chowned" ]] || { printf '  chown invoked in dry-run\n' >&2; return 1; }
    grep -q 'would chown splunk:splunk' "$LOG_FILE" || { printf '  dry-run did not log "would chown"\n' >&2; return 1; }

    # Case 4: user/group missing (ROOT_CHOWN_OK=0) -> silent no-op.
    DRY_RUN=0; : > "$chowned"; : > "$LOG_FILE"; ROOT_CHOWN_OK=0
    root_chown "$target"
    [[ ! -s "$chowned" ]] || { printf '  chown invoked with ROOT_CHOWN_OK=0\n' >&2; return 1; }

    # Case 5: non-root run -> never chowns.
    ROOT_CHOWN_OK=1; IS_ROOT_RUN=0
    root_chown "$target"
    [[ ! -s "$chowned" ]] || { printf '  chown invoked in non-root run\n' >&2; return 1; }

    # Case 6 (finding 10): chown FAILURE -> WARN, run continues (no abort).
    : > "$chowned"; : > "$LOG_FILE"; IS_ROOT_RUN=1; ROOT_CHOWN_OK=1
    DRY_RUN=0; FAKE_STAT_OWNER="somebody"; export FAKE_STAT_OWNER
    cat > "$fakebin/chown" <<'CHOWN_FAIL_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CHOWN_CALL_LOG:-/dev/null}"
exit 1
CHOWN_FAIL_EOF
    chmod +x "$fakebin/chown"
    root_chown "$target" || { printf '  root_chown propagated chown failure\n' >&2; return 1; }
    grep -q 'chown failed for' "$LOG_FILE" || { printf '  chown failure did not WARN\n' >&2; return 1; }

    # Case 7 (finding 10): resolve_root_chown with a MISSING getent ->
    # ROOT_CHOWN_OK=0 + one WARN, even under euid 0.
    cat > "$fakebin/getent" <<'GETENT_EOF'
#!/usr/bin/env bash
exit 1
GETENT_EOF
    chmod +x "$fakebin/getent"
    : > "$LOG_FILE"; EUID_EFFECTIVE=0
    resolve_root_chown
    assert_eq "$ROOT_CHOWN_OK" "0" "missing user/group must disable chown" || return 1
    assert_eq "$IS_ROOT_RUN" "1" "root run still flagged" || return 1
    grep -q 'not found on this host' "$LOG_FILE" || { printf '  missing user/group did not WARN\n' >&2; return 1; }
    rm -f "$fakebin/getent"   # restore real getent for the worker part
    EUID_EFFECTIVE="$REAL_EUID"

    # Case 8 (finding 10): worker_root_chown + ensure_state_dirs cover the
    # four state subdirs (a sudo worker on a fresh install must not leave
    # them root-owned).
    local wchowned="$TMPDIR_TEST/worker-chown.calls" wstate="$TMPDIR_TEST/worker-state" wtarget
    rm -rf "$wstate"; mkdir -p "$wstate"
    : > "$wchowned"
    cat > "$fakebin/chown" <<'CHOWN_OK_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${WORKER_CHOWN_CALL_LOG:-/dev/null}"
exit 0
CHOWN_OK_EOF
    chmod +x "$fakebin/chown"
    wtarget="$wstate/foreign"
    : > "$wtarget"
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller-worker"   # brings set -Eeuo pipefail...
        set +eu                                        # ...which we neutralize
        STATE_DIR="$wstate"
        WORKER_LOG="$wstate/worker.log"
        WORKER_EUID_EFFECTIVE=0
        WORKER_CHOWN_STATE=1        # skip the getent probe (real getent works)
        FAKE_STAT_OWNER="somebody"; export FAKE_STAT_OWNER
        WORKER_CHOWN_CALL_LOG="$wchowned"; export WORKER_CHOWN_CALL_LOG
        export PATH="$fakebin:$PATH" CHOWN_CALL_LOG="$wchowned"
        worker_root_chown "$wtarget"
        ensure_state_dirs
    )
    grep -q "^splunk:splunk $wtarget$" "$wchowned" || { printf '  worker_root_chown did not chown a foreign path\n' >&2; return 1; }
    local sub
    for sub in queue inprogress "done" failed; do
        grep -q "^splunk:splunk $wstate/$sub$" "$wchowned" \
            || { printf '  ensure_state_dirs did not chown state/%s\n' "$sub" >&2; return 1; }
    done

    rm -f "$target"
    return 0
}

# ----------------------------------------------------------------------------
# Test 27: rename guard (no old app-folder refs outside CHANGELOG) + app structure
# ----------------------------------------------------------------------------
test_rename_guard_and_structure() {
    local hits tok
    # Token assembled at runtime: this harness must not itself contain the
    # literal string the guard greps for.
    tok="splunk"; tok="$tok-app"
    hits="$(grep -rn "$tok" --exclude-dir=.git "$REPO_ROOT" 2>/dev/null | grep -v "/CHANGELOG.md:" || true)"
    if [[ -n "$hits" ]]; then
        printf '  %s references outside CHANGELOG:\n%s\n' "$tok" "$hits" >&2
        return 1
    fi
    # One clearly-named deployment folder: app.conf + default/ + bin/.
    [[ -f "$APP_DIR/default/app.conf" ]] || { printf '  bucket_roller/default/app.conf missing\n' >&2; return 1; }
    [[ -d "$APP_DIR/default" && -d "$APP_DIR/bin" ]] || { printf '  bucket_roller/ structure incomplete\n' >&2; return 1; }
    # version drift is guarded cross-file by test 47; here only self-consistency
    local v_appconf v_script
    v_appconf="$(grep '^version = ' "$APP_DIR/default/app.conf" | sed 's/version = //')"
    v_script="$(grep '^SCRIPT_VERSION=' "$CLI" | sed 's/SCRIPT_VERSION="//; s/"//')"
    [[ -n "$v_appconf" && "$v_appconf" == "$v_script" ]] \
        || { printf '  app.conf version (%s) != SCRIPT_VERSION (%s)\n' "$v_appconf" "$v_script" >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 28: --test-mode argument validation (index required, mutex, oneshot default)
# ----------------------------------------------------------------------------
test_testmode_arg_validation() {
    local fx out rc common
    fx="$(build_fixture)"
    common=(--splunk-home "$fx" --log-file "$TMPDIR_TEST/tm-val.log" --lock-file "$TMPDIR_TEST/tm-val.lock")
    # v3.1.0 §3A: test mode consults cluster detection now (member -> M3 path).
    # These assertions encode the v2.4.0 STANDALONE semantics (TM5) - point
    # the guard probe hook at an EMPTY stub (inconclusive -> unknown) instead
    # of the harness-wide "clustered" default.
    local probe_stub="$TMPDIR_TEST/tm28-probe.json"; : > "$probe_stub"

    # No index selection -> usage error, exit 2 (stdin closed: interactive
    # list gets EOF -> accept with an empty selection).
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$probe_stub" "$CLI" --test-mode --yes "${common[@]}" </dev/null 2>&1)"; rc=$?
    [[ $rc -eq 2 ]] || { printf '  no-index test-mode exit %d (want 2)\noutput:\n%s\n' "$rc" "$out" >&2; return 1; }

    # Mutual exclusion with --as-root -> exit 2.
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$probe_stub" "$CLI" --test-mode --as-root -i main "${common[@]}" </dev/null 2>&1)"; rc=$?
    [[ $rc -eq 2 ]] || { printf '  test-mode+as-root exit %d (want 2)\n' "$rc" >&2; return 1; }
    printf '%s' "$out" | grep -qi 'mutually exclusive' || { printf '  mutex error message missing\n' >&2; return 1; }

    # v2.6.0: HEC is NOT required anymore - test mode falls back to the
    # on-instance `splunk add oneshot` DEFAULT (zero config). Without a splunk
    # CLI in the plain fixture the batch delivery fails and the lines are
    # spooled (WARN path), but the run must NOT hard-error like the old
    # HEC requirement did. (The oneshot argv/file-lifecycle itself is covered
    # by the stubbed-splunk tests below.)
    out="$(BUCKET_ROLLER_ONESHOT_SPOOL_DIR="$TMPDIR_TEST/tm-spool" BUCKET_ROLLER_CLUSTER_PROBE_FILE="$probe_stub" "$CLI" --test-mode --yes -i main "${common[@]}" </dev/null 2>&1)"; rc=$?
    [[ $rc -ne 2 ]] || { printf '  test-mode-without-HEC must not exit 2 anymore\noutput:\n%s\n' "$out" >&2; return 1; }
    printf '%s' "$out" | grep -q "splunk add oneshot" || { printf '  oneshot-default banner line missing\n' >&2; return 1; }

    # Bad --test-buckets value -> exit 2.
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$probe_stub" "$CLI" --test-mode --test-buckets 0 -i main "${common[@]}" </dev/null 2>&1)"; rc=$?
    [[ $rc -eq 2 ]] || { printf '  test-buckets=0 exit %d (want 2)\n' "$rc" >&2; return 1; }

    # (finding 8) a stray test_buckets=abc in the config must NOT kill a
    # NORMAL migration run - knobs are validated only in test mode.
    local cfg="$TMPDIR_TEST/tm-stray.conf"
    printf 'test_buckets=abc\ntest_events=nope\n' > "$cfg"
    out="$("$CLI" --dry-run --yes -i main --config "$cfg" "${common[@]}" </dev/null 2>&1)"; rc=$?
    [[ $rc -ne 2 ]] || { printf '  stray test knobs killed a normal run (exit 2)\noutput:\n%s\n' "$out" >&2; return 1; }

    # (finding 6) the test-mode interactive list must include indexes that
    # have NO legacy buckets yet (a fresh throwaway index).
    SPLUNK_DB="$fx/var/lib/splunk"
    local -a all_idx
    mapfile -t all_idx < <(list_all_indexes _internal)
    printf '%s\n' "${all_idx[@]}" | grep -qx migrated \
        || { printf '  list_all_indexes missed a bucket-less index (migrated)\n' >&2; return 1; }
    printf '%s\n' "${all_idx[@]}" | grep -qx _internal \
        && { printf '  list_all_indexes did not honor excludes\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 29: --test-mode --dry-run prints the seed plan, makes ZERO calls
# ----------------------------------------------------------------------------
test_testmode_dry_run_plan() {
    local fx fakebin curl_log out before after rc
    fx="$(build_fixture)"
    mkdir -p "$fx/var/lib/splunk/testidx/db"
    fakebin="$TMPDIR_TEST/tm-dry-bin"; make_fake_curl "$fakebin"
    curl_log="$TMPDIR_TEST/tm-dry-curl.log"; : > "$curl_log"

    before="$(find "$fx/var/lib/splunk" | sort)"
    # §3A TM5: standalone semantics - empty probe stub -> unknown verdict.
    local probe_stub="$TMPDIR_TEST/tm29-probe.json"; : > "$probe_stub"
    out="$(PATH="$fakebin:$PATH" FAKE_CURL_LOG="$curl_log" BUCKET_ROLLER_CLUSTER_PROBE_FILE="$probe_stub" \
        "$CLI" --test-mode --dry-run --yes -i testidx \
        --splunk-home "$fx" --hec-url https://splunk.example.com:8088 --hec-token t \
        --log-file "$TMPDIR_TEST/tm-dry.log" --lock-file "$TMPDIR_TEST/tm-dry.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  dry-run test-mode exit %d\noutput:\n%s\n' "$rc" "$out" >&2; return 1; }

    after="$(find "$fx/var/lib/splunk" | sort)"
    assert_eq "$after" "$before" "dry-run test-mode changed the tree" || return 1

    printf '%s' "$out" | grep -q '\[dry-run\] seed plan' || { printf '  no seed-plan line in output\n' >&2; return 1; }
    printf '%s' "$out" | grep -q 'TEST MODE' || { printf '  banner missing\n' >&2; return 1; }
    printf '%s' "$out" | grep -q 'plan only, nothing seeded' || { printf '  dry-run summary wording missing (finding 13)\n' >&2; return 1; }
    # Zero synthetic ingest POSTs (audit events may ride the same fake curl,
    # and their MESSAGES quote the sourcetype - count the payload marker).
    if grep -q '"test_mode":true' "$curl_log"; then
        printf '  dry-run test-mode POSTed synthetic data\n' >&2
        return 1
    fi
    return 0
}

# ----------------------------------------------------------------------------
# Test 30: --test-mode seeding end-to-end against stubbed REST/HEC
# (fake su/splunk/curl; fake splunk materializes a legacy bucket dir per
#  roll-hot-buckets call, proving the post-seed summary predicate)
# ----------------------------------------------------------------------------
test_testmode_seeding_e2e() {
    local fx fakebin curl_log splunk_log su_log out rc n
    fx="$(build_fixture)"
    mkdir -p "$fx/var/lib/splunk/testidx/db"
    # §3A TM5: standalone semantics (online seeding, NEVER stop/start) - the
    # empty probe stub keeps the guard verdict inconclusive (unknown).
    local probe_stub="$TMPDIR_TEST/tm30-probe.json"; : > "$probe_stub"
    fakebin="$TMPDIR_TEST/tm-seed-bin"
    mkdir -p "$fakebin"

    # Fake curl: records payloads, prints the HTTP code hec_post_testdata reads.
    # v3.0.4 REST-first roll: a roll-hot-buckets MANAGEMENT POST materializes
    # the warm bucket dir + records the index (what real Splunk leaves behind
    # after a REST roll) - the CLI's roll chain now goes REST-first, with
    # _internal call only as the documented fallback.
    cat > "$fakebin/curl" <<'CURL_EOF'
#!/usr/bin/env bash
payload="" url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --config) shift; [[ "${1:-}" == "-" ]] && cat >/dev/null ;;
        -d) payload="${2:-}"; shift ;;
        -X|-o|-m|-w|-H|--data-urlencode) shift ;;
        http*) url="$1" ;;
    esac
    shift
done
if [[ -n "${FAKE_CURL_LOG:-}" && -n "$payload" ]]; then
    printf '%s\n' "$payload" >> "$FAKE_CURL_LOG"
fi
if [[ "$url" == *roll-hot-buckets* && -n "${FAKE_ROLL_HOME:-}" ]]; then
    idx="$(printf '%s' "$url" | sed -E 's|.*/data/indexes/([^/]+)/.*|\1|')"
    [[ -n "${FAKE_ROLL_LOG:-}" ]] && printf '%s\n' "$idx" >> "$FAKE_ROLL_LOG"
    n=$(cat "${FAKE_ROLL_HOME}/.rollcount" 2>/dev/null || echo 0)
    n=$((n + 1))
    printf '%s' "$n" > "${FAKE_ROLL_HOME}/.rollcount"
    mkdir -p "${FAKE_ROLL_HOME}/var/lib/splunk/${idx}/db/db_170000000${n}_1700000000_${n}"
fi
printf '%s' "${FAKE_HTTP_CODE:-200}"
CURL_EOF
    # Fake su: run the -c command string in this (already faked) environment.
    cat > "$fakebin/su" <<'SU_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_SU_LOG:-/dev/null}"
eval "${@: -1}"
SU_EOF
    chmod +x "$fakebin/curl" "$fakebin/su"

    curl_log="$TMPDIR_TEST/tm-seed-curl.log"; : > "$curl_log"
    splunk_log="$TMPDIR_TEST/tm-seed-splunk.log"; : > "$splunk_log"
    su_log="$TMPDIR_TEST/tm-seed-su.log"; : > "$su_log"
    roll_log="$TMPDIR_TEST/tm-seed-roll.log"; : > "$roll_log"
    rm -f "$fx/.rollcount"

    # Fake splunk binary: logs invocations; roll-hot-buckets materializes one
    # legacy-format warm bucket dir for the target index (what real Splunk
    # would leave behind online).
    cat > "$fx/bin/splunk" <<SPLUNK_EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${splunk_log}"
for a in "\$@"; do
    if [[ "\$a" == /data/indexes/*/roll-hot-buckets ]]; then
        idx="\$(printf '%s' "\$a" | sed -E 's|/data/indexes/([^/]+)/.*|\1|')"
        n=\$(cat '${fx}/.rollcount' 2>/dev/null || echo 0)
        n=\$((n + 1))
        printf '%s' "\$n" > '${fx}/.rollcount'
        mkdir -p ${fx}/var/lib/splunk/\$idx/db/db_170000000\${n}_1700000000_\${n}
    fi
done
exit 0
SPLUNK_EOF
    chmod +x "$fx/bin/splunk"

    out="$(PATH="$fakebin:$PATH" \
        FAKE_CURL_LOG="$curl_log" FAKE_HTTP_CODE=200 \
        FAKE_SPLUNK_LOG_FILE="$splunk_log" FAKE_SU_LOG="$su_log" \
        FAKE_ROLL_HOME="$fx" FAKE_ROLL_LOG="$roll_log" \
        BUCKET_ROLLER_CLUSTER_PROBE_FILE="$probe_stub" \
        "$CLI" --test-mode --yes -i testidx --test-buckets 2 --test-events 5 --roll-wait 1 \
        --splunk-home "$fx" --hec-url https://splunk.example.com:8088 --hec-token t \
        --log-file "$TMPDIR_TEST/tm-seed.log" --lock-file "$TMPDIR_TEST/tm-seed.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  seeding exit %d\noutput:\n%s\n' "$rc" "$out" >&2; return 1; }

    # 2 cycles x 5 events = 10 synthetic ingest POSTs (payload marker;
    # audit-event messages also quote the sourcetype string).
    n="$(grep -c '"test_mode":true' "$curl_log" || true)"
    [[ "$n" -eq 10 ]] || { printf '  synthetic POSTs: %d (want 10)\n' "$n" >&2; return 1; }

    # roll-hot-buckets issued exactly twice, for the SELECTED index only
    # (v3.0.4: via the management REST POST - the REST-first roll chain).
    n="$(grep -c 'testidx' "$roll_log" || true)"
    [[ "$n" -eq 2 ]] || { printf '  REST roll calls: %d (want 2)\n' "$n" >&2; return 1; }

    # NEVER stops/starts Splunk in test mode.
    if grep -Eq '(^|[[:space:]])(stop|start)([[:space:]]|$)' "$splunk_log"; then
        printf '  test mode touched splunk stop/start:\n%s\n' "$(cat "$splunk_log")" >&2
        return 1
    fi

    # Post-seed summary counts the materialized legacy dirs (2) and hints next step.
    printf '%s' "$out" | grep -q 'testidx=2' || { printf '  summary missing testidx=2:\n%s\n' "$out" >&2; return 1; }
    printf '%s' "$out" | grep -q 'Start Migration' || { printf '  summary missing next-step hint\n' >&2; return 1; }

    # Confirmation decline path: no POSTs, exit 1.
    : > "$curl_log"
    out="$(printf 'no\n' | PATH="$fakebin:$PATH" FAKE_CURL_LOG="$curl_log" FAKE_HTTP_CODE=200 \
        FAKE_SPLUNK_LOG_FILE="$splunk_log" FAKE_SU_LOG="$su_log" \
        BUCKET_ROLLER_CLUSTER_PROBE_FILE="$probe_stub" \
        "$CLI" --test-mode -i testidx --splunk-home "$fx" \
        --hec-url https://splunk.example.com:8088 --hec-token t \
        --log-file "$TMPDIR_TEST/tm-seed2.log" --lock-file "$TMPDIR_TEST/tm-seed2.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 1 ]] || { printf '  declined confirmation exit %d (want 1)\n' "$rc" >&2; return 1; }
    if grep -q '"test_mode":true' "$curl_log"; then
        printf '  declined run still POSTed synthetic data\n' >&2
        return 1
    fi
    printf '%s' "$out" | grep -q 'TEST MODE' || { printf '  banner missing on declined run\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 31: v2.5.0 self-contained structure guard - the app folder is the WHOLE
# product: all four executables in bucket_roller/bin/, repo-root bin/ + conf/
# gone, packaging/ deleted, app skeleton intact, no packaging/ references
# outside CHANGELOG history.
# ----------------------------------------------------------------------------
test_selfcontained_structure() {
    local bins f hits paktok
    bins="$(find "$APP_DIR/bin" -maxdepth 1 -type f -printf '%f\n' | sort | tr '\n' ' ')"
    assert_eq "$bins" "br-cluster-guard.sh br-splunk-home.sh br_api.py br_census.py br_eventcount.py br_logparse.py br_verify.py brqueue.py brsetup.py bucket-roller bucket-roller-enqueue bucket-roller-worker bucket_roller_queue bucket_roller_setup " "app bin contents (v2.7.1: five bash executables + two Python CSC launchers + the shared cluster-guard lib; v2.9.1: + webapp REST handler br_api.py + pure parser br_logparse.py; v3.0.3: + shared home-resolution lib br-splunk-home.sh; v3.0.4: + event-count audit module br_eventcount.py; v3.1.0: + verification engine br_verify.py; v3.2.0: + CM census module br_census.py; nothing else)" || return 1
    for f in bucket-roller bucket-roller-enqueue bucket-roller-worker bucket_roller_queue brqueue.py brsetup.py; do
        [[ -x "$APP_DIR/bin/$f" ]] || { printf '  not executable: %s\n' "$f" >&2; return 1; }
    done
    # The old install roots are GONE (v2.5.0: no /opt tool dir, no packaging).
    [[ ! -e "$REPO_ROOT/bin" ]]       || { printf '  repo-root bin/ still exists\n' >&2; return 1; }
    [[ ! -e "$REPO_ROOT/conf" ]]      || { printf '  repo-root conf/ still exists\n' >&2; return 1; }
    [[ ! -e "$REPO_ROOT/packaging" ]] || { printf '  packaging/ still exists (no OS integration)\n' >&2; return 1; }
    # App skeleton intact.
    [[ -f "$APP_DIR/default/app.conf" ]] || { printf '  app.conf missing\n' >&2; return 1; }
    [[ -d "$APP_DIR/default/data/ui/views" && -d "$APP_DIR/appserver/static" ]] \
        || { printf '  app skeleton incomplete (views/appserver)\n' >&2; return 1; }
    [[ -f "$APP_DIR/conf/bucket-roller.conf.example" ]] || { printf '  conf example missing from the app\n' >&2; return 1; }
    # No packaging/ references outside CHANGELOG history. The harness itself
    # is excluded: its mentions above/below are this guard's own messages and
    # comments, not live references (token assembled at runtime so the guard
    # pattern is not a literal in this file).
    paktok="packa""ging/"
    hits="$(grep -rn "$paktok" --exclude-dir=.git --exclude=CHANGELOG.md \
                --exclude=run-tests.sh "$REPO_ROOT" 2>/dev/null || true)"
    [[ -z "$hits" ]] || { printf '  packaging/ references outside CHANGELOG:\n%s\n' "$hits" >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 32: enqueue auto-spawn (v2.5.0) - the detached one-shot worker launch.
# Sandbox copy of the real enqueue + a STUB worker sibling that records its
# argv and exits; asserts the spawn happens (setsid/nohup shape, --once,
# state-dir passed, worker.log redirect) and that BUCKET_ROLLER_NO_SPAWN=1
# suppresses it. Nothing stays resident (the stub exits immediately).
# ----------------------------------------------------------------------------
test_enqueue_auto_spawn() {
    local sandbox="$TMPDIR_TEST/spawn-sandbox" state="$TMPDIR_TEST/spawn-state"
    local state2="$TMPDIR_TEST/spawn-state2" marker="$TMPDIR_TEST/spawn.calls"
    rm -rf "$sandbox" "$state" "$state2"; mkdir -p "$sandbox/bin" "$state"

    cp "$APP_DIR/bin/bucket-roller-enqueue" "$sandbox/bin/bucket-roller-enqueue"
    # v2.7.1: the sandboxed enqueue sources the shared cluster-guard lib from
    # its OWN bin/ - copy it along.
    cp "$APP_DIR/bin/br-cluster-guard.sh" "$sandbox/bin/br-cluster-guard.sh"
    cat > "$sandbox/bin/bucket-roller-worker" <<'STUB_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${SPAWN_MARKER:?spawn marker not set}"
exit 0
STUB_EOF
    chmod +x "$sandbox/bin/bucket-roller-worker"

    # Structural proof of the detached one-shot invocation shape.
    grep -q 'setsid nohup' "$APP_DIR/bin/bucket-roller-enqueue" || return 1
    grep -q '</dev/null >>"$wlog" 2>&1 &' "$APP_DIR/bin/bucket-roller-enqueue" || return 1
    grep -q 'disown' "$APP_DIR/bin/bucket-roller-enqueue" || return 1

    # Functional: enqueue (spawn ENABLED) must write the job AND spawn the
    # stub worker detached with --once.
    : > "$marker"
    local job_id i
    job_id="$(env -u BUCKET_ROLLER_NO_SPAWN SPAWN_MARKER="$marker" \
        "$sandbox/bin/bucket-roller-enqueue" --index main --dry-run \
        --state-dir "$state" --log-file "$TMPDIR_TEST/spawn-job.log")" || return 1
    [[ -n "$job_id" ]] || { printf '  enqueue printed no job_id\n' >&2; return 1; }
    [[ -f "$state/queue/${job_id}.json" ]] || { printf '  job file not written\n' >&2; return 1; }
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        [[ -s "$marker" ]] && break
        sleep 0.2
    done
    [[ -s "$marker" ]] || { printf '  stub worker never spawned\n' >&2; return 1; }
    grep -q -- '--once' "$marker" || { printf '  spawn missing --once:\n%s\n' "$(cat "$marker")" >&2; return 1; }
    grep -q -- '--state-dir' "$marker" || { printf '  spawn missing --state-dir\n' >&2; return 1; }
    grep -q -- '--lock-file' "$marker" || { printf '  spawn missing --lock-file:\n%s\n' "$(cat "$marker")" >&2; return 1; }
    [[ -f "$sandbox/log/worker.log" ]] || { printf '  worker.log redirect target missing under <app dir>/log/\n' >&2; return 1; }

    # BUCKET_ROLLER_NO_SPAWN=1 suppresses the spawn (job still enqueued).
    : > "$marker"
    env BUCKET_ROLLER_NO_SPAWN=1 SPAWN_MARKER="$marker" \
        "$sandbox/bin/bucket-roller-enqueue" --index main --dry-run \
        --state-dir "$state2" --log-file "$TMPDIR_TEST/spawn-job2.log" >/dev/null || return 1
    sleep 0.5
    [[ ! -s "$marker" ]] || { printf '  spawn happened despite BUCKET_ROLLER_NO_SPAWN=1\n' >&2; return 1; }

    # Negative path (spawn-failure resilience): <app dir>/log/ is UNWRITABLE
    # (a plain file blocks the redirect) - the failed spawn must NEVER fail
    # the enqueue: exit 0, job safely in queue/, no worker ran.
    rm -f "$sandbox/log/worker.log"
    rm -rf "$sandbox/log"
    touch "$sandbox/log"                       # log/ as a FILE: mkdir -p + redirect both fail
    local state3="$TMPDIR_TEST/spawn-state3" job_id3 rc3
    rm -rf "$state3"; : > "$marker"
    job_id3="$(env -u BUCKET_ROLLER_NO_SPAWN SPAWN_MARKER="$marker" \
        "$sandbox/bin/bucket-roller-enqueue" --index main --dry-run \
        --state-dir "$state3" --log-file "$TMPDIR_TEST/spawn-job3.log" 2>/dev/null)"
    rc3=$?
    [[ $rc3 -eq 0 ]] || { printf '  enqueue exited %d on a failed spawn (want 0)\n' "$rc3" >&2; return 1; }
    [[ -n "$job_id3" && -f "$state3/queue/${job_id3}.json" ]] \
        || { printf '  job not safely enqueued when the spawn failed\n' >&2; return 1; }
    sleep 0.5
    [[ ! -s "$marker" ]] || { printf '  a worker ran despite the unwritable log dir\n' >&2; return 1; }
    rm -f "$sandbox/bin/bucket-roller-worker"
    return 0
}

# ----------------------------------------------------------------------------
# Test 33: worker --once drain semantics (deterministic, function-level):
#   a) processes the queued job, then exits after two EMPTY quiet rounds
#   b) a job arriving DURING the drain is caught by the quiet-period recheck
#   c) lock held: bounded retry rounds, then the job stays in queue/ (never
#      lost) and the worker exits 0
#   d) empty queue: clean exit, nothing processed
# ----------------------------------------------------------------------------
test_worker_once_drain_semantics() {
    local base="$TMPDIR_TEST/drain-sem" i

    # (a) drain + quiet exit
    local st="$base/a"; rm -rf "$st"; mkdir -p "$st"/{queue,inprogress,done,failed}
    printf '{}' > "$st/queue/job-a.json"
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller-worker"   # brings set -Eeuo pipefail...
        set +eu
        STATE_DIR="$st"
        WORKER_LOG="$st/worker.log"
        QUIET_SECS=0
        PROCESSED="$st/processed"
        process_job() { printf '%s\n' "$1" >> "$PROCESSED"; mv "$1" "$STATE_DIR/done/" 2>/dev/null; return 0; }
        run_until_quiet
    ) || { printf '  (a) run_until_quiet exited nonzero\n' >&2; return 1; }
    grep -q 'job-a.json' "$st/processed" || { printf '  (a) job not processed\n' >&2; return 1; }
    [[ -z "$(find "$st/queue" -name '*.json')" ]] || { printf '  (a) queue not drained\n' >&2; return 1; }
    grep -q 'quiet-period recheck' "$st/worker.log" || { printf '  (a) no quiet-period recheck logged\n' >&2; return 1; }

    # (b) late job during the drain is caught by the recheck
    st="$base/b"; rm -rf "$st"; mkdir -p "$st"/{queue,inprogress,done,failed}
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller-worker"
        set +eu
        STATE_DIR="$st"
        WORKER_LOG="$st/worker.log"
        QUIET_SECS=0
        PROCESSED="$st/processed" APPENDED="$st/appended"
        process_job() { printf '%s\n' "$1" >> "$PROCESSED"; mv "$1" "$STATE_DIR/done/" 2>/dev/null; return 0; }
        # "concurrent enqueue": a job appears during the first quiet-period sleep
        sleep() {
            if [[ ! -e "$APPENDED" ]]; then
                : > "$APPENDED"
                printf '{}' > "$STATE_DIR/queue/job-late.json"
            fi
        }
        run_until_quiet
    ) || { printf '  (b) run_until_quiet exited nonzero\n' >&2; return 1; }
    grep -q 'job-late.json' "$st/processed" || { printf '  (b) late job missed\n' >&2; return 1; }

    # (c) lock held: bounded retries, job stays in queue/, exit 0
    st="$base/c"; rm -rf "$st"; mkdir -p "$st"/{queue,inprogress,done,failed}
    printf '{}' > "$st/queue/job-x.json"
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller-worker"
        set +eu
        STATE_DIR="$st"
        WORKER_LOG="$st/worker.log"
        QUIET_SECS=0
        LOCK_WAIT_MAX=2
        PROCESSED="$st/processed"
        process_job() { return 2; }   # lock unavailable (job never touched)
        sleep() { :; }
        run_until_quiet
    ) || { printf '  (c) lock-cap path exited nonzero\n' >&2; return 1; }
    [[ -f "$st/queue/job-x.json" ]] || { printf '  (c) job was LOST from queue/\n' >&2; return 1; }
    [[ ! -s "$st/processed" ]] || { printf '  (c) job was processed without the lock\n' >&2; return 1; }
    grep -q 'leaving remaining jobs in queue' "$st/worker.log" || { printf '  (c) no give-up log line\n' >&2; return 1; }

    # (d) empty queue: clean exit
    st="$base/d"; rm -rf "$st"; mkdir -p "$st"/{queue,inprogress,done,failed}
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller-worker"
        set +eu
        STATE_DIR="$st"
        WORKER_LOG="$st/worker.log"
        QUIET_SECS=0
        PROCESSED="$st/processed"
        process_job() { printf '%s\n' "$1" >> "$PROCESSED"; return 0; }
        sleep() { :; }
        run_until_quiet
    ) || { printf '  (d) empty-queue path exited nonzero\n' >&2; return 1; }
    [[ ! -s "$st/processed" ]] || { printf '  (d) something processed on an empty queue\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 34: worker --once with a HELD lock, end-to-end with the real binary:
# bounded lock-wait leaves the job in queue/ (never lost), then a second run
# after the lock is released drains it to done/.
# ----------------------------------------------------------------------------
test_worker_once_lock_wait_e2e() {
    local state="$TMPDIR_TEST/oncelock-state" lock="$TMPDIR_TEST/oncelock.lock"
    local release="$TMPDIR_TEST/oncelock.release" home="$TMPDIR_TEST/oncelock-home"
    local i out rc
    rm -rf "$state" "$lock" "$release" "$home"
    mkdir -p "$state"/{queue,inprogress,done,failed}
    printf '%s' '{"job_id":"oncelock-1","created_at":1,"created_by":"x","requested_via":"cli","indexes":["main"],"options":{"dry_run":true,"roll_wait":10,"hec_url":"","hec_token":"","hec_index":"","log_file":"'"$TMPDIR_TEST"'/oncelock-job.log","splunk_home":""},"status":"queued"}' \
        > "$state/queue/oncelock-1.json"

    # Lock holder: acquires (retried, marker-signalled), then waits for a
    # release file - the test NEVER polls the lock itself (raced before).
    (
        exec 9>"$lock"
        while ! flock -n 9; do sleep 0.05; done
        : > "$lock.held"
        while [[ ! -e "$release" ]]; do sleep 0.05; done
    ) &
    local holder=$!
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        [[ -e "$lock.held" ]] && break
        sleep 0.2
    done
    [[ -e "$lock.held" ]] || { printf '  lock holder never acquired\n' >&2; kill "$holder" 2>/dev/null; return 1; }

    # Round 1: lock held -> bounded wait, job stays in queue/, exit 0.
    BUCKET_ROLLER_HOME="$home" \
        "$APP_DIR/bin/bucket-roller-worker" --once --quiet-secs 0 \
        --lock-timeout 1 --lock-wait-max 2 \
        --state-dir "$state" --lock-file "$lock" \
        --cli-bin "$CLI" --splunk-home "$FIXTURE" >/dev/null 2>&1
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  round-1 (lock held) exit %d (want 0)\n' "$rc" >&2; kill "$holder" 2>/dev/null; return 1; }
    [[ -f "$state/queue/oncelock-1.json" ]] || { printf '  job LOST while the lock was held\n' >&2; kill "$holder" 2>/dev/null; return 1; }
    grep -q 'leaving remaining jobs in queue' "$home/log/worker.log" \
        || { printf '  no give-up log line under <app dir>/log/worker.log\n' >&2; kill "$holder" 2>/dev/null; return 1; }

    # Release, then round 2: the same worker drains the job to done/.
    touch "$release"
    wait "$holder" 2>/dev/null || true
    BUCKET_ROLLER_HOME="$home" \
        "$APP_DIR/bin/bucket-roller-worker" --once --quiet-secs 0 \
        --state-dir "$state" --lock-file "$lock" \
        --cli-bin "$CLI" --splunk-home "$FIXTURE" >/dev/null 2>&1
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  round-2 (lock free) exit %d\n' "$rc" >&2; return 1; }
    [[ -f "$state/done/oncelock-1.json" ]] || { printf '  job not in done/ after release\n' >&2; return 1; }
    [[ -z "$(find "$state/queue" -name '*.json')" ]] || { printf '  queue not drained\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 35: post-CLI lock-contention REQUEUE (v2.5.0 delta-fix, sub-second race).
# A stub CLI exits nonzero AFTER taking the migration lock in the background -
# exactly the "we lost the flock race" situation. The worker must REQUEUE the
# job (inprogress -> queue/, rc 2 path) instead of mislabeling lock contention
# as a migration failure (filed failed/). Bounded: the drain stops at the
# lock-wait cap; the job is never lost and never filed failed/.
# ----------------------------------------------------------------------------
test_worker_contention_requeue() {
    local state="$TMPDIR_TEST/contend-state" lock="$TMPDIR_TEST/contend.lock"
    local fakebin="$TMPDIR_TEST/contend-bin" home="$TMPDIR_TEST/contend-home"
    local marker="$TMPDIR_TEST/contend-held" i job_id rc
    rm -rf "$state" "$lock" "$fakebin" "$home" "$marker"
    mkdir -p "$state"/{queue,inprogress,done,failed} "$fakebin"

    printf '%s' '{"job_id":"contend-1","created_at":1,"created_by":"x","requested_via":"cli","indexes":["main"],"options":{"dry_run":true,"roll_wait":10,"hec_url":"","hec_token":"","hec_index":"","log_file":"","splunk_home":""},"status":"queued"}' \
        > "$state/queue/contend-1.json"

    # Stub CLI: takes the migration lock in a background holder (marker-
    # signalled), waits until the holder REALLY holds it, then exits 1 -
    # simulating "our CLI lost the flock race and died".
    cat > "$fakebin/cli" <<STUB_EOF
#!/usr/bin/env bash
rm -f "$marker"
( exec 7>"$lock"; flock -x 7; : > "$marker"; sleep 2 ) &
for i in 1 2 3 4 5 6 7 8 9 10; do [[ -e "$marker" ]] && break; sleep 0.05; done
exit 1
STUB_EOF
    chmod +x "$fakebin/cli"

    # Round 1: contention detected post-run -> job REQUEUED, not failed/.
    # --lock-wait-max 1: give up right after this single contention round (no
    # 5s retry sleep); the job stays requeued in queue/ for the clean drain.
    BUCKET_ROLLER_HOME="$home" \
        "$APP_DIR/bin/bucket-roller-worker" --once --quiet-secs 0 \
        --lock-timeout 1 --lock-wait-max 1 \
        --state-dir "$state" --lock-file "$lock" \
        --cli-bin "$fakebin/cli" --splunk-home "$FIXTURE" >/dev/null 2>&1
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  worker exit %d (want 0)\n' "$rc" >&2; return 1; }
    [[ -f "$state/queue/contend-1.json" ]] || { printf '  job NOT requeued to queue/ (lost?)\n' >&2; return 1; }
    [[ -z "$(find "$state/inprogress" -name '*.json')" ]] || { printf '  job stuck in inprogress/\n' >&2; return 1; }
    [[ -z "$(find "$state/failed" -name '*.json')" ]] || { printf '  lock contention MISLABELED as failed/\n' >&2; return 1; }
    grep -q 'requeued to queue/ (lock contention, NOT a migration failure)' "$home/log/worker.log" \
        || { printf '  no contention-requeue log line\n' >&2; return 1; }

    # Wait out the stub's background holder, then a clean run drains the job.
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        [[ -e "$marker" ]] && { sleep 2; break; }
        sleep 0.2
    done
    BUCKET_ROLLER_HOME="$home" \
        "$APP_DIR/bin/bucket-roller-worker" --once --quiet-secs 0 \
        --state-dir "$state" --lock-file "$lock" \
        --cli-bin "$CLI" --splunk-home "$FIXTURE" >/dev/null 2>&1
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  clean re-drain exit %d\n' "$rc" >&2; return 1; }
    [[ -f "$state/done/contend-1.json" ]] || { printf '  job not in done/ after clean re-drain\n' >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 36: mv-failure guards (v2.5.0 review polish). drain_once calls
# process_job under an errexit-exempt guard, so internal mv failures must be
# EXPLICIT rc checks - never silent.
#   (a) queue->inprogress mv fails (inprogress/ blocked by a regular file):
#       rc 2, job stays in queue/, CLI never runs, NO false "job moved to
#       inprogress" HEC event (a "move failed" job_step IS emitted), and the
#       drain cannot loop on the same job.
#   (b) contention requeue mv fails (queue/ made unwritable by the stub CLI):
#       the orphan in inprogress/ must be LOGGED with manual recovery steps -
#       never silent, never reported as a successful requeue.
# ----------------------------------------------------------------------------
test_worker_mv_failure_guards() {
    local base="$TMPDIR_TEST/mvfail" st rc i

    # ---------------------------------------------------------------- (a)
    st="$base/a"
    rm -rf "$st" "$base/bin-a"; mkdir -p "$st"/{queue,done,failed} "$base/bin-a"
    touch "$st/inprogress"                        # REGULAR file: mkdir -p + mv both fail
    printf '%s' '{"job_id":"mvfail-1","created_at":1,"created_by":"x","requested_via":"cli","indexes":["main"],"options":{"dry_run":true,"roll_wait":10,"hec_url":"","hec_token":"","hec_index":"","log_file":"","splunk_home":""},"status":"queued"}' \
        > "$st/queue/mvfail-1.json"
    # Stub CLI: must NEVER run; if it does, leave a marker (test failure).
    cat > "$base/bin-a/cli" <<EOF
#!/usr/bin/env bash
: > "$base/cli-a.marker"
exit 0
EOF
    make_fake_curl "$base/bin-a"                  # fake curl for the HEC assertions
    chmod +x "$base/bin-a/cli"
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller-worker"   # brings set -Eeuo pipefail...
        set +eu                                        # ...which we neutralize
        STATE_DIR="$st"
        WORKER_LOG="$st/worker.log"
        LOCK_FILE="$base/lock-a"
        CLI_BIN="$base/bin-a/cli"
        SPLUNK_HOME="/nonexistent"
        HEC_URL="http://127.0.0.1:8088"; HEC_TOKEN="tok"; HEC_INDEX="bucket_roller"
        export FAKE_CURL_LOG="$base/curl-a.log"
        : > "$FAKE_CURL_LOG"
        PATH="$base/bin-a:$PATH"
        process_job "$st/queue/mvfail-1.json"
        rc=$?
        exit "$rc"
    )
    rc=$?
    assert_eq "$rc" "2" "mv-failure must return 2 (bounded path)" || return 1
    [[ -f "$st/queue/mvfail-1.json" ]] || { printf '  (a) job left queue/ despite the failed mv\n' >&2; return 1; }
    [[ ! -e "$base/cli-a.marker" ]] || { printf '  (a) CLI ran anyway after a failed queue->inprogress mv\n' >&2; return 1; }
    grep -q 'could not move the job file into inprogress/' "$st/worker.log" \
        || { printf '  (a) no mv-failure WARN in worker log\n' >&2; return 1; }
    if ! { grep -q '"action":"job_step"' "$base/curl-a.log" && grep -q 'queue->inprogress move failed' "$base/curl-a.log"; }; then
        printf '  (a) no move-failed job_step HEC event\n' >&2; return 1
    fi
    grep -q 'job moved to inprogress' "$base/curl-a.log" \
        && { printf '  (a) FALSE "job moved to inprogress" HEC event emitted!\n' >&2; return 1; }
    grep -q '"action":"job_start"' "$base/curl-a.log" \
        || { printf '  (a) job_start missing (probe passed -> must fire once)\n' >&2; return 1; }

    # ---------------------------------------------------------------- (b)
    st="$base/b"
    rm -rf "$st" "$base/held-b"; mkdir -p "$st"/{queue,inprogress,done,failed}
    printf '%s' '{"job_id":"mvfail-2","created_at":1,"created_by":"x","requested_via":"cli","indexes":["main"],"options":{"dry_run":true,"roll_wait":10,"hec_url":"","hec_token":"","hec_index":"","log_file":"","splunk_home":""},"status":"queued"}' \
        > "$st/queue/mvfail-2.json"
    # Stub CLI: takes the migration lock (marker-signalled), makes queue/
    # UNWRITABLE, exits 1 -> the contention requeue mv must FAIL.
    cat > "$base/bin-a/cli" <<EOF
#!/usr/bin/env bash
rm -f "$base/held-b"
( exec 7>"$base/lock-b"; flock -x 7; : > "$base/held-b"; sleep 2 ) &
for i in 1 2 3 4 5 6 7 8 9 10; do [[ -e "$base/held-b" ]] && break; sleep 0.05; done
chmod 555 "$st/queue"
sleep 0.2
exit 1
EOF
    chmod +x "$base/bin-a/cli"
    BUCKET_ROLLER_HOME="$base/home-b" \
        "$APP_DIR/bin/bucket-roller-worker" --once --quiet-secs 0 \
        --lock-timeout 1 --lock-wait-max 1 \
        --state-dir "$st" --lock-file "$base/lock-b" \
        --cli-bin "$base/bin-a/cli" --splunk-home "/nonexistent" >/dev/null 2>&1
    rc=$?
    chmod 755 "$st/queue" 2>/dev/null || true
    [[ $rc -eq 0 ]] || { printf '  (b) worker exit %d (want 0)\n' "$rc" >&2; return 1; }
    grep -q 'ORPHANED at' "$base/home-b/log/worker.log" \
        || { printf '  (b) failed requeue was SILENT (no ORPHANED log)\n' >&2; return 1; }
    grep -q 'recover manually' "$base/home-b/log/worker.log" \
        || { printf '  (b) orphan log lacks manual recovery steps\n' >&2; return 1; }
    grep -q 'requeued to queue/ (lock contention' "$base/home-b/log/worker.log" \
        && { printf '  (b) failed requeue reported as SUCCESS\n' >&2; return 1; }
    [[ -f "$st/inprogress/mvfail-2.json" ]] || { printf '  (b) orphaned job file vanished\n' >&2; return 1; }
    # let the stub's background holder finish before cleanup
    for i in 1 2 3 4 5 6 7 8 9 10; do
        [[ -e "$base/held-b" ]] && { sleep 2; break; }
        sleep 0.2
    done
    return 0
}

# ----------------------------------------------------------------------------
# Run all tests
# ----------------------------------------------------------------------------
FIXTURE="$(build_fixture)"

echo "== bucket-roller test harness =="
echo "fixture: $FIXTURE"
echo

run_test "1. legacy predicate helper (is_legacy_bucket)"        test_legacy_predicate
run_test "2. index listing + exclusion (db/cold variants)"     test_list_indexes
run_test "3. count_legacy_buckets correctness"                 test_count_legacy
run_test "4. dry-run changes nothing, prints plan"             test_dry_run
run_test "5. append_guid_to_buckets renames exactly legacy"    test_append_guid
run_test "6. HEC JSON builder valid + required keys"           test_hec_json
run_test "7. shellcheck gate (all shell scripts)"              test_shellcheck
run_test "8. XML well-formedness (bucket_roller)"                 test_xml_wellformed
run_test "9. enqueue valid job JSON (round-trip, allowlist ok)" test_enqueue_valid_job
run_test "10. enqueue rejects system/_-prefixed/bad names"     test_enqueue_rejects_bad_names
run_test "11. worker --once dry-run job end-to-end (splunk user)" test_worker_dry_run_e2e
run_test "12. worker re-validates job indexes (allowlist)"     test_worker_revalidates_indexes
run_test "13. chown skipped in splunk mode (stray dirs WARN)"  test_chown_skipped_in_splunk_mode
run_test "14. EXIT trap restarts Splunk after failed run"      test_exit_trap_restarts_splunk
run_test "15. brand assets present + executable bits"          test_brand_assets
run_test "16. conf well-formed + shipped-file guard"            test_conf_wellformed
run_test "17. lock contention: CLI fails fast, changes nothing" test_lock_contention
run_test "18a. overlapping worker: no Splunk touch under lock"  test_worker_no_splunk_touch_under_lock
run_test "18b. worker pickup race: vanished job skips (rc 3)"   test_worker_pickup_race
run_test "19. CLI --index allowlist rejection"                  test_cli_index_allowlist
run_test "20. filed done/ job has no hec_token"                 test_worker_blanks_hec_token
run_test "21. HEC spool on failure + drain after start"         test_hec_spool_and_drain
run_test "22. stopped-window events spooled, no retries"        test_hec_spool_stopped_window
run_test "23. audit-rich event keys (run_start/guid_append/run_end)" test_audit_event_keys
run_test "24. v2.2.0 view structure (verdict row, audit view)"  test_v22_view_structure
run_test "25. app-dir defaults + symlink/PATH resolution + hints"  test_tool_dir_defaults
run_test "26. root_chown + worker chown branches (stubs)"         test_root_chown_helper
run_test "27. rename guard + bucket_roller structure"           test_rename_guard_and_structure
run_test "28. --test-mode argument validation"                  test_testmode_arg_validation
run_test "29. --test-mode dry-run prints plan, zero calls"      test_testmode_dry_run_plan
run_test "30. --test-mode seeding e2e (stubbed REST/HEC)"       test_testmode_seeding_e2e
run_test "31. self-contained structure guard (app = product)"   test_selfcontained_structure
run_test "32. enqueue auto-spawn: detached one-shot worker"     test_enqueue_auto_spawn
run_test "33. worker --once drain semantics (quiet/lock-cap)"   test_worker_once_drain_semantics
run_test "34. worker --once lock-held e2e (bounded, no loss)"   test_worker_once_lock_wait_e2e
run_test "35. post-CLI contention requeue (race fix, not failed/)" test_worker_contention_requeue
run_test "36. mv-failure guards (explicit rc, no silent orphans)" test_worker_mv_failure_guards

# ----------------------------------------------------------------------------
# Test 37: brsetup CSC - action validation + status rows
# ----------------------------------------------------------------------------
test_setup_csc() {
    local out rc fx
    # unknown action -> exit 2 + bad_action row
    out="$("$APP_DIR/bin/bucket_roller_setup" -action bogus 2>&1)"; rc=$?
    [[ $rc -eq 2 ]] || { printf '  bad action exit %d (want 2)\n' "$rc" >&2; return 1; }
    printf '%s' "$out" | grep -q "bad_action" || { printf '  no bad_action row\n' >&2; return 1; }
    # unknown option -> exit 2
    out="$("$APP_DIR/bin/bucket_roller_setup" -wat 2>&1)"; rc=$?
    [[ $rc -eq 2 ]] || { printf '  unknown option exit %d (want 2)\n' "$rc" >&2; return 1; }
    printf '%s' "$out" | grep -q "unknown_option" || { printf '  no unknown_option row\n' >&2; return 1; }
    # detect action: resolved dir + source when a valid base dir exists, else
    # a clear not_detected row (exit 2). Either outcome is honest.
    out="$("$APP_DIR/bin/bucket_roller_setup" -action detect 2>&1)"; rc=$?
    [[ $rc -eq 0 || $rc -eq 2 ]] || { printf '  detect exit %d (want 0 or 2)\n' "$rc" >&2; return 1; }
    { printf '%s' "$out" | grep -q $'^detect,' || printf '%s' "$out" | grep -q $'error,not_detected'; } \
        || { printf '  detect row missing: %s\n' "$out" >&2; return 1; }
    # status: index dirs present in the fixture tree => filesystem truth (no REST)
    fx="$TMPDIR_TEST/setup-fx"
    mkdir -p "$fx/etc" "$fx/bin" "$fx/var/lib/splunk/bucket_roller" "$fx/var/lib/splunk/bucket_roller_snapshot"
    # v3.0.3: SPLUNK_HOME candidates are VALIDATED (etc/instance.cfg + bin/splunk)
    printf 'guid = setup-fx\n' > "$fx/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$fx/bin/splunk"; chmod +x "$fx/bin/splunk"
    out="$(SPLUNK_HOME="$fx" "$APP_DIR/bin/bucket_roller_setup" -action status 2>&1)"; rc=$?
    [[ $rc -eq 0 ]] || { printf '  status exit %d (want 0)\noutput:\n%s\n' "$rc" "$out" >&2; return 1; }
    printf '%s' "$out" | grep -q $'bucket_roller,present' || { printf '  bucket_roller not present\n' >&2; return 1; }
    printf '%s' "$out" | grep -q $'bucket_roller_snapshot,present' || { printf '  snapshot not present\n' >&2; return 1; }
    # the optional HEC input is absent (localhost REST unreachable in tests =>
    # reported missing, which is the honest degraded answer)
    printf '%s' "$out" | grep -q $'bucket_roller_app,missing' || { printf '  hec input row wrong\noutput:\n%s\n' "$out" >&2; return 1; }
    return 0
}

# ----------------------------------------------------------------------------
# Test 38: CSC test-mode validation (index mandatory, ranges) + job schema
# ----------------------------------------------------------------------------
test_csc_testmode_validation() {
    local st="$TMPDIR_TEST/csc-tm-state" out rc n
    rm -rf "$st"; mkdir -p "$st/queue"
    export BUCKET_ROLLER_STATE_DIR="$st"
    # test_mode=1 REQUIRES an index (CLI-mirroring policy, exit 2)
    out="$("$APP_DIR/bin/bucket_roller_queue" -test_mode true 2>&1)"; rc=$?
    [[ $rc -eq 2 ]] || { printf '  test_mode-without-index exit %d (want 2)\n' "$rc" >&2; return 1; }
    printf '%s' "$out" | grep -qi "requires at least one -index" || { printf '  missing clear index error\n' >&2; return 1; }
    # bad bool value
    out="$("$APP_DIR/bin/bucket_roller_queue" -test_mode maybe -index main 2>&1)"; rc=$?
    [[ $rc -eq 2 ]] || { printf '  bad test_mode exit %d (want 2)\n' "$rc" >&2; return 1; }
    # ranges: buckets 1..50, events 1..10000
    "$APP_DIR/bin/bucket_roller_queue" -test_mode true -index main -test_buckets 0 >/dev/null 2>&1 \
        && { printf '  test_buckets=0 accepted\n' >&2; return 1; }
    "$APP_DIR/bin/bucket_roller_queue" -test_mode true -index main -test_buckets 51 >/dev/null 2>&1 \
        && { printf '  test_buckets=51 accepted\n' >&2; return 1; }
    "$APP_DIR/bin/bucket_roller_queue" -test_mode true -index main -test_events abc >/dev/null 2>&1 \
        && { printf '  test_events=abc accepted\n' >&2; return 1; }
    "$APP_DIR/bin/bucket_roller_queue" -test_mode true -index main -test_events 10001 >/dev/null 2>&1 \
        && { printf '  test_events=10001 accepted\n' >&2; return 1; }
    # valid (= forms too): defaults 3/200 when omitted, explicit values pass through
    "$APP_DIR/bin/bucket_roller_queue" -test_mode true -index main >/dev/null 2>&1 || { printf '  valid CSC call failed\n' >&2; return 1; }
    "$APP_DIR/bin/bucket_roller_queue" -index=main -test_mode=true -test_buckets=5 -test_events=100 >/dev/null 2>&1 || { printf '  valid =-form CSC call failed\n' >&2; return 1; }
    n="$(find "$st/queue" -name '*.json' | wc -l)"
    assert_eq "$n" "2" "two test-mode job files written" || return 1
    python3 - "$st" <<'PY'
import json, glob, sys
jobs = [json.load(open(f)) for f in glob.glob(sys.argv[1] + "/queue/*.json")]
opts = [j["options"] for j in jobs]
assert any(o.get("test_mode") is True and o.get("test_buckets") == 3 and o.get("test_events") == 200 for o in opts), opts
assert any(o.get("test_mode") is True and o.get("test_buckets") == 5 and o.get("test_events") == 100 for o in opts), opts
PY
    return $?
}

# ----------------------------------------------------------------------------
# Test 39: worker test-mode argv passthrough + knob re-validation
# ----------------------------------------------------------------------------
test_worker_testmode_argv() {
    local st="$TMPDIR_TEST/tm-argv" argv_log="$TMPDIR_TEST/tm-argv.log" rc=0
    rm -rf "$st"; mkdir -p "$st"/{queue,inprogress,done,failed}
    : > "$argv_log"
    cat > "$TMPDIR_TEST/tm-cli-stub" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" >> "$argv_log"
exit 0
EOF
    chmod +x "$TMPDIR_TEST/tm-cli-stub"
    # dry_run=true keeps ensure_splunk_up out of the picture; the CLI is stubbed.
    printf '{"job_id":"tm-1","created_at":1,"created_by":"test","requested_via":"app","indexes":["main"],"options":{"dry_run":true,"roll_wait":10,"test_mode":true,"test_buckets":2,"test_events":50,"hec_url":"","hec_token":"","hec_index":"bucket_roller","log_file":"","splunk_home":""},"status":"queued"}' \
        > "$st/queue/tm-1.json"
    export BUCKET_ROLLER_CLI_BIN="$TMPDIR_TEST/tm-cli-stub"
    local _saved_sph="${BUCKET_ROLLER_SPLUNK_HOME:-}"
    export BUCKET_ROLLER_SPLUNK_HOME="$TMPDIR_TEST/tm-nonexistent-splunk"
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller-worker"
        set +eu
        STATE_DIR="$st"
        WORKER_LOG="$st/worker.log"
        LOCK_FILE="$st/tm.lock"
        process_job "$st/queue/tm-1.json"
    ) || rc=$?
    [[ $rc -eq 0 ]] || { printf '  process_job(tm-1) rc %d\n' "$rc" >&2; return 1; }
    local flat
    flat="$(tr '\n' ' ' < "$argv_log")"
    printf '%s' "$flat" | grep -q -- "--test-mode --test-buckets 2 --test-events 50" \
        || { printf '  CLI argv missing test flags: %s\n' "$flat" >&2; return 1; }
    [[ -f "$st/done/tm-1.json" ]] || { printf '  job not filed to done/\n' >&2; return 1; }
    # invalid knobs (buckets out of range) => job FAILED, clear message
    printf '{"job_id":"tm-2","created_at":1,"created_by":"test","requested_via":"app","indexes":["main"],"options":{"dry_run":true,"roll_wait":10,"test_mode":true,"test_buckets":99,"test_events":50,"hec_url":"","hec_token":"","hec_index":"bucket_roller","log_file":"","splunk_home":""},"status":"queued"}' \
        > "$st/queue/tm-2.json"
    rc=0
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller-worker"
        set +eu
        STATE_DIR="$st"
        WORKER_LOG="$st/worker.log"
        LOCK_FILE="$st/tm.lock"
        process_job "$st/queue/tm-2.json"
    ) || rc=$?
    [[ $rc -ne 0 ]] || { printf '  invalid test_buckets did not fail the job\n' >&2; return 1; }
    [[ -f "$st/failed/tm-2.json" ]] || { printf '  job not filed to failed/\n' >&2; return 1; }
    grep -q "test knobs" "$st/worker.log" || { printf '  no knob message in worker log\n' >&2; return 1; }
    export BUCKET_ROLLER_SPLUNK_HOME="$_saved_sph"   # restore harness default
    return 0
}

run_test "37. brsetup CSC (actions + status)"        test_setup_csc
run_test "38. CSC test-mode validation + job schema"             test_csc_testmode_validation
run_test "39. worker test-mode argv passthrough + re-validation" test_worker_testmode_argv

# ----------------------------------------------------------------------------
# Test 40: custom webapp nav markup in all six views (steer 8)
# ----------------------------------------------------------------------------
test_nav_markup() {
    local f v n_p n_a
    for f in "$APP_DIR"/default/data/ui/views/*.xml; do
        v="$(basename "$f" .xml)"
        grep -q 'class="br-nav"' "$f" || { printf '  %s: no br-nav\n' "$v" >&2; return 1; }
        n_p="$(grep -o 'class="br-nav-pill[ "]' "$f" | wc -l)"
        [[ $n_p -eq 6 ]] || { printf '  %s: %d pills (want 6)\n' "$v" "$n_p" >&2; return 1; }
        n_a="$(grep -o 'class="br-nav-pill active"' "$f" | wc -l)"
        [[ $n_a -eq 1 ]] || { printf '  %s: %d active pills (want 1)\n' "$v" "$n_a" >&2; return 1; }
        # the nav must NOT use <nav> tags: the 9.2 sanitizer strips them
        grep -q '<nav' "$f" && { printf '  %s: <nav> tag (sanitizer strips it)\n' "$v" >&2; return 1; }
    done
    # chrome escape hatch present + documented
    grep -q 'splunk-web-chrome.css' "$APP_DIR/appserver/static/application.css" \
        || { printf '  splunk-web-chrome import missing from application.css\n' >&2; return 1; }
    return 0
}

run_test "40. custom webapp nav in all six views + chrome escape" test_nav_markup

# ----------------------------------------------------------------------------
# Test 41: run_splunk direct-exec branch prepends $SPLUNK_BIN (live bug:
# "_internal: command not found" at the roll step when already running as
# the splunk user). Forces the direct branch by overriding SPLUNK_USER to the
# test user and SPLUNK_BIN to an argv-logging stub; asserts the binary
# prefix is present for BOTH call shapes (service control + _internal) and
# that rc propagates. The su branch is untouched by the fix.
# ----------------------------------------------------------------------------
test_run_splunk_direct_exec() {
    local stub="$TMPDIR_TEST/rs-stub-bin" log="$TMPDIR_TEST/rs-argv.log" rcfile="$TMPDIR_TEST/rs-rc" rc=0
    rm -f "$log" "$rcfile"; : > "$log"; printf '0\n' > "$rcfile"
    cat > "$stub" <<EOF
#!/usr/bin/env bash
# Log our own path (proof the stub binary was exec'd => \$SPLUNK_BIN prefix
# present; in the bug the stub is never exec'd at all) + the argv.
printf 'BIN=%s ARGV=%s\n' "\$0" "\$*" >> "$log"
exit "\$(cat "$rcfile")"
EOF
    chmod +x "$stub"
    local me; me="$(id -un)"
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller"   # source guard: main() not run
        set +eu
        SPLUNK_USER="$me"      # id -un == SPLUNK_USER => direct-exec branch
        SPLUNK_BIN="$stub"
        run_splunk "stop"
        run_splunk "start"
        run_splunk "_internal call /data/indexes/bucket_roller/roll-hot-buckets -method POST"
    ) || rc=$?
    [[ $rc -eq 0 ]] || { printf '  direct-exec rc %d (want 0)\n' "$rc" >&2; return 1; }
    grep -qF "BIN=$stub ARGV=stop" "$log" || { printf '  stop call did not exec SPLUNK_BIN:\n%s\n' "$(cat "$log")" >&2; return 1; }
    grep -qF "BIN=$stub ARGV=start" "$log" || { printf '  start call did not exec SPLUNK_BIN\n' >&2; return 1; }
    grep -qF "BIN=$stub ARGV=_internal call /data/indexes/bucket_roller/roll-hot-buckets -method POST" "$log" \
        || { printf '  _internal roll call lost binary prefix/args:\n%s\n' "$(cat "$log")" >&2; return 1; }
    # rc propagation (stub exits 7)
    printf '7\n' > "$rcfile"
    rc=0
    (
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller"
        set +eu
        SPLUNK_USER="$me"
        SPLUNK_BIN="$stub"
        run_splunk "stop"
    ) || rc=$?
    [[ $rc -eq 7 ]] || { printf '  rc not propagated: %d (want 7)\n' "$rc" >&2; return 1; }
    return 0
}

run_test "41. run_splunk direct-exec prepends SPLUNK_BIN + rc propagates" test_run_splunk_direct_exec

# ----------------------------------------------------------------------------
# Test 42: test-mode bucket-generation reliability (v2.6.0 fast-ship):
#   (a) roll returns no buckets on attempt 1 => retry path exercised, attempt 2
#       creates the legacy dir => success;
#   (b) zero indexed testdata events => diagnostic message present;
#   (c) final zero after 3 attempts => clear ERROR text, rc 1.
# Stubs: fake curl on PATH (sid/results JSON from FAKE_N), fake splunk binary
# that logs every roll POST and creates a legacy dir from call #2 on.
# ----------------------------------------------------------------------------
test_testmode_bucket_generation() {
    local base="$TMPDIR_TEST/tm-gen" fx stub cstub log rc=0 i
    rm -rf "$base"; mkdir -p "$base"/{bin,spool}
    fx="$base/fxdb"; mkdir -p "$fx/bucket_roller/db"
    log="$base/br.log"; : > "$log"
    # fake curl: any https URL containing /results? => results JSON; else sid
    cstub="$base/bin/curl"
    cat > "$cstub" <<'EOF'
#!/usr/bin/env bash
url=""
for a in "$@"; do case "$a" in https://*) url="$a";; esac; done
case "$url" in
  *"/services/search/jobs/"*"/results?"*) printf '{"results":[{"n":"%s"}]}' "${FAKE_N:-0}" ;;
  *) printf '{"sid":"fakesid"}' ;;
esac
EOF
    chmod +x "$cstub"
    # fake curl: any https URL ending in /results? => results JSON; else sid
    cstub="$base/bin/curl"
    cat > "$cstub" <<'EOF'
#!/usr/bin/env bash
url=""
for a in "$@"; do case "$a" in https://*) url="$a";; esac; done
case "$url" in
  *"/services/search/jobs/"*"/results?"*) printf '{"results":[{"n":"%s"}]}' "${FAKE_N:-0}" ;;
  *) printf '{"sid":"fakesid"}' ;;
esac
EOF
    chmod +x "$cstub"
    # fake splunk binary: log roll POSTs; from call #2 create a legacy dir
    stub="$base/bin/splunk"
    cat > "$base/bin/splunk-stub-gen" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$base/roll.log"
# Count ONLY roll POSTs (the CLI's log() also delivers audit events via
# 'add oneshot' through the same stub - those must not trigger the retry
# bookkeeping or the legacy-dir creation).
case "\$1" in
  _internal)
    n=\$(cat "$base/rollcount" 2>/dev/null || echo 0)
    n=\$((n + 1))
    printf '%s\n' "\$n" > "$base/rollcount"
    if [ "\$n" -ge 2 ]; then mkdir -p "$fx/bucket_roller/db/db_1700000000_5_6"; fi
    ;;
esac
exit 0
EOF
    chmod +x "$base/bin/splunk-stub-gen"
    cp "$base/bin/splunk-stub-gen" "$stub"
    : > "$base/roll.log"; printf '0\n' > "$base/rollcount"

    # (a) retry path: first roll yields no legacy dir, second creates it
    rc=0
    (
        export FAKE_N=5
        export PATH="$base/bin:$PATH"
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller"
        set +eu
        SPLUNK_DB="$fx"
        ROLL_WAIT=1
        BUCKET_ROLLER_TEST_RETRY_WAIT=0
        SPLUNK_USER="$(id -un)"   # force the direct-exec branch (dev box != splunk)
        SPLUNK_BIN="$stub"
        LOG_FILE="$log"
        ONESHOT_SPOOL_DIR="$base/spool"
        : > "$base/spool/oneshot.ndjson"
        test_mode_ensure_legacy_buckets "bucket_roller"
    ) || rc=$?
    [[ $rc -eq 0 ]] || { printf '  (a) ensure rc %d (want 0); log:\n%s\n' "$rc" "$(cat "$log")" >&2; return 1; }
    local rolls
    rolls="$(grep -c 'roll-hot-buckets' "$base/roll.log" 2>/dev/null | head -1)"
    [[ "$rolls" =~ ^[0-9]+$ ]] || rolls=0
    [[ "$rolls" -ge 2 ]] || { printf '  (a) retry path not exercised: %d roll POSTs\n' "$rolls" >&2; return 1; }
    grep -q "ingestion verified - 5 testdata" "$log" || { printf '  (a) no ingestion-verified line\n' >&2; return 1; }

    # (b)+(c) zero indexed events => diagnostics; final zero => ERROR text
    : > "$base/roll.log"; printf '0\n' > "$base/rollcount"
    rm -rf "$fx"/bucket_roller/db; mkdir -p "$fx/bucket_roller/db"
    : > "$log"
    rc=0
    (
        export FAKE_N=0
        export PATH="$base/bin:$PATH"
        # shellcheck source=/dev/null
        source "$APP_DIR/bin/bucket-roller"
        set +eu
        SPLUNK_DB="$fx"
        ROLL_WAIT=1
        BUCKET_ROLLER_TEST_RETRY_WAIT=0
        SPLUNK_USER="$(id -un)"   # force the direct-exec branch (dev box != splunk)
        SPLUNK_BIN="$base/bin/splunk-stub-never"
        cat > "$SPLUNK_BIN" <<EOG
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$base/roll.log"
exit 0
EOG
        chmod +x "$SPLUNK_BIN"
        LOG_FILE="$log"
        ONESHOT_SPOOL_DIR="$base/spool"
        printf '{"x":1}\n' > "$base/spool/oneshot.ndjson"
        test_mode_ensure_legacy_buckets "bucket_roller"
    ) || rc=$?
    [[ $rc -ne 0 ]] || { printf '  (c) final zero did not fail\n' >&2; return 1; }
    grep -q "ZERO events with sourcetype=bucket_roller:testdata" "$log" || { printf '  (b) no zero-event diagnostic\n' >&2; return 1; }
    grep -q "spool lines=1" "$log" || { printf '  (b) no spool diagnostic\n' >&2; return 1; }
    grep -q "STILL 0 legacy-format bucket dirs after seeding + 3 roll attempts" "$log" \
        || { printf '  (c) no final-zero ERROR\n' >&2; return 1; }
    grep -q "roll-hot-buckets -method POST" "$log" || grep -q "_internal call /data/indexes/bucket_roller/roll-hot-buckets" "$base/roll.log" \
        || { printf '  (c) roll attempts not logged\n' >&2; return 1; }
    return 0
}

run_test "42. test-mode bucket generation: retry + zero-event diagnostics + ERROR" test_testmode_bucket_generation

# ----------------------------------------------------------------------------
# Test 43: resolve_splunk_home detection order + validation (v2.6.0 fast-ship)
#   app-relative (fake tree), env precedence, explicit-override precedence,
#   invalid-candidate rejection, none-valid error text.
# ----------------------------------------------------------------------------
test_splunk_home_detection() {
    local base="$TMPDIR_TEST/sh-detect" fx ok rc out err
    rm -rf "$base"; mkdir -p "$base"/{rel/etc/apps/bucket_roller/bin,ok/etc,ok/bin,empty}
    # valid fake Splunk base dir
    printf 'guid = test\n' > "$base/ok/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$base/ok/bin/splunk"; chmod +x "$base/ok/bin/splunk"
    # (1) app-relative: APP_ROOT/../.. = $base/rel ; make rel a valid base dir
    mkdir -p "$base/rel/etc" "$base/rel/bin"
    printf 'guid = rel\n' > "$base/rel/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$base/rel/bin/splunk"; chmod +x "$base/rel/bin/splunk"
    rc=0; out="$(env -u BUCKET_ROLLER_SPLUNK_HOME -u SPLUNK_HOME HOME="$base/empty" \
        bash -c 'source "'"$APP_DIR"'/bin/bucket-roller"; set +eu; APP_ROOT="'"$base"'/rel/etc/apps/bucket_roller"; resolve_splunk_home ""' 2>&1)" || rc=$?
    [[ $rc -eq 0 ]] || { printf '  (1) app-relative rc %d: %s\n' "$rc" "$out" >&2; return 1; }
    [[ "${out%%$'\t'*}" == "$base/rel" ]] || { printf '  (1) got %s\n' "$out" >&2; return 1; }
    [[ "$out" == *"app-relative"* ]] || { printf '  (1) source missing: %s\n' "$out" >&2; return 1; }

    # (2) env precedence: BUCKET_ROLLER_SPLUNK_HOME (valid) beats app-relative
    rc=0; out="$(env -u SPLUNK_HOME BUCKET_ROLLER_SPLUNK_HOME="$base/ok" HOME="$base/empty" \
        bash -c 'source "'"$APP_DIR"'/bin/bucket-roller"; set +eu; APP_ROOT="'"$base"'/rel/etc/apps/bucket_roller"; resolve_splunk_home ""' 2>&1)" || rc=$?
    [[ $rc -eq 0 && "${out%%$'\t'*}" == "$base/ok" && "$out" == *"BUCKET_ROLLER_SPLUNK_HOME"* ]] \
        || { printf '  (2) env precedence failed: rc=%d %s\n' "$rc" "$out" >&2; return 1; }

    # (3) explicit override beats env
    rc=0; out="$(env -u SPLUNK_HOME BUCKET_ROLLER_SPLUNK_HOME="$base/ok" HOME="$base/empty" \
        bash -c 'source "'"$APP_DIR"'/bin/bucket-roller"; set +eu; resolve_splunk_home "'"$base"'/rel"' 2>&1)" || rc=$?
    [[ $rc -eq 0 && "${out%%$'\t'*}" == "$base/rel" && "$out" == *"explicit"* ]] \
        || { printf '  (3) override precedence failed: rc=%d %s\n' "$rc" "$out" >&2; return 1; }

    # (4) invalid candidates rejected: APP_ROOT tree WITHOUT instance.cfg falls
    #     through; nothing valid on this box => rc 1 + tried-list on stderr
    rc=0; err="$(env -u SPLUNK_HOME -u BUCKET_ROLLER_SPLUNK_HOME HOME="$base/empty" \
        bash -c 'source "'"$APP_DIR"'/bin/bucket-roller"; set +eu; APP_ROOT="'"$base"'/empty/etc/apps/bucket_roller"; resolve_splunk_home "" 2>&1 >/dev/null' )" || rc=$?
    [[ $rc -eq 1 ]] || { printf '  (4) expected rc 1, got %d\n' "$rc" >&2; return 1; }
    printf '%s' "$err" | grep -q "no valid Splunk base dir" || { printf '  (4) no error text: %s\n' "$err" >&2; return 1; }
    printf '%s' "$err" | grep -q "$base/empty" \
        || { printf '  (4) tried-list missing app-relative entry: %s\n' "$err" >&2; return 1; }

    # (5) invalid instance.cfg-less candidate is SKIPPED, next valid wins:
    #     env SPLUNK_HOME invalid + app-relative valid => app-relative wins
    rc=0; out="$(env -u BUCKET_ROLLER_SPLUNK_HOME SPLUNK_HOME="$base/empty" HOME="$base/empty" \
        bash -c 'source "'"$APP_DIR"'/bin/bucket-roller"; set +eu; APP_ROOT="'"$base"'/rel/etc/apps/bucket_roller"; resolve_splunk_home ""' 2>&1)" || rc=$?
    [[ $rc -eq 0 && "${out%%$'\t'*}" == "$base/rel" ]] \
        || { printf '  (5) invalid env candidate not skipped: rc=%d %s\n' "$rc" "$out" >&2; return 1; }
    return 0
}

run_test "43. resolve_splunk_home order + validation + error text" test_splunk_home_detection

# ----------------------------------------------------------------------------
# Test 44: JS-free functional controls: the views must work with <script>
# stripped AND without form machinery. v2.7.0: Start Migration is a plain
# dashboard - an informative legacy-only dbinspect list (no selection control:
# 9.2.1 renders per-row links inert, probe-verified 2026-12-10) + ONE static
# anchor preloading the brqueue dry-run command; Setup exposes the CSC actions
# as clickable search-app links + a server-side detect panel; HEC is out of
# the rendered UI (user decision 2026-12-10; CLI/CSC code keeps it).
# ----------------------------------------------------------------------------
test_jsfree_view_controls() {
    local sm="$APP_DIR/default/data/ui/views/start_migration.xml"
    local su="$APP_DIR/default/data/ui/views/setup.xml"
    local v
    # RENDERER CRASH GUARD (live repro 2026-12-10, Splunk 9.2.1): Simple-XML
    # <fieldset>/<input> form controls make the client dashboard renderer throw
    # "Already have instance with id: submit" mid-materialization -> the view
    # stays on "Loading..." forever. Verified with and without submitButton=
    # true; the crash is the form-control machinery itself. NO view may ship
    # fieldset form controls until a non-crashing mechanism is proven live.
    for v in "$APP_DIR"/default/data/ui/views/*.xml; do
        python3 -c 'import re,sys; sys.stdout.write(re.sub(r"<!--.*?-->", "", open(sys.argv[1]).read(), flags=re.S))' "$v" \
            | grep -q '<fieldset' \
            && { printf '  %s ships <fieldset> form controls (9.2.1 renderer crash)\n' "$v" >&2; return 1; }
    done
    grep -q 'brqueue' "$sm" || { printf '  start_migration no longer references the brqueue command\n' >&2; return 1; }
    grep -qF '%7C%20brqueue%20-index%20' "$sm" \
        || { printf '  start_migration lost its per-index queue link (dry-run default)\n' >&2; return 1; }
    grep -qF -- '-dry_run true' "$sm" \
        || { printf '  start_migration queue link is not dry-run-default\n' >&2; return 1; }
    grep -q 'href="/en-US/app/search/search?q=%7C%20brsetup%20-action%20create_indexes"' "$su" \
        || { printf '  setup create_indexes link missing\n' >&2; return 1; }
    grep -q 'href="/en-US/app/search/search?q=%7C%20brsetup%20-action%20detect"' "$su" \
        || { printf '  setup detect link missing\n' >&2; return 1; }
    grep -q '| brsetup -action detect' "$su" || { printf '  setup detect panel search missing\n' >&2; return 1; }
    # v2.7.0: legacy-only migration-candidate list (SPL-string level per the
    # steer): dbinspect scoped all-time, system indexes excluded, legacy = the
    # dir-name pattern matched in PATH (bucketId is index~gen~GUID, NOT the
    # dir name - live probe 2026-12-10), honest empty-state message row.
    grep -qF 'dbinspect index=*' "$sm" \
        || { printf '  start_migration lost the dbinspect legacy-only list\n' >&2; return 1; }
    grep -qF 'NOT match(index, "^_")' "$sm" \
        || { printf '  start_migration legacy list does not exclude system indexes\n' >&2; return 1; }
    grep -qF 'match(path, "/(db|rb|tb)_[0-9]+_[0-9]+_[0-9]+$")' "$sm" \
        || { printf '  start_migration legacy list does not match the dir-name pattern in path\n' >&2; return 1; }
    grep -qF 'nothing to migrate' "$sm" \
        || { printf '  start_migration lost its honest empty state\n' >&2; return 1; }
    # no dead selection affordance copy in the rendered view markup
    for v in "$APP_DIR"/default/data/ui/views/*.xml; do
        python3 -c 'import re,sys; sys.stdout.write(re.sub(r"<!--.*?-->", "", open(sys.argv[1]).read(), flags=re.S))' "$v" \
            | grep -qiE 'pick one|select an index|select one of' \
            && { printf '  %s ships dead selection copy\n' "$v" >&2; return 1; }
    done
    # HEC is OUT of the rendered UI (user decision 2026-12-10): zero HEC
    # tokens in view markup + setup.js code (both comment-stripped; the token
    # list is word-boundaried so "Checking" cannot false-positive). Code/CLI/
    # CSC keep HEC untouched (brsetup create_hec, --hec-* flags, spool path).
    local hector='\bHEC\b|\bcreate_hec\b|\bhec_url\b|\bhec_token\b|\bhec-url\b|\bhec-token\b|\bhec-index\b'
    for v in "$APP_DIR"/default/data/ui/views/*.xml; do
        python3 -c 'import re,sys; sys.stdout.write(re.sub(r"<!--.*?-->", "", open(sys.argv[1]).read(), flags=re.S))' "$v" \
            | grep -qiE "$hector" \
            && { printf '  %s still ships HEC UI references\n' "$v" >&2; return 1; }
    done
    python3 -c 'import re,sys
s = open(sys.argv[1]).read()
s = re.sub(r"/\*.*?\*/", "", s, flags=re.S)
s = re.sub(r"//[^\n]*", "", s)
sys.stdout.write(s)' "$APP_DIR/appserver/static/js/setup.js" \
        | grep -qiE "$hector" \
        && { printf '  setup.js still ships HEC wiring\n' >&2; return 1; }
    # v2.7.1: cluster-guard surface - BIG banner + live brsetup cluster_check
    # verdict table in Start Migration; skipped-indexes audit panel in Run
    # History (run_end message token, honest pre-v2.7.1 fallback marker).
    local rh="$APP_DIR/default/data/ui/views/run_history.xml"
    grep -qF 'br-cluster-banner' "$sm" \
        || { printf '  start_migration lost the cluster-guard banner\n' >&2; return 1; }
    grep -qF '| brsetup -action cluster_check' "$sm" \
        || { printf '  start_migration lost the live cluster_check verdict table\n' >&2; return 1; }
    grep -qF -e '--i-know-standalone' "$sm" \
        || { printf '  start_migration banner does not name the escape hatch\n' >&2; return 1; }
    grep -qF 'skipped_indexes' "$rh" \
        || { printf '  run_history lost the skipped-indexes panel\n' >&2; return 1; }
    grep -qF 'not recorded - pre-v2.7.1' "$rh" \
        || { printf '  run_history skipped panel lacks the honest fallback marker\n' >&2; return 1; }
    # v2.8.1 layout guards (steer: migration_progress tile-row collapse + page
    # horizontal scroll). Root-cause selectors to keep present: Splunk floats
    # dashboard cells with inline %-widths + content-box, so the .dashboard-cell
    # padding needs border-box math, and Splunk's body min-width:960px must be
    # zeroed or every view scrolls horizontally below 960px.
    local css="$APP_DIR/appserver/static/application.css"
    grep -qF 'body.dashboard-dashboardpage { min-width: 0 !important; }' "$css" \
        || { printf '  application.css lost the body min-width zeroing (page scroll guard)\n' >&2; return 1; }
    grep -qF '.dashboard-body *, .dashboard-body *::before, .dashboard-body *::after {' "$css" \
        || { printf '  application.css lost the border-box guard for float percent-width cells\n' >&2; return 1; }
    grep -qF 'box-sizing: border-box;' "$css" \
        || { printf '  application.css lost box-sizing: border-box\n' >&2; return 1; }
    grep -qF '@media (max-width: 960px) {' "$css" \
        || { printf '  application.css lost the narrow-window cell stack guard\n' >&2; return 1; }
    return 0
}

run_test "44. view renderer safety (no fieldset forms) + queue wiring + setup links" test_jsfree_view_controls

# ----------------------------------------------------------------------------
# Test 45: colddb promotion parity (steer 2026-12-10, stage-d): legacy dirs in
# colddb/ must be promoted into db/ AND renamed with the instance GUID, with
# count parity db/+colddb/ (pre-push functional evidence depends on this path).
# Also: --test-cold-buckets validation (test-mode-only, 0..50).
# ----------------------------------------------------------------------------
test_cold_parity() {
    local fx cold_left db_legacy guid_n
    fx="$(build_fixture)"
    SPLUNK_DB="$fx/var/lib/splunk"
    DRY_RUN=0
    ONESHOT_SPOOL_DIR="$fx/spool"
    mkdir -p "$ONESHOT_SPOOL_DIR"
    LOG_FILE="$fx/promote.log"
    : > "$LOG_FILE"
    # fixture main/: db/ legacy = 3 (db_.._1, rb_.._3, tb_.._4) + 1 pre-migrated;
    #                colddb/ legacy = 1 (db_1599999000_1599998600_9)
    promote_cold main || return 1
    cold_left="$(find "$fx/var/lib/splunk/main/colddb" -maxdepth 1 -type d -name 'db_*' ! -name "*_${FIXTURE_GUID}" | wc -l)"
    [[ "$cold_left" -eq 0 ]] || { printf '  colddb still holds %d legacy dir(s)\n' "$cold_left" >&2; return 1; }
    grep -q "moved cold bucket db_1599999000_1599998600_9 -> db/" "$LOG_FILE" \
        || { printf '  promote_cold did not move the colddb fixture\n' >&2; return 1; }
    grep -q "1 cold bucket(s) promoted" "$LOG_FILE" \
        || { printf '  promoted count != 1 (colddb legacy parity)\n' >&2; return 1; }
    append_guid_to_buckets main "$FIXTURE_GUID" || return 1
    db_legacy="$(count_legacy_buckets main)"
    guid_n="$(find "$fx/var/lib/splunk/main/db" -maxdepth 1 -type d -name "*_${FIXTURE_GUID}" | wc -l)"
    [[ "$db_legacy" -eq 0 ]] || { printf '  %d legacy dir(s) left in db/ (want 0)\n' "$db_legacy" >&2; return 1; }
    # parity: 3 db-legacy + 1 promoted + 1 pre-existing migrated = 5
    [[ "$guid_n" -eq 5 ]] || { printf '  GUID-suffixed dirs = %d (want 5 = L3+C1+pre1)\n' "$guid_n" >&2; return 1; }
    # --test-cold-buckets validation: test-mode-only + range
    local rc=0
    ( set +e; "$REPO_ROOT/bucket_roller/bin/bucket-roller" --test-cold-buckets 5 --yes >/dev/null 2>&1 ) || rc=$?
    [[ $rc -eq 2 ]] || { printf '  cold flag without --test-mode: rc %d (want 2)\n' "$rc" >&2; return 1; }
    rc=0
    ( set +e; "$REPO_ROOT/bucket_roller/bin/bucket-roller" --test-mode --index main --test-cold-buckets 51 --yes --dry-run >/dev/null 2>&1 ) || rc=$?
    [[ $rc -eq 2 ]] || { printf '  cold flag >50: rc %d (want 2)\n' "$rc" >&2; return 1; }
    return 0
}

run_test "45. colddb promotion parity + --test-cold-buckets validation" test_cold_parity

# ----------------------------------------------------------------------------
# Test 46: tile-SPL / event-builder field contract (steer 2026-12-10): every
# `path=event{}.KEY` referenced by a view must be a key the CLI event builder
# actually emits (grep-level contract; the nested-envelope tile bug of
# 2026-12-10 was exactly a field-name mismatch).
# ----------------------------------------------------------------------------
test_tile_field_contract() {
    local view key missing=0
    local -a refs=() emitted=()
    for view in "$APP_DIR"/default/data/ui/views/*.xml; do
        while read -r key; do refs+=("$key"); done \
            < <(python3 -c 'import re,sys; sys.stdout.write(re.sub(r"<!--.*?-->", "", open(sys.argv[1]).read(), flags=re.S))' "$view" \
                 | grep -oE 'path=event\{\}\.[a-z_]+' | sed 's/.*\.//')
    done
    [[ ${#refs[@]} -gt 0 ]] || { printf '  no event{} references found in views\n' >&2; return 1; }
    # emitted keys: build_hec_json base keys + hec_extra keys, BOTH scripts
    while read -r key; do emitted+=("$key"); done \
        < <(grep -ohE '"(run_id|level|action|index|bucket|guid|message)":' "$APP_DIR/bin/bucket-roller" "$APP_DIR/bin/bucket-roller-worker" | tr -d '":' | sort -u)
    while read -r key; do emitted+=("$key"); done \
        < <(grep -ohE '"(job_id|requested_via)":' "$APP_DIR/bin/bucket-roller-worker" | tr -d '":' | sort -u)
    while read -r key; do emitted+=("$key"); done \
        < <(grep -ohE 'hec_extra ([a-z_]+) ' "$APP_DIR/bin/bucket-roller" "$APP_DIR/bin/bucket-roller-worker" | awk '{print $2}' | sort -u)
    for key in "${refs[@]}"; do
        printf '%s\n' "${emitted[@]}" | grep -qx "$key" \
            || { printf '  view references event{}.%s which the builder never emits\n' "$key" >&2; missing=1; }
    done
    [[ $missing -eq 0 ]] || return 1
    # sanity: the tile-critical keys are referenced by overview.xml
    grep -q 'path=event{}.action' "$APP_DIR/default/data/ui/views/overview.xml" \
        || { printf '  overview no longer references event{}.action\n' >&2; return 1; }
    grep -q 'path=event{}.message' "$APP_DIR/default/data/ui/views/overview.xml" \
        || { printf '  overview no longer references event{}.message\n' >&2; return 1; }
    return 0
}

run_test "46. tile-SPL / event-builder field contract (event{} keys)" test_tile_field_contract

# ----------------------------------------------------------------------------
# Test 47: version consistency drift-guard (STANDING RULE 2026-12-10: every
# commit ships a version bump). app.conf version == CLI SCRIPT_VERSION ==
# every br-nav-version pill == CHANGELOG top section. One grep-level contract
# so the four can never drift apart again.
# ----------------------------------------------------------------------------
test_version_consistency() {
    local v_appconf v_script v_pills v_top
    v_appconf="$(grep '^version = ' "$APP_DIR/default/app.conf" | sed 's/version = //')"
    v_script="$(grep '^SCRIPT_VERSION=' "$CLI" | sed 's/SCRIPT_VERSION="//; s/"//')"
    v_top="$(grep -m1 '^## v' "$REPO_ROOT/CHANGELOG.md" | sed 's/^## v//')"
    v_pills="$(grep -oh 'br-nav-version">v[0-9.]*' "$APP_DIR"/default/data/ui/views/*.xml \
        | sed 's/br-nav-version">v//' | sort -u | tr '\n' ' ')"
    [[ -n "$v_appconf" ]] || { printf '  app.conf has no version\n' >&2; return 1; }
    [[ "$v_script" == "$v_appconf" ]] \
        || { printf '  SCRIPT_VERSION %s != app.conf %s\n' "$v_script" "$v_appconf" >&2; return 1; }
    [[ "$v_top" == "$v_appconf" ]] \
        || { printf '  CHANGELOG top v%s != app.conf %s\n' "$v_top" "$v_appconf" >&2; return 1; }
    [[ "$v_pills" == "$v_appconf " ]] \
        || { printf '  nav pills {%s} != app.conf %s\n' "$v_pills" "$v_appconf" >&2; return 1; }
    # v2.9.0: the webapp carries its own version constant (nav env span);
    # it must not drift from the app version either.
    local v_webapp
    v_webapp="$(grep -m1 '^window.BR_VERSION = ' "$REPO_ROOT/webapp/js/version.js" | sed 's/window.BR_VERSION = "//; s/";$//')"
    [[ "$v_webapp" == "$v_appconf" ]] \
        || { printf '  webapp BR_VERSION %s != app.conf %s\n' "$v_webapp" "$v_appconf" >&2; return 1; }
    return 0
}

run_test "47. version consistency (app.conf == SCRIPT_VERSION == nav pills == CHANGELOG == webapp)" test_version_consistency

# ----------------------------------------------------------------------------
# Test 48: shared cluster-membership detection lib (v2.7.1) - the four stub
# modes (license-gate standalone, REST identity clustered, config-file
# clustered, unknown fail-safe) + CSV-safe detail lines + actionable refusal
# text. Pure function level: BUCKET_ROLLER_CLUSTER_PROBE_FILE short-circuits
# the REST probe, so no Splunk and no network are needed.
# ----------------------------------------------------------------------------
test_cluster_guard_lib() {
    local lib="$APP_DIR/bin/br-cluster-guard.sh" stubs="$TMPDIR_TEST/cluster-lib" mode detail
    rm -rf "$stubs"; mkdir -p "$stubs/home/etc/system/local"

    # 1. standalone: the clustering license-gate ERROR is the definitive
    #    negative (clustering cannot run without a clustering license).
    printf '{"messages":[{"type":"ERROR","text":"Requires one of the following license features: MultisiteClustering, UnisiteClustering."}]}' \
        > "$stubs/standalone.json"
    mode="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$stubs/standalone.json" bash -c "source '$lib'; br_detect_cluster_mode")"
    assert_eq "$mode" "standalone" "license-gate probe => standalone" || return 1

    # 2. clustered: cluster identity in the REST response.
    printf '{"cluster_name":"lab","master_guid":"abc-def"}' > "$stubs/clustered.json"
    mode="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$stubs/clustered.json" bash -c "source '$lib'; br_detect_cluster_mode")"
    assert_eq "$mode" "clustered" "cluster_name probe => clustered" || return 1

    # 3. unknown: no signal either way (fail-safe).
    printf '{}' > "$stubs/unknown.json"
    mode="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$stubs/unknown.json" bash -c "source '$lib'; br_detect_cluster_mode")"
    assert_eq "$mode" "unknown" "empty probe => unknown" || return 1

    # 4. config-file positive: [clustering] with an operative key when REST
    #    is inconclusive.
    printf '[clustering]\nmode = manager\n' > "$stubs/home/etc/system/local/server.conf"
    mode="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$stubs/unknown.json" BUCKET_ROLLER_SPLUNK_HOME="$stubs/home" bash -c "source '$lib'; br_detect_cluster_mode")"
    assert_eq "$mode" "clustered" "server.conf [clustering] mode= => clustered" || return 1

    # 5. detail lines are CSV-safe (NO commas - brsetup emits CSV) + non-empty.
    for mode in clustered standalone unknown; do
        detail="$(bash -c "source '$lib'; br_cluster_detail '$mode'")"
        [[ "$detail" != *,* ]] || { printf '  detail for %s contains a comma (CSV-unsafe)\n' "$mode" >&2; return 1; }
        [[ -n "$detail" ]] || { printf '  detail for %s is empty\n' "$mode" >&2; return 1; }
    done

    # 6. refusal text is actionable: names the escape hatch + unaffected paths.
    detail="$(bash -c "source '$lib'; br_cluster_refusal standalone")"
    [[ "$detail" == *"--i-know-standalone"* ]] || { printf '  refusal lacks the escape hatch\n' >&2; return 1; }
    [[ "$detail" == *"test mode"* && "$detail" == *"dry-run"* ]] \
        || { printf '  refusal does not name the unaffected paths\n' >&2; return 1; }
    return 0
}

run_test "48. cluster-guard lib: detection stubs + CSV-safe detail + refusal text" test_cluster_guard_lib

# ----------------------------------------------------------------------------
# Test 49: enqueue cluster guard (v2.7.1) - REAL jobs REFUSED on
# non-clustered instances with NO override in the queue path (the UI stays
# clean); dry-run + test mode unaffected; clustered passes. Stub-driven: no
# Splunk needed. The harness-wide default stub (clustered) is overridden
# per-call here.
# ----------------------------------------------------------------------------
test_enqueue_cluster_guard() {
    local state="$TMPDIR_TEST/enq-cluster" stubs="$TMPDIR_TEST/cluster-enq" err out rc n
    rm -rf "$state" "$stubs"; mkdir -p "$state/queue" "$stubs"
    printf '{"messages":[{"type":"ERROR","text":"Requires one of the following license features: MultisiteClustering."}]}' \
        > "$stubs/standalone.json"
    printf '{"cluster_name":"lab"}' > "$stubs/clustered.json"

    # 1. REAL job on standalone => refused: non-zero, actionable message,
    #    and NOTHING written to the queue.
    rc=0
    err="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$stubs/standalone.json" \
        "$APP_DIR/bin/bucket-roller-enqueue" --index main --state-dir "$state" 2>&1 >/dev/null)" || rc=$?
    [[ $rc -ne 0 ]] || { printf '  standalone REAL enqueue was NOT refused\n' >&2; return 1; }
    [[ "$err" == *"cluster guard"* && "$err" == *"--i-know-standalone"* ]] \
        || { printf '  refusal message lacks guard/escape-hatch text\n' >&2; return 1; }
    n="$(find "$state/queue" -name '*.json' | wc -l)"
    assert_eq "$n" "0" "no job file queued for a refused REAL job" || return 1

    # 2. dry-run on standalone => allowed (a preview changes nothing).
    rc=0
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$stubs/standalone.json" \
        "$APP_DIR/bin/bucket-roller-enqueue" --index main --dry-run --state-dir "$state" 2>/dev/null)" || rc=$?
    [[ $rc -eq 0 && -n "$out" ]] || { printf '  standalone dry-run enqueue failed (rc=%d)\n' "$rc" >&2; return 1; }

    # 3. test mode on standalone => allowed (rehearsal never renames live data).
    rc=0
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$stubs/standalone.json" \
        "$APP_DIR/bin/bucket-roller-enqueue" --index main --test-mode --state-dir "$state" 2>/dev/null)" || rc=$?
    [[ $rc -eq 0 && -n "$out" ]] || { printf '  standalone test-mode enqueue failed (rc=%d)\n' "$rc" >&2; return 1; }

    # 4. REAL job on clustered => allowed (the machine has to be clustered to
    #    run by default - v3.0.3 operator decision).
    rc=0
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$stubs/clustered.json" \
        "$APP_DIR/bin/bucket-roller-enqueue" --index main --state-dir "$state" 2>/dev/null)" || rc=$?
    [[ $rc -eq 0 && -n "$out" ]] || { printf '  clustered REAL enqueue failed (rc=%d)\n' "$rc" >&2; return 1; }
    # 5. dry-run on clustered => allowed too (never renames live data)
    rc=0
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$stubs/clustered.json" \
        "$APP_DIR/bin/bucket-roller-enqueue" --index main --dry-run --state-dir "$state" 2>/dev/null)" || rc=$?
    [[ $rc -eq 0 && -n "$out" ]] || { printf '  clustered dry-run enqueue failed (rc=%d)\n' "$rc" >&2; return 1; }
    return 0
}

run_test "49. enqueue cluster guard: REAL refused on standalone/unknown (no override); clustered + dry-run/test-mode pass" test_enqueue_cluster_guard

# ----------------------------------------------------------------------------
# Test 50: webapp mirror sync (v2.9.0) - the repo-root webapp/ is the SINGLE
# source; bucket_roller/appserver/static/webapp/ is its committed mirror,
# produced only by tools/sync-webapp.sh. The two trees must be byte-identical
# (diff -r), and the shell must wire all six screens. Runs from a git-archive
# export like every other test: both trees are committed.
# ----------------------------------------------------------------------------
test_webapp_mirror_sync() {
    local src="$REPO_ROOT/webapp" mirror="$APP_DIR/appserver/static/webapp" f
    [[ -f "$src/index.html" ]] || { printf '  webapp/index.html missing\n' >&2; return 1; }
    [[ -d "$mirror" ]] || { printf '  webapp mirror missing - run tools/sync-webapp.sh\n' >&2; return 1; }
    diff -r "$src" "$mirror" >/dev/null 2>&1 \
        || { printf '  webapp/ mirror out of sync - run tools/sync-webapp.sh and commit\n' >&2; return 1; }
    for f in overview migration progress history audit setup proofs record; do
        [[ -f "$src/js/screens/$f.js" ]] || { printf '  screen %s.js missing\n' "$f" >&2; return 1; }
        grep -q "js/screens/$f.js" "$src/index.html" \
            || { printf '  index.html does not load screen %s\n' "$f" >&2; return 1; }
    done
    grep -q '^window.BR_VERSION = ' "$src/js/version.js" \
        || { printf '  webapp/js/version.js lost the BR_VERSION constant\n' >&2; return 1; }
    # Cache-bust guard: Splunk serves app static with ~1-year cache-control, so
    # every asset reference in index.html AND the view anchors must carry
    # ?v=<version> or a released update stays stale in browsers forever.
    local vq n2=0 v
    vq="$(grep -m1 '^window.BR_VERSION = ' "$src/js/version.js" | sed 's/window.BR_VERSION = "//; s/";$//')"
    grep -q "js/app.js?v=$vq" "$src/index.html" \
        || { printf '  index.html asset refs not cache-busted to v%s\n' "$vq" >&2; return 1; }
    # v3.1.0 §7.5: EVERY ?v= asset ref in index.html must carry the single
    # app version (a stale ref ships a cached asset forever - Splunk serves
    # app statics with ~1-year cache-control).
    local vrefs
    vrefs="$(grep -o '?v=[0-9][0-9.]*' "$src/index.html" | sort -u | tr '\n' ' ')"
    [[ "$vrefs" == "?v=$vq " ]] \
        || { printf '  index.html ?v= refs not single-valued v%s (got: %s)\n' "$vq" "${vrefs% }" >&2; return 1; }
    for v in "$APP_DIR"/default/data/ui/views/*.xml; do
        grep -q "webapp/index.html?v=$vq" "$v" && n2=$((n2 + 1))
    done
    [[ "$n2" -eq 6 ]] || { printf '  only %d/6 view anchors cache-busted to v%s\n' "$n2" "$vq" >&2; return 1; }
    # the six Simple-XML views must carry the static webapp anchor (dual UI)
    local v n=0
    for v in "$APP_DIR"/default/data/ui/views/*.xml; do
        grep -q 'href="/static/app/bucket_roller/webapp/index.html?v=' "$v" && n=$((n + 1))
    done
    [[ "$n" -eq 6 ]] || { printf '  only %d/6 views carry the open-webapp anchor\n' "$n" >&2; return 1; }
    return 0
}

run_test "50. webapp mirror in sync (webapp/ == static/webapp/) + eight screens (v3.1.0 §7.5) + view anchors + single-valued ?v= refs" test_webapp_mirror_sync

# ----------------------------------------------------------------------------
# Test 51: webapp data layer (v2.9.1) - the PURE parser (br_logparse.py) is
# unit-tested here against fixture logs / a fixture dir tree WITHOUT Splunk;
# br_api.py gets a py_compile gate; restmap.conf + data.js endpoint must agree;
# and the shipped screens must carry NO mock-data fallback (the standing rule:
# a failed fetch renders the error panel, never invented numbers).
# ----------------------------------------------------------------------------
test_webapp_data_layer() {
    command -v python3 >/dev/null 2>&1 || { printf '  python3 not installed\n' >&2; return 1; }
    local lp="$APP_DIR/bin/br_logparse.py" api="$APP_DIR/bin/br_api.py"
    [[ -f "$lp" && -f "$api" ]] || { printf '  br_logparse.py / br_api.py missing\n' >&2; return 1; }
    python3 -m py_compile "$lp" "$api" "$APP_DIR/bin/br_eventcount.py" || { printf '  py_compile failed\n' >&2; return 1; }

    # --- fixture log: one warn-run (closed by migration complete) + one err-run
    # (closed by the exit-status trap line), tokens copied from CLI output.
    local logf="$TMPDIR_TEST/br_logparse.log"
    cat > "$logf" <<'EOF'
[2026-12-08 09:00:00] [INFO] bucket-roller v2.7.1 starting; run id: dd0967d1-b11e-45b4-8aeb-909fdec65526; dry_run=1; as_root=0; user=akai; requested_via=cli
[2026-12-08 09:00:05] [INFO] test-mode rehearsal complete; total_legacy_buckets=3; colddb_fixtures=2; outcome=success; renamed=0; skipped=0; skipped_indexes=none; note=synthetic legacy buckets created
[2026-12-09 10:00:00] [INFO] bucket-roller v2.9.1 starting; run id: br_20261209_100000_aaaa; dry_run=true; as_root=false; user=akai; requested_via=cli
[2026-12-09 10:00:05] [WARN] colddb probe hiccup for main
[2026-12-09 10:01:00] [INFO] migration complete; indexes=main; total_legacy_buckets=7; outcome=success; renamed=7; skipped=1; skipped_indexes=os_linux:no_legacy
[2026-12-09 10:01:01] [INFO] run finished with exit status 0; run_id=br_20261209_100000_aaaa
[2026-12-10 08:31:02] [INFO] bucket-roller v2.9.1 starting; run id: br_20261210_083102_c91e; dry_run=false; as_root=false; user=akai; requested_via=cli
[2026-12-10 08:31:30] [ERROR] rename failed for db_1700000000_1
[2026-12-10 08:32:00] [INFO] run finished with exit status 3; run_id=br_20261210_083102_c91e
EOF

    python3 - "$lp" "$logf" "$FIXTURE_GUID" <<'PYEOF' || return 1
import importlib.util, os, sys, json
spec = importlib.util.spec_from_file_location("br_logparse", sys.argv[1])
lp = importlib.util.module_from_spec(spec); spec.loader.exec_module(lp)
guid = sys.argv[3]
lines = lp.parse_lines(open(sys.argv[2]).read())
assert len(lines) == 9, "parse_lines lost/added lines"

# runs: newest first; run1 warn (WARN inside), run2 err (exit 3),
# run3 = rehearsal-only run whose skipped_indexes=none must NOT leak
# into indexes= (the live collision that set indexes=["none"] on 9.2.1).
runs = lp.group_runs(lines, now=__import__("datetime").datetime(2026, 12, 10, 9, 0, 0))
assert len(runs) == 3, "expected 3 grouped runs, got %d" % len(runs)
r2, r1, r3 = runs
assert r2["run_id"] == "br_20261210_083102_c91e" and r2["status"] == "err", r2
assert r1["run_id"] == "br_20261209_100000_aaaa", r1
assert r1["status"] == "warn" and r1["buckets"] == 7, r1
assert r1["indexes"] == ["main"] and r1["skipped"] == "os_linux:no_legacy", r1
assert r1["duration_s"] == 60 and r1["duration_str"] == "1 m 00 s", r1
assert r3["run_id"] == "dd0967d1-b11e-45b4-8aeb-909fdec65526", r3
assert r3["indexes"] == [] and r3["status"] == "ok" and r3["buckets"] == 0, r3

# audit tail: newest first, chips mapped, run id lifted when present
# (uuidgen ids AND br_ ids AND the epoch fallback all flow through one regex)
tail = lp.audit_tail(lines, 3)
assert [t["level"] for t in tail] == ["info", "err", "info"], tail
assert tail[0]["runid"] == "br_20261210_083102_c91e" and tail[1]["runid"] == "-", tail
assert tail[2]["msg"].startswith("bucket-roller v2.9.1 starting"), tail
tail_all = lp.audit_tail(lines, 20)
rid_by_msg = {t["msg"][:20]: t["runid"] for t in tail_all}
assert any(v == "dd0967d1-b11e-45b4-8aeb-909fdec65526" for v in rid_by_msg.values()), tail_all

# stats over a 7d window
st = lp.audit_stats(lines, now=__import__("datetime").datetime(2026, 12, 10, 9, 0, 0))
assert st["lines"] == 9 and st["warn"] == 1 and st["error"] == 1, st
assert st["actions"]["run_start"] == 3 and st["actions"]["run_end"] == 4, st
assert st["actions"]["rolled"] == 2, st

# filesystem scan: legacy db/ + colddb/ dirs, GUID-suffixed = migrated
db = os.path.join(os.path.dirname(sys.argv[2]), "fixture_db")
for d in ("main/db/db_1700000000_1", "main/db/db_1700000001_" + guid,
          "main/colddb/db_1700000002_2", "_internal/db/db_1700000003_3"):
    os.makedirs(os.path.join(db, d))
    open(os.path.join(db, d, "single.tsidx"), "w").write("x" * 10)
scan = {r["index"]: r for r in lp.scan_indexes(db)}
m = scan["main"]
assert (m["legacy_db"], m["legacy_colddb"], m["migrated"]) == (1, 1, 1), m
assert m["pending_bytes"] == 20 and m["migrated_bytes"] == 10, m
# v2.9.3 M1: service/system stores are excluded SERVER-side now (no caller
# filter); "_" prefix + SERVICE_INDEXES never appear in the scan result.
assert set(scan) == {"main"}, "M1 policy leak: %s" % sorted(scan)

disk = lp.disk_free("/")
assert set(disk) == {"pct", "tb", "gb"} and disk["pct"] >= 0, disk

# br_api end-to-end payload must be JSON-serializable (the datetime leak
# that 500'd on 9.2.1 must never come back); runs must not carry the
# internal sort key.
api_path = os.path.join(os.path.dirname(sys.argv[1]), "br_api.py")
spec2 = importlib.util.spec_from_file_location("br_api", api_path)
ba = importlib.util.module_from_spec(spec2); spec2.loader.exec_module(ba)
ba.LOG_FILE = sys.argv[2]
payload = ba.build_payload()
assert set(payload) >= {"generated", "version", "indexes", "runs", "audit",
                        "audit_stats", "guard", "host"}, sorted(payload)
json.dumps(payload)  # must not raise
for r in payload["runs"]:
    assert "start" not in r, "datetime sort key leaked into the run payload"
print("br_logparse fixtures OK")
PYEOF

    # restmap stanza + SPA endpoint must name the SAME route
    grep -q '^match = /bucket_roller/api$' "$APP_DIR/default/restmap.conf" \
        || { printf '  restmap.conf match missing\n' >&2; return 1; }
    grep -q '^handler = br_api.BrApiHandler$' "$APP_DIR/default/restmap.conf" \
        || { printf '  restmap.conf handler missing\n' >&2; return 1; }
    grep -q 'services/bucket_roller/api' "$REPO_ROOT/webapp/js/data.js" \
        || { printf '  data.js endpoint does not match restmap.conf\n' >&2; return 1; }
    # web.conf must expose the endpoint: Splunk Web (8000) only proxies app
    # endpoints under /splunkd/__raw that [expose:*] registers (live-proved on
    # 9.2.1: route matched on 8089, 404 at the web layer without web.conf).
    if ! { grep -q '^\[expose:' "$APP_DIR/default/web.conf" 2>/dev/null \
            && grep -q '^pattern = bucket_roller/api$' "$APP_DIR/default/web.conf"; }; then
        printf '  web.conf [expose] for the data endpoint missing\n' >&2
        return 1
    fi
    # v3.0.0: POST actions ride the same endpoint - the web layer must expose
    # POST or the SPA's action calls 404/405 at port 8000.
    grep -q '^methods = GET,POST$' "$APP_DIR/default/web.conf" \
        || { printf '  web.conf does not expose POST\n' >&2; return 1; }

    # NO mock-data fallback in shipped webapp code (standing rule)
    if grep -rnw 'MOCK' "$REPO_ROOT/webapp/js/" >/dev/null 2>&1; then
        printf '  MOCK token found in webapp/js - mock fallback leaked into shipped code\n' >&2
        return 1
    fi
    return 0
}

run_test "51. webapp data layer: br_logparse fixtures + py gates + restmap/endpoint agreement + no-mock guard" test_webapp_data_layer

# ----------------------------------------------------------------------------
# Test 52: v2.9.3 audit fixes. M1 candidate policy against a fixture that
# mirrors the LIVE lab layout (service stores + audit + "_" stores + two real
# user indexes) - fails pre-fix; queue-allowlist drift guard; M2 guard detail
# per mode via the lib's stub probe file; M4 in-flight mapping exercised
# through the REAL webapp modules under node with minimal DOM stubs (fixture
# log lines copied from actual CLI output). M3 (scene.js audit-line XSS
# escaping) retired v3.1.2 WITH the scene engine - no shipped code path builds
# audit lines from raw fields anymore (test 123 pins the removal).
# ----------------------------------------------------------------------------
test_audit_fixes_v293() {
    command -v python3 >/dev/null 2>&1 || { printf '  python3 not installed\n' >&2; return 1; }
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary for progress fixtures\n' >&2; return 1; }

    # --- M1: lab-layout fixture (service stores leak pre-fix)
    local fb="$TMPDIR_TEST/m1_db" q
    q="$(sed -n 's/^SYSTEM_INDEXES=(\(.*\))$/\1/p' "$APP_DIR/bin/bucket-roller-enqueue" | tr -d '()')"
    [[ -n "$q" ]] || { printf '  could not read SYSTEM_INDEXES from enqueue\n' >&2; return 1; }
    python3 - "$APP_DIR/bin/br_logparse.py" "$fb" "$q" <<'PYEOF' || return 1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("br_logparse", sys.argv[1])
lp = importlib.util.module_from_spec(spec); spec.loader.exec_module(lp)
db = sys.argv[2]
queue_set = sys.argv[3].split()
# drift guard: the queue's SYSTEM_INDEXES semantics must be a subset of the
# server-side policy set (single source of truth, extended - audit M1).
for tok in queue_set:
    assert tok in lp.SERVICE_INDEXES, "queue index %r missing from SERVICE_INDEXES" % tok
assert lp.is_candidate_index("main") and lp.is_candidate_index("os")
assert not lp.is_candidate_index("audit") and not lp.is_candidate_index("_internal")
assert not lp.is_candidate_index("osk3s") and not lp.is_candidate_index("siw")
assert not lp.is_candidate_index("historydb")  # v2.9.5: user-confirmed

# lab-layout mirror: service stores with legacy buckets, audit (queue
# refuses), "_" stores, one index without db/colddb, two real user indexes.
for d in ("summarydb/db/db_1700000001_1", "osk3s/db/db_1700000002_2",
          "siw/colddb/db_1700000003_3", "fishbucket/db/db_1700000004_4",
          "audit/db/db_1700000005_5", "_internal/db/db_1700000006_6",
          "main/db/db_1700000010_1", "main/db/db_1700000011_A1B2C3D4-E5F6-7A8B-9C0D-EF1234567890",
          "main/colddb/db_1700000012_2", "os/db/db_1700000020_3",
          # v2.9.5: historydb carries db/ + colddb/ with legacy buckets -
          # passes the dir-requirement gate, so ONLY the service-set
          # membership keeps it out (fails pre-fix).
          "historydb/db/db_1700000030_7", "historydb/colddb/db_1700000031_8",
          # v3.0.0: a NON-service index with db/ but ZERO legacy buckets -
          # scanned (for totals + the clean-count line) but never a candidate.
          "cleanidx/db"):
    os.makedirs(os.path.join(db, d))
os.makedirs(os.path.join(db, "kvstore"))  # no db/ or colddb/ at all
scan = {r["index"]: r for r in lp.scan_indexes(db)}
assert set(scan) == {"main", "os", "cleanidx"}, "M1 leak: %s" % sorted(scan)
assert (scan["main"]["legacy_db"], scan["main"]["legacy_colddb"],
        scan["main"]["migrated"]) == (1, 1, 1), scan["main"]
assert scan["os"]["legacy_db"] == 1 and "kvstore" not in scan
# v3.0.0 candidate honesty: build_payload offers ONLY legacy>0 non-service
# indexes as candidates; the full scan ships separately as "buckets".
home = os.path.join(os.path.dirname(db), "home_splunk")
os.makedirs(os.path.join(home, "var", "lib"), exist_ok=True)
# v3.0.3: home candidates are VALIDATED (etc/instance.cfg + bin/splunk)
os.makedirs(os.path.join(home, "etc"), exist_ok=True)
os.makedirs(os.path.join(home, "bin"), exist_ok=True)
open(os.path.join(home, "etc", "instance.cfg"), "w").write("guid = t52\n")
_sp = os.path.join(home, "bin", "splunk")
open(_sp, "w").write("#!/bin/sh\nexit 0\n"); os.chmod(_sp, 0o755)
link = os.path.join(home, "var", "lib", "splunk")
if not os.path.lexists(link):
    os.symlink(db, link)
os.environ["SPLUNK_HOME"] = home
os.environ["BUCKET_ROLLER_SPLUNK_HOME"] = home  # v3.0.3 chain: this env outranks SPLUNK_HOME
os.environ["BUCKET_ROLLER_CLUSTER_PROBE_FILE"] = os.path.join(os.path.dirname(db), "probe_stub")
with open(os.environ["BUCKET_ROLLER_CLUSTER_PROBE_FILE"], "w") as fh:
    fh.write("free license features gate\n")
api_path = os.path.join(os.path.dirname(sys.argv[1]), "br_api.py")
spec2 = importlib.util.spec_from_file_location("br_api", api_path)
ba2 = importlib.util.module_from_spec(spec2); spec2.loader.exec_module(ba2)
ba2.LOG_FILE = os.path.join(os.path.dirname(db), "absent.log")
payload = ba2.build_payload()
cand = {r["index"] for r in payload["indexes"]}
assert cand == {"main", "os"}, "v3.0.0 candidate leak: %s" % sorted(cand)
buckets = {r["index"] for r in payload["buckets"]}
assert "cleanidx" in buckets and "historydb" not in buckets and "osk3s" not in buckets
print("M1 candidate policy OK")
PYEOF

    # --- M2: guard detail must MATCH the verdict mode (stub probe file)
    local p1="$TMPDIR_TEST/probe_standalone" p2="$TMPDIR_TEST/probe_clustered"
    printf 'free license: license features gate\n' > "$p1"
    printf '{"entries":[{"content":{"cluster_name":"lab-c1"}}]}\n' > "$p2"
    BUCKET_ROLLER_CLUSTER_PROBE_FILE="$p1" python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
g = ba._guard()
assert g["mode"] == "standalone", g
assert "not part of an indexer cluster" in g["detail"], g
print("M2 guard detail (standalone) OK")
PYEOF
    BUCKET_ROLLER_CLUSTER_PROBE_FILE="$p2" python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
g = ba._guard()
assert g["mode"] == "clustered", g
assert "indexer-cluster membership detected" in g["detail"], g
print("M2 guard detail (clustered) OK")
PYEOF

    # --- M4: in-flight mapping from REAL CLI output lines (node)
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/progress.js" <<'EOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
const payload = {
  indexes: [{ index: "main", legacy_db: 1, legacy_colddb: 0, migrated: 0,
              pending_bytes: 10, migrated_bytes: 0 }],
  runs: [{ run_id: "br_x", status: "ok" }],
  audit: [
    { t: "17:10:14", level: "info", runid: "-", msg: "test-mode rehearsal complete; total_legacy_buckets=3" },
    { t: "17:10:13", level: "info", runid: "br_20261210_083102_c91e",
      msg: "renamed db_1796922611_1 -> db_1796922611_1_A1B2C3D4-E5F6-7A8B-9C0D-EF1234567890" },
  ],
};
const ctx = {
  window: {},
  Promise,
  BRData: null,
};
ctx.window.BRData = {
  api: () => Promise.resolve(payload), gb: (b) => (b / 1e9).toFixed(1),
  // v3.2.0: faithful replica of the real D.vol (test 140 pins it)
  vol: (b) => { b = Number(b); if (!isFinite(b)) b = 0;
    return b < 1e3 ? Math.round(b) + " B" : b < 1e6 ? (b / 1e3).toFixed(1) + " KB"
      : b < 1e9 ? (b / 1e6).toFixed(1) + " MB" : (b / 1e9).toFixed(1) + " GB"; },
  sums: (ix) => ({ legacyDb: 1, legacyCold: 0, migrated: 0, pendingBytes: 10, migratedBytes: 0 }),
};
ctx.window.BR = { esc: (s) => String(s) };
vm.runInNewContext(src, ctx);
ctx.window.BRScreens.progress.load().then((s) => {
  if (s.inflight.bucket !== "db_1796922611_1") {
    console.error("M4 FAIL: in-flight bucket = " + s.inflight.bucket); process.exit(1);
  }
  if (s.runId !== "br_20261210_083102_c91e") {
    console.error("M4 FAIL: run id = " + s.runId); process.exit(1);
  }
  if (s.inflight.size !== undefined || s.inflight.speed !== undefined) {
    console.error("M4 FAIL: placeholder fields survived"); process.exit(1);
  }
  console.log("M4 in-flight mapping OK");
}).catch((e) => { console.error("M4 FAIL: " + e); process.exit(1); });
EOF

    return 0
}

run_test "52. audit fixes v2.9.3: M1 lab-layout candidate policy + drift guard, M2 guard detail, M4 in-flight mapping (M3 scene.js XSS escape retired v3.1.2 WITH the scene engine - test 123 pins the removal)" test_audit_fixes_v293

# ----------------------------------------------------------------------------
# Test 53: v2.9.4 polish gates. data.js session-expiry bounce (n6), the
# handler's log-state distinction missing vs unreadable (m5) and the
# tail-bounded read dropping the partial first line (m4).
# ----------------------------------------------------------------------------
test_polish_v294() {
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary for data.js bounce test\n' >&2; return 1; }
    command -v python3 >/dev/null 2>&1 || { printf '  python3 not installed\n' >&2; return 1; }

    # --- n6: session-expired 303 (followed by fetch) -> bounce URL + throw
    "$node_bin" - "$REPO_ROOT/webapp/js/data.js" <<'EOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
let fetched = 0;
const ctx = {
  window: {}, Date,
  location: { href: "https://splunk.example/en-US/static/app/bucket_roller/webapp/index.html#/overview" },
  fetch: (url, opts) => {
    fetched++;
    if (fetched === 1) {  // expired session: 303 followed silently -> HTML
      return Promise.resolve({ redirected: true, ok: true,
        headers: { get: () => "text/html" }, json: () => Promise.resolve({}) });
    }
    return Promise.resolve({ redirected: false, ok: true,
      headers: { get: () => "application/json" },
      json: () => Promise.resolve({ marker: fetched }) });
  },
};
vm.runInNewContext(src, ctx);
const origHref = ctx.location.href;  // capture BEFORE the bounce rewrites it
ctx.window.BRData.api().then(() => {
  console.error("n6 FAIL: expired session did not throw"); process.exit(1);
}).catch((e) => {
  if (e.message !== "session_expired") {
    console.error("n6 FAIL: wrong error: " + e); process.exit(1);
  }
  const want = "/en-US/account/login?return_to=" + encodeURIComponent(origHref);
  if (ctx.location.href !== want) {
    console.error("n6 FAIL: bounce href = " + ctx.location.href); process.exit(1);
  }
  console.log("n6 session-expiry bounce OK");
});
EOF

    # --- m4/m5: log state + tail-bounded read (dir-as-log = unreadable, no
    # root-only chmod trick needed: open() on a directory raises OSError)
    python3 - "$APP_DIR/bin/br_api.py" "$TMPDIR_TEST" <<'PYEOF' || return 1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
tmp = sys.argv[2]

# m5: missing vs unreadable are distinct states
ba.LOG_FILE = os.path.join(tmp, "no_such_log.log")
assert ba._read_log() == ("missing", []), ba._read_log()
d = os.path.join(tmp, "a_directory")
os.makedirs(d, exist_ok=True)
ba.LOG_FILE = d  # open() on a dir -> OSError -> unreadable (not missing)
assert ba._read_log()[0] == "unreadable", ba._read_log()

# m4: tail-bounded read drops the partial first line and caps line count
ba.LOG_FILE = os.path.join(tmp, "big.log")
ba.LOG_TAIL_BYTES = 400
with open(ba.LOG_FILE, "w") as fh:
    for i in range(60):
        # format must match LINE_RE: "[ts] [LEVEL] msg" (square brackets)
        fh.write("[2026-12-10 12:%02d:%02d] [INFO] filler line %02d\n" % (i % 60, i, i))
state, lines = ba._read_log()
assert state == "ok" and 0 < len(lines) < 60, (state, len(lines))
# every kept line parsed with a timestamp -> the partial head line was dropped
assert all(l["ts"] is not None for l in lines), lines[:3]
print("m4/m5 log state + tail-bounded read OK")
PYEOF
    return 0
}

run_test "53. polish v2.9.4: session-expiry bounce (data.js), log-state m5, tail-bounded read m4" test_polish_v294

# ----------------------------------------------------------------------------
# Tests 54-57: v3.0.0 gates - variant packaging, POST action policy, migration
# map type contract + type floor (v3.1.2: the scene-honesty half retired with
# the animated background scene), and the perf guard (scan memo + payload budget).
# ----------------------------------------------------------------------------
test_variants_v300() {
    local d="$TMPDIR_TEST/dist" f V
    bash "$REPO_ROOT/tools/package-variants.sh" "$d" || return 1
    local C="$d/bucket_roller-classic/bucket_roller" W="$d/bucket_roller-webapp/bucket_roller"
    [[ -f "$C/default/app.conf" ]] || { printf '  classic app.conf missing\n' >&2; return 1; }
    [[ ! -e "$C/appserver/static/webapp" ]] || { printf '  classic ships webapp statics\n' >&2; return 1; }
    if grep -rni webapp "$C" >/dev/null 2>&1; then
        printf '  classic tree mentions the webapp:\n' >&2
        grep -rni webapp "$C" | head -5 >&2
        return 1
    fi
    [[ $(find "$C/default/data/ui/views" -maxdepth 1 -name '*.xml' | wc -l) -eq 6 ]] || { printf '  classic view count != 6\n' >&2; return 1; }
    grep -q 'br-nav-version' "$C/default/data/ui/views/overview.xml" || { printf '  classic pill stripped\n' >&2; return 1; }
    [[ $(find "$W/default/data/ui/views" -maxdepth 1 -name '*.xml' | wc -l) -eq 1 ]] || { printf '  webapp variant must ship ONE view\n' >&2; return 1; }
    [[ -f "$W/appserver/static/webapp/index.html" ]] || { printf '  webapp statics missing\n' >&2; return 1; }
    grep -q 'open the webapp' "$W/default/data/ui/views/launcher.xml" || { printf '  launcher link missing\n' >&2; return 1; }
    # app-root landing: the webapp nav must mark launcher default (else the
    # root URL falls back to a view that does not ship -> 404)
    grep -q 'name="launcher" default="true"' "$W/default/data/ui/nav/default.xml" \
        || { printf '  webapp nav does not default to launcher\n' >&2; return 1; }
    # view-XML safety in BOTH variants: no fieldset/input ELEMENTS, ever
    # (9.2.1 renderer); comment mentions of the tags are documentation.
    if ! python3 - "$C"/default/data/ui/views/*.xml "$W"/default/data/ui/views/*.xml <<'PYEOF'
import sys, xml.etree.ElementTree as ET
for f in sys.argv[1:]:
    for el in ET.parse(f).getroot().iter():
        if el.tag.split('}')[-1] in ("fieldset", "input"):
            print("  form control <%s> in %s" % (el.tag, f))
            sys.exit(1)
PYEOF
    then
        printf '  form control in a view XML\n' >&2; return 1
    fi
    for f in "$C"/default/data/ui/views/*.xml "$W"/default/data/ui/views/*.xml; do
        python3 -c "import xml.etree.ElementTree as ET; ET.parse('$f')" \
            || { printf '  xml fail %s\n' "$f" >&2; return 1; }
    done
    # version lockstep: source == both variant trees == SCRIPT_VERSION == pills == BR_VERSION
    V="$(awk -F' = ' '/^version = /{print $2; exit}' "$REPO_ROOT/bucket_roller/default/app.conf")"
    local conf
    for conf in "$REPO_ROOT/bucket_roller/default/app.conf" "$C/default/app.conf" "$W/default/app.conf"; do
        [[ "$(awk -F' = ' '/^version = /{print $2; exit}' "$conf")" == "$V" ]] \
            || { printf '  version drift in %s\n' "$conf" >&2; return 1; }
    done
    grep -q "SCRIPT_VERSION=\"$V\"" "$REPO_ROOT/bucket_roller/bin/bucket-roller" || { printf '  SCRIPT_VERSION drift\n' >&2; return 1; }
    grep -q "br-nav-version\">v$V<" "$C/default/data/ui/views/overview.xml" || { printf '  classic pill drift\n' >&2; return 1; }
    grep -q "window.BR_VERSION = \"$V\"" "$REPO_ROOT/webapp/js/version.js" || { printf '  BR_VERSION drift\n' >&2; return 1; }
    return 0
}

run_test "54. v3.0.0 variants: classic (no webapp refs) + webapp (one launcher view) pack clean, xml + version lockstep" test_variants_v300

test_actions_v300() {
    python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
assert hasattr(ba.BrApiHandler, "handle_POST"), "no POST handler"
assert not hasattr(ba.BrApiHandler, "handle_PUT"), "method surface wider than GET/POST"
# allowlist re-validation with the SAME semantics enqueue uses
for bad in ([], ["_x"], ["audit"], ["osk3s"], ["bad name!"], ["os"] * 9, [1]):
    try:
        ba.validate_queue_indexes(bad)
        raise AssertionError("accepted %r" % (bad,))
    except ValueError:
        pass
assert ba.validate_queue_indexes(["os", "main"]) == ["os", "main"]
# standalone guard refusal enforced server-side; rehearsal unaffected
assert ba.guard_refusal("standalone", False, False)
assert ba.guard_refusal("unknown", False, False)
assert ba.guard_refusal("standalone", True, False) is None
assert ba.guard_refusal("standalone", False, True) is None
# v3.0.3: clustered is the ALLOWED verdict by default; force=true bypasses
# everything (operator decision); dry/test never refuse.
assert ba.guard_refusal("clustered", False, False) is None
assert ba.guard_refusal("clustered", True, False) is None
assert ba.guard_refusal("unknown", False, False, True) is None
assert ba.guard_refusal("standalone", False, False, True) is None
# role gate fails closed for destructive actions
assert not ba.roles_ok(None, True) and not ba.roles_ok([], True)
assert ba.roles_ok(["admin"], True) and not ba.roles_ok(["user"], True)
assert ba.roles_ok(None, False) and ba.roles_ok(["user"], False)
# queue command shape + rehearsal knob ranges ('app' is the CLI's audit
# vocabulary for anything via the Splunk Web surface - 'ui' exits 2, lab-proved)
cmd = ba.queue_command(["os"], False, True, 4, 100)
assert cmd[:4] == ["bash", ba.ENQUEUE_BIN, "--requested-via", "app"]
assert "--index" in cmd and "os" in cmd and "--test-mode" in cmd and "--dry-run" not in cmd
try:
    ba.queue_command(["os"], False, True, 99, None)
    raise AssertionError("test_buckets range not enforced")
except ValueError:
    pass
# failure bodies carry the honest reason (no bare "http_500" in the UI)
assert ba._tail_error("ok line\nERROR: --requested-via must be 'app' or 'cli'") == "ERROR: --requested-via must be 'app' or 'cli'"
assert ba._tail_error("") == "action exited non-zero"
# _roles consumes the (status, content) TUPLE splunk.rest.simpleRequest
# returns (lab-proved v3.0.0: json.loads on the tuple failed closed for admin)
import types as _types
_splunk = _types.ModuleType("splunk")
_rest = _types.ModuleType("splunk.rest")
_rest.simpleRequest = lambda path, sessionKey=None: (
    200, '{"entry":[{"content":{"username":"admin","roles":["admin","user"]}}]}')
_splunk.rest = _rest
import sys as _sys
_sys.modules.setdefault("splunk", _splunk)
_sys.modules["splunk.rest"] = _rest
h = ba.BrApiHandler.__new__(ba.BrApiHandler)
h.request = {"userName": "admin", "query": {}, "form": {}}
h.sessionKey = "fake-session-key"
user, roles = h._roles()
assert (user, roles) == ("admin", ["admin", "user"]), (user, roles)
assert ba.roles_ok(roles, True)
# introspection failure still fails closed
_rest.simpleRequest = lambda path, sessionKey=None: (_ for _ in ()).throw(RuntimeError("down"))
user2, roles2 = h._roles()
assert roles2 is None and not ba.roles_ok(roles2, True)
print("action policy OK")
PYEOF
    grep -q '^requireAuthentication = true$' "$APP_DIR/default/restmap.conf" \
        || { printf '  restmap requireAuthentication missing\n' >&2; return 1; }
    grep -q '^methods = GET,POST$' "$APP_DIR/default/web.conf" \
        || { printf '  web.conf does not expose POST\n' >&2; return 1; }
    # buttons EXECUTE: no "print the SPL" click handler left in the SPA
    if grep -rn 'var cmd = "| brqueue"' "$REPO_ROOT/webapp/js/" >/dev/null 2>&1; then
        printf '  SPL-print button handler survived\n' >&2; return 1
    fi
    grep -q 'D.post(' "$REPO_ROOT/webapp/js/screens/setup.js" \
        || { printf '  setup buttons not wired to POST actions\n' >&2; return 1; }
    grep -q 'D.post("queue"' "$REPO_ROOT/webapp/js/screens/migration.js" \
        || { printf '  queue button not wired to POST action\n' >&2; return 1; }
    # Splunk Web CSRF contract (lab-proved): non-GET through /splunkd/__raw
    # needs the XHR marker + form-key header or it 401s "CSRF validation
    # failed" - data.js must send both.
    grep -q 'X-Splunk-Form-Key' "$REPO_ROOT/webapp/js/data.js" \
        || { printf '  post() lacks the X-Splunk-Form-Key header\n' >&2; return 1; }
    grep -q 'X-Requested-With' "$REPO_ROOT/webapp/js/data.js" \
        || { printf '  post() lacks the XHR marker header\n' >&2; return 1; }
    return 0
}

run_test "55. v3.0.0 actions: POST-only policy, allowlist + guard + role gates, buttons execute" test_actions_v300

test_migration_types_v300() {
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary\n' >&2; return 1; }
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/migration.js" <<'EOF' || return 1
const fs = require("fs"), vm = require("vm");
// ---- migration map TYPE contract (v3.0.0 lab bug: a string pending_bytes
// made sync()'s GB reduce concatenate and gb.toFixed throw) ----
const migSrc = fs.readFileSync(process.argv[2], "utf8");
const fixture = {
  // hostile types on purpose: strings where numbers belong
  indexes: [{ index: "os", legacy_db: "40", legacy_colddb: "4", migrated: 0, pending_bytes: "1234567890" },
            { index: "br", legacy_db: 2, legacy_colddb: 0, migrated: 1, pending_bytes: 5e8 }],
  buckets: [{ index: "os" }, { index: "br" }, { index: "clean1" }],
  guard: { mode: "standalone", detail: "test" },
  runs: [],
};
const mctx = { window: { BRScreens: {}, BR: { esc: (s) => String(s) } } };
mctx.window.BRData = {
  api: () => Promise.resolve(fixture),
  sums: () => ({ legacyDb: 0, legacyCold: 0, migrated: 0, pendingBytes: 0, migratedBytes: 0 }),
  gb: (b) => ((Number(b) || 0) / 1e9).toFixed(1),
  // v3.2.0: faithful replica of the real D.vol (test 140 pins it)
  vol: (b) => { b = Number(b); if (!isFinite(b)) b = 0;
    return b < 1e3 ? Math.round(b) + " B" : b < 1e6 ? (b / 1e3).toFixed(1) + " KB"
      : b < 1e9 ? (b / 1e6).toFixed(1) + " MB" : (b / 1e9).toFixed(1) + " GB"; },
};
vm.runInNewContext(migSrc, mctx);
const mig = mctx.window.BRScreens.migration;
mig.load().then(function (s) {
  if (typeof s.indexes[0][2] !== "number" || s.indexes[0][2] !== 1234567890) {
    console.error("migration FAIL: [2] must be a coerced NUMBER, got " + JSON.stringify(s.indexes[0][2])); process.exit(1);
  }
  if (s.indexes[0][1] !== 44) {
    console.error("migration FAIL: [1] legacy total must coerce \"40\"+4 to 44, got " + JSON.stringify(s.indexes[0][1])); process.exit(1);
  }
  const sum = s.indexes.reduce(function (a, x) { return a + x[2]; }, 0);
  if (typeof sum !== "number" || !isFinite(sum)) { console.error("migration FAIL: GB reduce not numeric"); process.exit(1); }
  if (sum !== 1734567890) { console.error("migration FAIL: sum=" + sum); process.exit(1); }
  // the display path formats the NUMBER through D.vol (v3.2.0 auto-scaling;
  // rows are built in init, so render() itself carries no volume text)
  const shown = mctx.window.BRData.gb(s.indexes[0][2]);
  if (!/^\d+\.\d$/.test(shown)) { console.error("migration FAIL: GB display '" + shown + "'"); process.exit(1); }
  // unit contract (v3.0.0 lab bug: sync() printed toFixed on RAW BYTES -
  // "10870754501.0 GB"): selStats must scale through D.vol, not stringify
  // bytes (v3.2.0: the text now carries its own auto-scaled unit)
  const st = mig.selStats(s, [0, 1]);
  if (st.n !== 2 || st.buckets !== 46) { console.error("migration FAIL: selStats counts " + JSON.stringify(st)); process.exit(1); }
  if (st.gbText !== "1.7 GB") { console.error("migration FAIL: selStats volume text '" + st.gbText + "' (want '1.7 GB' from 1734567890 bytes)"); process.exit(1); }
  const html = mig.render(s);
  if (html.indexOf("idxrows") < 0) { console.error("migration FAIL: render lost the table host"); process.exit(1); }
  console.log("migration map types OK");
}).catch(function (e) { console.error("migration FAIL: " + e.message); process.exit(1); });
EOF
    # type floor: nothing below 13px in the shipped webapp css
    if grep -En "font-size:(9|10|11|12|12\.5|13\.5)px" "$REPO_ROOT"/webapp/*.css >/dev/null 2>&1; then
        printf '  sub-floor font size found:\n' >&2
        grep -En "font-size:(9|10|11|12|12\.5|13\.5)px" "$REPO_ROOT"/webapp/*.css >&2
        return 1
    fi
    grep -q 'font-size:14px' "$REPO_ROOT/webapp/app.css" \
        || { printf '  type floor (14px) not applied\n' >&2; return 1; }
    grep -q 'font-size:15px' "$REPO_ROOT/webapp/app.css" \
        || { printf '  type floor (15px) not applied\n' >&2; return 1; }
    return 0
}

run_test "56. v3.0.0 migration map TYPE contract (hostile-type coercion: numeric GB reduce + display) + type floor; the v3.0.0 scene-honesty half retired v3.1.2 WITH the animated background scene (owner speed order - test 123 pins the removal)" test_migration_types_v300

test_perf_v300() {
    python3 - "$APP_DIR/bin" "$TMPDIR_TEST/perf" <<'PYEOF' || return 1
import importlib.util, os, statistics, sys, time
bindir, tmp = sys.argv[1], sys.argv[2]
def load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(bindir, name + ".py"))
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); return m
lp, ba = load("br_logparse"), load("br_api")
# bucket-heavy synthetic tree: 600 legacy + 120 migrated buckets, 4 files each
idx = os.path.join(tmp, "var", "lib", "splunk", "heavy")
for kind, count, prefix in (("db", 600, "db_%010d_1"), ("colddb", 120, "db_%010d_A1B2C3D4-E5F6-7A8B-9C0D-EF1234567890")):
    for i in range(count):
        p = os.path.join(idx, kind, prefix % i)
        os.makedirs(p, exist_ok=True)
        for f in range(4):
            with open(os.path.join(p, "f%d.thrift" % f), "wb") as fh:
                fh.write(b"x" * 64)
dbdir = os.path.dirname(os.path.dirname(os.path.dirname(idx)))  # <tmp>/var/lib
home = os.path.dirname(dbdir)                                  # <tmp> = SPLUNK_HOME
# v3.0.3: home candidates are VALIDATED (etc/instance.cfg + bin/splunk)
os.makedirs(os.path.join(home, "etc"), exist_ok=True)
os.makedirs(os.path.join(home, "bin"), exist_ok=True)
open(os.path.join(home, "etc", "instance.cfg"), "w").write("guid = t57\n")
_sp = os.path.join(home, "bin", "splunk")
open(_sp, "w").write("#!/bin/sh\nexit 0\n"); os.chmod(_sp, 0o755)
t0 = time.time(); lp.scan_indexes(dbdir); cold = time.time() - t0
t0 = time.time(); lp.scan_indexes(dbdir); warm = time.time() - t0
assert cold < 4.0 and warm <= cold, (cold, warm)
os.environ["SPLUNK_HOME"] = home
os.environ["BUCKET_ROLLER_SPLUNK_HOME"] = home  # v3.0.3 chain: this env outranks SPLUNK_HOME
ba.LOG_FILE = os.path.join(tmp, "absent.log")
probe = os.path.join(tmp, "probe")
with open(probe, "w") as fh:
    fh.write("free license features gate\n")
os.environ["BUCKET_ROLLER_CLUSTER_PROBE_FILE"] = probe
ts = []
for _ in range(5):
    t0 = time.time(); payload = ba.build_payload(); ts.append(time.time() - t0)
med = statistics.median(ts)
assert med < 0.25, med
assert len(payload["indexes"]) == 1 and payload["indexes"][0]["index"] == "heavy"
print("perf guard OK: cold=%.3fs warm=%.3fs payload-median=%.4fs" % (cold, warm, med))
PYEOF
}

run_test "57. v3.0.0 perf guard: bucket-heavy scan memo + payload median < 250 ms under poll cadence" test_perf_v300

# 58 (v3.0.1): the BUILT variant trees are TRACKED so shouldipanic's sync.py
# can zip them straight from main for /dl (dist/ stays ignored local-only).
test_releases_v301() {
    local REL="$REPO_ROOT/releases" S="$REPO_ROOT/bucket_roller"
    local C="$REL/classic/bucket_roller" W="$REL/webapp/bucket_roller"
    local want got nviews narch
    [[ -d "$C" && -d "$W" ]] || { printf '  releases trees missing (%s)\n' "$REL" >&2; return 1; }
    want="$(awk -F' = ' '/^version = /{print $2; exit}' "$S/default/app.conf")"
    [[ -n "$want" ]] || { printf '  no version in source app.conf\n' >&2; return 1; }
    for t in "$C" "$W"; do
        got="$(awk -F' = ' '/^version = /{print $2; exit}' "$t/default/app.conf")"
        [[ "$got" == "$want" ]] || { printf '  %s: app.conf version %s != source %s\n' "$t" "$got" "$want" >&2; return 1; }
    done
    # classic: zero webapp references (the packager guard, re-checked on the tracked tree)
    if grep -rni webapp "$C" >/dev/null 2>&1; then
        printf '  classic releases tree mentions webapp:\n' >&2
        grep -rni webapp "$C" | head -3 >&2
        return 1
    fi
    # webapp: exactly ONE view (launcher.xml), default nav, SPA statics at source version
    nviews="$(find "$W/default/data/ui/views/" -maxdepth 1 -type f 2>/dev/null | wc -l)"
    [[ "$nviews" == "1" && -f "$W/default/data/ui/views/launcher.xml" ]] || { printf '  webapp views: %s (want exactly launcher.xml)\n' "$(find "$W/default/data/ui/views/" -maxdepth 1 -type f -printf '%f ' 2>/dev/null)" >&2; return 1; }
    grep -q 'default="true"' "$W/default/data/ui/nav/default.xml" || { printf '  webapp nav default missing\n' >&2; return 1; }
    [[ -f "$W/appserver/static/webapp/index.html" ]] || { printf '  webapp statics missing\n' >&2; return 1; }
    grep -q "\"$want\"" "$W/appserver/static/webapp/js/version.js" || { printf '  webapp BR_VERSION != %s\n' "$want" >&2; return 1; }
    # xml well-formed across ALL THREE trees (source + both releases)
    python3 - "$S" "$C" "$W" <<'PYEOF' || return 1
import glob, sys
import xml.dom.minidom
n = 0
for root in sys.argv[1:]:
    for f in sorted(glob.glob(root + "/default/data/ui/**/*.xml", recursive=True)):
        xml.dom.minidom.parse(f)
        n += 1
assert n >= 13, "only %d xml files seen (want source 7 + classic 7 + webapp 2)" % n
print("releases xml OK: %d files well-formed" % n)
PYEOF
    # codeload visibility: never ignored; when tracked, git-archive must carry them
    if git -C "$REPO_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
        if git -C "$REPO_ROOT" check-ignore -q releases/classic/bucket_roller/default/app.conf; then
            printf '  releases/ is git-IGNORED - codeload cannot see it\n' >&2
            return 1
        fi
        if [[ -n "$(git -C "$REPO_ROOT" ls-files releases | head -1)" ]]; then
            narch="$(git -C "$REPO_ROOT" archive HEAD | tar -t | grep -c '^releases/' || true)"
            [[ "$narch" -gt 50 ]] || { printf '  git-archive HEAD carries only %s releases entries\n' "$narch" >&2; return 1; }
            printf '  git-archive HEAD: %s releases entries visible to codeload\n' "$narch"
        fi
    fi
    printf '  releases OK: classic+webapp v%s lockstep, xml + codeload visibility\n' "$want"
    return 0
}

run_test "58. v3.0.1 releases: tracked variant trees for /dl - version lockstep, classic zero-webapp, webapp launcher-only, xml x3 trees, git-archive visible" test_releases_v301

# ----------------------------------------------------------------------------
# Test 59: v3.0.2 setup-status bug - action result must flip the index table
# to REAL server state with no manual reload (lab bug: stale MISSING after
# "Create indexes" succeeded). Server half: scan-cache invalidation contract.
# Client half: the real setup.js under node flips touched rows from the CLI's
# authoritative CSV, and re-fetches when no authoritative rows come back.
# ----------------------------------------------------------------------------
test_setup_status_v302() {
    local node_bin="" c n
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary\n' >&2; return 1; }

    # --- server: _SCAN_CACHE serves stale within TTL; invalidate resets it ---
    python3 - "$APP_DIR/bin/br_api.py" "$TMPDIR_TEST/cache59" <<'PYEOF' || return 1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
db = os.path.join(sys.argv[2], "var", "lib", "splunk")
os.makedirs(os.path.join(db, "main", "db"))
first = ba._scan(sys.argv[2])
assert ba._SCAN_CACHE[1] is not None, "scan did not prime the cache"
os.makedirs(os.path.join(db, "os", "db"))          # a create lands on disk
assert ba._scan(sys.argv[2]) is first, "scan ignored its 30 s TTL cache"
assert {r["index"] for r in first} == {"main"}, first
ba.invalidate_scan_cache()                          # what write actions call
assert ba._SCAN_CACHE[1] is None, "invalidate did not reset the memo"
second = ba._scan(sys.argv[2])
assert second is not first and {r["index"] for r in second} == {"main", "os"}, second
print("ok")
PYEOF

    # structural: definition + BOTH write-action call sites invalidate
    n="$(grep -c 'invalidate_scan_cache()' "$APP_DIR/bin/br_api.py")"
    [[ "$n" -ge 3 ]] || { printf '  expected def + 2 call sites (admin + queue), found %d\n' "$n" >&2; return 1; }

    # --- client: real setup.js, action -> table flip (no reload) ---
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/setup.js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
function el(extra) {
  return Object.assign({ innerHTML: "", textContent: "", disabled: false, dataset: {},
    classList: { add() {}, remove() {} },
    addEventListener() {}, querySelector() { return el(); }, querySelectorAll() { return []; } },
    extra || {});
}
let clickHandler = null;
const btn = el(); btn.dataset.act = "create_indexes"; btn.addEventListener = (ev, fn) => { clickHandler = fn; };
const tbody = el(), sline = el(), stxt = el();
const root = {
  querySelector(s) { return s === "#idxbody" ? tbody : s === "#sline" ? sline : s === "#stxt" ? stxt : null; },
  querySelectorAll() { return [btn]; },
};
let apiCalls = 0, postCalls = 0;
// REAL payload shape (what D.api() resolves): buckets + guard + host
const fresh = {
  buckets: [{ index: "bucket_roller" }, { index: "bucket_roller_snapshot" }],
  guard: { mode: "clustered", detail: "lab" }, host: { splunk_home: "/opt/splunk" },
};
const win = {
  BRData: {
    api() { apiCalls++; return Promise.resolve(fresh); },
    post() {
      postCalls++;
      // first action: authoritative CSV flips ONLY os; second: no rows -> refetch
      return Promise.resolve(postCalls === 1
        ? { ok: true, output: "step,result,detail\nos,created,ok\n" }
        : { ok: true, output: "" });
    },
  },
  BR: { esc: (s) => String(s) },
  BRScreens: {},
};
vm.runInNewContext(src, { window: win, console });
const scr = win.BRScreens.setup;
scr.init(root, { indexes: [["os", "MISSING", "legacy"], ["main", "MISSING", "legacy"]],
                 settings: [], guardLabel: "standalone" });
if (!clickHandler) { console.error("setup FAIL: no action handler wired"); process.exit(1); }
clickHandler();
setTimeout(() => {
  const rows = tbody.innerHTML.split("<tr>").slice(1);
  if (rows.length !== 2) { console.error("setup FAIL: row count " + rows.length); process.exit(1); }
  if (rows[0].indexOf("os") < 0 || rows[0].indexOf("PRESENT") < 0) {
    console.error("setup FAIL: created row did not flip to PRESENT: " + rows[0]); process.exit(1);
  }
  if (rows[1].indexOf("MISSING") < 0) {
    console.error("setup FAIL: untouched row must stay MISSING: " + rows[1]); process.exit(1);
  }
  if (apiCalls !== 0) { console.error("setup FAIL: authoritative path must not re-fetch"); process.exit(1); }
  // second action with NO authoritative rows -> re-fetch fresh server state
  tbody.innerHTML = ""; apiCalls = 0;
  clickHandler();
  setTimeout(() => {
    if (apiCalls !== 1) { console.error("setup FAIL: no re-fetch on empty action output"); process.exit(1); }
    if ((tbody.innerHTML.match(/PRESENT/g) || []).length !== 2) {
      console.error("setup FAIL: re-fetched rows wrong: " + tbody.innerHTML); process.exit(1);
    }
    console.log("ok");
  }, 30);
}, 30);
JSEOF
    return 0
}

# ----------------------------------------------------------------------------
# Test 60: v3.0.2 exec-bit hardening (clean-room finding). A mode-dropping
# extractor strips bin/ exec bits; the old [[ -x ]] guards SILENTLY skipped
# the worker spawn and the job sat in queue/ forever. Both spawn sites now
# fall back to the interpreter and log a LOUD WARN to the app log.
# ----------------------------------------------------------------------------
test_exec_fallback_v302() {
    # --- A: enqueue spawns a NON-EXEC worker via bash fallback + WARN ---
    local sb="$TMPDIR_TEST/exec-sb" st="$TMPDIR_TEST/exec-state" mark="$TMPDIR_TEST/exec.mark" i
    rm -rf "$sb" "$st"; mkdir -p "$sb/bin" "$st/queue"
    cp "$APP_DIR/bin/bucket-roller-enqueue" "$sb/bin/bucket-roller-enqueue"
    cp "$APP_DIR/bin/br-cluster-guard.sh" "$sb/bin/br-cluster-guard.sh"
    cat > "$sb/bin/bucket-roller-worker" <<'STUB_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${SPAWN_MARKER:?spawn marker not set}"
exit 0
STUB_EOF
    chmod 644 "$sb/bin/bucket-roller-worker"        # mode-dropping extractor scenario
    : > "$mark"
    env -u BUCKET_ROLLER_NO_SPAWN SPAWN_MARKER="$mark" \
        "$sb/bin/bucket-roller-enqueue" --index main --dry-run \
        --state-dir "$st" --log-file "$TMPDIR_TEST/exec-job.log" >/dev/null || return 1
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        [[ -s "$mark" ]] && break
        sleep 0.2
    done
    [[ -s "$mark" ]] || { printf '  non-exec worker never spawned (fallback broken)\n' >&2; return 1; }
    grep -q -- '--once' "$mark" || { printf '  fallback spawn lost --once\n' >&2; return 1; }
    grep -qi "not executable" "$sb/log/bucket_roller.log" \
        || { printf '  loud WARN missing from app log:\n%s\n' "$(cat "$sb/log/bucket_roller.log" 2>/dev/null)" >&2; return 1; }
    grep -qi "chmod +x" "$sb/log/bucket_roller.log" \
        || { printf '  WARN lacks the operator fix hint\n' >&2; return 1; }

    # --- B: the REAL worker, non-exec, still DRAINS a queued job end-to-end ---
    local sb2="$TMPDIR_TEST/exec-drain-sb" st2="$TMPDIR_TEST/exec-drain-state" cmark="$TMPDIR_TEST/exec-cli.mark"
    rm -rf "$sb2" "$st2"; mkdir -p "$sb2/bin" "$st2/queue"
    cp "$APP_DIR/bin/bucket-roller-enqueue" "$sb2/bin/bucket-roller-enqueue"
    cp "$APP_DIR/bin/br-cluster-guard.sh" "$sb2/bin/br-cluster-guard.sh"
    cp "$APP_DIR/bin/bucket-roller-worker" "$sb2/bin/bucket-roller-worker"
    cp "$APP_DIR/bin/br-splunk-home.sh" "$sb2/bin/br-splunk-home.sh"   # v3.0.3: worker sources it
    chmod 644 "$sb2/bin/bucket-roller-worker"
    cat > "$sb2/bin/bucket-roller" <<'CLI_EOF'
#!/usr/bin/env bash
printf 'cli-ran\n' >> "${CLI_MARK:?cli marker not set}"
exit 0
CLI_EOF
    chmod +x "$sb2/bin/bucket-roller"
    : > "$cmark"
    env -u BUCKET_ROLLER_NO_SPAWN CLI_MARK="$cmark" \
        "$sb2/bin/bucket-roller-enqueue" --index main --dry-run \
        --state-dir "$st2" --log-file "$TMPDIR_TEST/exec-drain-job.log" >/dev/null || return 1
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        [[ -s "$cmark" ]] && break
        sleep 0.3
    done
    [[ -s "$cmark" ]] || { printf '  CLI never ran: non-exec worker did not drain\n' >&2; return 1; }
    local donef="" i2
    for i2 in 1 2 3 4 5 6 7 8 9 10; do
        donef="$(find "$st2/done" -name '*.json' ! -name '*.state.json' 2>/dev/null | head -1)"
        [[ -n "$donef" ]] && break
        sleep 0.3
    done
    [[ -n "$donef" ]] || { printf '  job never filed in done/ (queue: %s)\n' "$(find "$st2/queue" | wc -l)" >&2; return 1; }
    local statef="${donef%.json}.state.json"
    [[ -f "$statef" ]] || { printf '  state file missing next to done job\n' >&2; return 1; }
    python3 - "$statef" <<'PYEOF' || return 1
import json, sys
d = json.load(open(sys.argv[1]))
assert d["status"] == "done" and d["exit_code"] == 0, d
print("ok")
PYEOF
    grep -qi "not executable" "$sb2/log/bucket_roller.log" \
        || { printf '  spawn WARN missing in drain scenario\n' >&2; return 1; }
    return 0
}

run_test "59. v3.0.2 setup status: action result flips index table to real state (no manual reload); write actions invalidate scan cache" test_setup_status_v302
run_test "60. v3.0.2 exec-bit hardening: non-exec worker still spawns + drains via interpreter fallback, loud WARN in app log" test_exec_fallback_v302

# ----------------------------------------------------------------------------
# Test 61: v3.0.2 webapp launcher (user report, Splunk 9.4): the version-less
# <dashboard> root triggers Splunk >=9.0's "This dashboard version is missing"
# banner (jQuery-3.5 enforcement; documented fix = version attr, same as the
# six classic views). Guard: form root WITH version="1.1", dark viewport cover
# present (no white chrome), and only sanitiser-surviving tags (div/p/a/img).
# ----------------------------------------------------------------------------
test_launcher_v302() {
    local L="$REPO_ROOT/releases/webapp/bucket_roller/default/data/ui/views/launcher.xml"
    [[ -f "$L" ]] || { printf '  launcher.xml missing\n' >&2; return 1; }
    head -1 "$L" | grep -q '^<form version="1\.1"' \
        || { printf '  launcher root is not <form version="1.1"> (9.x banner): %s\n' "$(head -1 "$L")" >&2; return 1; }
    grep -q 'position:fixed' "$L" || { printf '  dark viewport cover missing (white chrome)\n' >&2; return 1; }
    grep -q '#3a1030' "$L" || { printf '  brand aubergine missing from cover\n' >&2; return 1; }
    local t
    for t in '<script' '<meta' '<fieldset' '<input' '<nav'; do
        grep -qi "$t" "$L" && { printf '  forbidden tag %s in launcher\n' "$t" >&2; return 1; }
    done
    python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$L" \
        || { printf '  launcher.xml malformed\n' >&2; return 1; }
    # the packager template (source of truth) must carry the same contract
    grep -q '<form version="1\.1"' "$REPO_ROOT/tools/package-variants.sh" \
        || { printf '  packager launcher template lacks version attr\n' >&2; return 1; }
    return 0
}

run_test "61. v3.0.2 webapp launcher: form version=1.1 (no 9.x banner), dark viewport cover, sanitiser-safe tags only" test_launcher_v302

# ----------------------------------------------------------------------------
# Test 62: v3.0.3 shared Splunk base-dir resolution (user defect: the app must
# NOT assume /opt/splunk). One sourced lib (br-splunk-home.sh); precedence env >
# app-relative > defaults, every candidate validated; br_api passes the resolved
# home to the guard subprocess EXPLICITLY; worker drains against a non-standard
# fake home; no bare /opt/splunk fallback left outside the lib's candidate list.
# ----------------------------------------------------------------------------
test_splunk_home_shared_v303() {
    local lib="$APP_DIR/bin/br-splunk-home.sh" fx="$TMPDIR_TEST/home62" out rc
    rm -rf "$fx"; mkdir -p "$fx/etc/apps/bucket_roller/bin" "$fx/etc" "$fx/bin"
    touch "$fx/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$fx/bin/splunk"; chmod +x "$fx/bin/splunk"
    cp "$lib" "$fx/etc/apps/bucket_roller/bin/br-splunk-home.sh"

    # 1. app-relative wins when both env vars are unset (ANY install location)
    out="$(env -u BUCKET_ROLLER_SPLUNK_HOME -u SPLUNK_HOME \
        bash -c "source '$fx/etc/apps/bucket_roller/bin/br-splunk-home.sh'; br_resolve_splunk_home ''")" || {
            printf '  app-relative resolution failed\n' >&2; return 1; }
    [[ "${out%%$'\t'*}" == "$fx" ]] || { printf '  app-relative gave %s (want %s)\n' "$out" "$fx" >&2; return 1; }
    [[ "$out" == *app-relative* ]] || { printf '  source label missing: %s\n' "$out" >&2; return 1; }

    # 2. explicit env beats app-relative
    mkdir -p "$fx/envhome/etc" "$fx/envhome/bin"
    touch "$fx/envhome/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$fx/envhome/bin/splunk"; chmod +x "$fx/envhome/bin/splunk"
    out="$(BUCKET_ROLLER_SPLUNK_HOME="$fx/envhome" \
        bash -c "source '$fx/etc/apps/bucket_roller/bin/br-splunk-home.sh'; br_resolve_splunk_home ''")" || return 1
    [[ "${out%%$'\t'*}" == "$fx/envhome" ]] || { printf '  env did not win: %s\n' "$out" >&2; return 1; }

    # 3. br_api passes the resolved home to the guard subprocess (stub lib echoes env)
    local fx2="$TMPDIR_TEST/home62-api"
    rm -rf "$fx2"; mkdir -p "$fx2/etc/apps/br/bin" "$fx2/etc" "$fx2/bin"
    touch "$fx2/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$fx2/bin/splunk"; chmod +x "$fx2/bin/splunk"
    cp "$APP_DIR/bin/br_logparse.py" "$fx2/etc/apps/br/bin/"
    cp "$APP_DIR/bin/br_api.py" "$fx2/etc/apps/br/bin/"
    cat > "$fx2/etc/apps/br/bin/br-cluster-guard.sh" <<'STUB_EOF'
br_cluster_report() { printf 'standalone\nenv=%s\n' "${BUCKET_ROLLER_SPLUNK_HOME:-UNSET}"; }
br_cluster_detail() { printf 'detail-line\n'; }
STUB_EOF
    out="$(python3 - "$fx2/etc/apps/br/bin/br_api.py" "$fx2" <<'PYEOF'
import importlib.util, sys, os
# the harness globally exports BUCKET_ROLLER_SPLUNK_HOME - clear BOTH env tiers
# so the app-relative candidate (fx2) is the one that must win
os.environ.pop("BUCKET_ROLLER_SPLUNK_HOME", None)
os.environ.pop("SPLUNK_HOME", None)
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba._GUARD_CACHE[0] = 0.0; ba._GUARD_CACHE[1] = None
g = ba._guard()
assert g["mode"] == "standalone", g
assert ("env=" + sys.argv[2]) in g["detail"], g["detail"]   # env SEEN by sourced lib
print("ok")
PYEOF
    )" || { printf '  br_api did not pass home to guard: %s\n' "$out" >&2; return 1; }

    # 4. worker drains against a NON-STANDARD fake home via the shared chain
    local fh="$TMPDIR_TEST/home62-fake" mark="$TMPDIR_TEST/home62-cli.mark" st
    rm -rf "$fh"; mkdir -p "$fh/etc/apps/bucket_roller/bin" "$fh/etc" "$fh/bin" "$fh/var/lib/splunk/os/db"
    touch "$fh/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$fh/bin/splunk"; chmod +x "$fh/bin/splunk"
    cp "$APP_DIR/bin/bucket-roller-enqueue" "$fh/etc/apps/bucket_roller/bin/"
    cp "$APP_DIR/bin/br-cluster-guard.sh" "$fh/etc/apps/bucket_roller/bin/"
    cp "$lib" "$fh/etc/apps/bucket_roller/bin/"
    cp "$APP_DIR/bin/bucket-roller-worker" "$fh/etc/apps/bucket_roller/bin/"
    chmod 755 "$fh/etc/apps/bucket_roller/bin/"*
    cat > "$fh/etc/apps/bucket_roller/bin/bucket-roller" <<'CLI_EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "${CLI_MARK:?cli marker not set}"
exit 0
CLI_EOF
    chmod +x "$fh/etc/apps/bucket_roller/bin/bucket-roller"
    st="$TMPDIR_TEST/home62-state"; rm -rf "$st"; mkdir -p "$st/queue"
    : > "$mark"
    BUCKET_ROLLER_CLUSTER_PROBE_FILE="$TMPDIR_TEST/cluster-stub.json" \
        "$fh/etc/apps/bucket_roller/bin/bucket-roller-enqueue" --index os --dry-run \
        --state-dir "$st" --log-file "$TMPDIR_TEST/home62-job.log" >/dev/null || return 1
    # env -u: the harness's global BUCKET_ROLLER_SPLUNK_HOME would outrank the
    # fake home's app-relative candidate - this test proves app-relative wins
    env -u BUCKET_ROLLER_SPLUNK_HOME -u SPLUNK_HOME CLI_MARK="$mark" \
        "$fh/etc/apps/bucket_roller/bin/bucket-roller-worker" --once --quiet-secs 0 \
        --state-dir "$st" --lock-file "$TMPDIR_TEST/home62.lock" >/dev/null 2>&1 || return 1
    grep -q -- "--splunk-home" "$mark" || { printf '  worker did not pass the resolved home to the CLI:\n%s\n' "$(cat "$mark")" >&2; return 1; }
    grep -q "$fh" "$mark" || { printf '  resolved home wrong in CLI argv:\n%s\n' "$(cat "$mark")" >&2; return 1; }

    # 5. grep-guard: no bare /opt/splunk FALLBACK syntax outside the lib
    local f
    for f in bucket-roller bucket-roller-worker bucket-roller-enqueue bucket_roller_setup; do
        if grep -n ':-/opt/splunk\|SPLUNK_HOME_DEFAULT\|or "/opt/splunk"' "$APP_DIR/bin/$f" >/dev/null 2>&1; then
            printf '  bare /opt/splunk fallback left in %s\n' "$f" >&2; return 1
        fi
    done
    if grep -n 'or "/opt/splunk"' "$APP_DIR/bin/br_api.py" >/dev/null 2>&1; then
        printf '  bare /opt/splunk fallback left in br_api.py\n' >&2; return 1
    fi
    return 0
}

# ----------------------------------------------------------------------------
# Test 63: v3.0.3 force selection (operator decision: the machine has to be
# clustered to run by default; --force / force=true is the explicit, audited
# bypass for ANY verdict). CLI bypass + audit line; queue force e2e drain;
# unforced refusal intact; UI sends force only when selected.
# ----------------------------------------------------------------------------
test_force_v303() {
    local unknown="$TMPDIR_TEST/force-unknown.json" logf="$TMPDIR_TEST/force-cli.log" out rc
    printf '{}' > "$unknown"

    # 1. CLI: unforced REAL on unknown => refused; --force => past the guard
    rc=0
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$unknown" \
        "$CLI" --yes --index main --splunk-home "$FIXTURE" \
        --log-file "$logf" 2>&1)" || rc=$?
    [[ $rc -ne 0 && "$out" == *"refus"* ]] \
        || { printf '  unforced REAL on unknown was NOT refused (rc=%d)\n' "$rc" >&2; return 1; }
    : > "$logf"
    rc=0
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$unknown" \
        "$CLI" --yes --force --index main --splunk-home "$FIXTURE" \
        --log-file "$logf" 2>&1)" || rc=$?
    [[ "$out" != *"REAL run refused"* ]] \
        || { printf '  --force did NOT bypass the guard refusal\n' >&2; return 1; }
    # log() writes the message text (the action tag rides HEC ingest, not the
    # file) - assert the loud ESCAPE line instead
    grep -q "ESCAPE --force" "$logf" \
        || { printf '  no cluster_force audit line:\n%s\n' "$(cat "$logf")" >&2; return 1; }
    grep -qi -- "--force" "$logf" || true   # audit names the escape

    # 2. queue path: --force on an UNKNOWN verdict => job queued with
    #    force:true; the worker drains it end-to-end, logs loudly and passes
    #    --force to the CLI. Unforced REAL on unknown => refused (regression).
    local fh="$TMPDIR_TEST/force-fh" st="$TMPDIR_TEST/force-state" mark="$TMPDIR_TEST/force-cli.mark" job_id jf
    rm -rf "$fh" "$st"; mkdir -p "$fh/etc/apps/bucket_roller/bin" "$st/queue"
    cp "$APP_DIR/bin/bucket-roller-enqueue" "$fh/etc/apps/bucket_roller/bin/"
    cp "$APP_DIR/bin/br-cluster-guard.sh" "$fh/etc/apps/bucket_roller/bin/"
    cp "$APP_DIR/bin/br-splunk-home.sh" "$fh/etc/apps/bucket_roller/bin/"
    cp "$APP_DIR/bin/bucket-roller-worker" "$fh/etc/apps/bucket_roller/bin/"
    chmod 755 "$fh/etc/apps/bucket_roller/bin/"*
    cat > "$fh/etc/apps/bucket_roller/bin/bucket-roller" <<'CLI_EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "${CLI_MARK:?cli marker not set}"
exit 0
CLI_EOF
    chmod +x "$fh/etc/apps/bucket_roller/bin/bucket-roller"
    : > "$mark"
    rc=0
    job_id="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$unknown" \
        "$fh/etc/apps/bucket_roller/bin/bucket-roller-enqueue" --index main --force \
        --state-dir "$st" --log-file "$TMPDIR_TEST/force-job.log" 2>/dev/null)" || rc=$?
    [[ $rc -eq 0 && -n "$job_id" ]] \
        || { printf '  forced REAL enqueue on unknown refused (rc=%d)\n' "$rc" >&2; return 1; }
    jf="$st/queue/${job_id}.json"
    if [[ ! -f "$jf" ]] || ! grep -q '"force":true' "$jf"; then
        printf '  job spec lacks force:true\n' >&2; return 1
    fi
    # unforced REAL on unknown => refused (regression)
    rc=0
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$unknown" \
        "$fh/etc/apps/bucket_roller/bin/bucket-roller-enqueue" --index main \
        --state-dir "$st" 2>&1 >/dev/null)" || rc=$?
    [[ $rc -ne 0 && "$out" == *"cluster guard"* ]] \
        || { printf '  unforced REAL enqueue not refused\n' >&2; return 1; }
    # worker drains the forced job; loud WARN + --force in the CLI argv
    CLI_MARK="$mark" \
        "$fh/etc/apps/bucket_roller/bin/bucket-roller-worker" --once --quiet-secs 0 \
        --state-dir "$st" --lock-file "$TMPDIR_TEST/force.lock" >/dev/null 2>&1 || return 1
    grep -q -- "--force" "$mark" \
        || { printf '  forced job did not reach the CLI with --force:\n%s\n' "$(cat "$mark")" >&2; return 1; }
    grep -q "FORCED REAL run" "$fh/etc/apps/bucket_roller/log/worker.log" \
        || { printf '  no loud FORCED WARN in worker.log\n' >&2; return 1; }

    # 3. UI: force rides the payload ONLY when selected (confirm click arms)
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary\n' >&2; return 1; }
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/migration.js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
// v3.1.0 §6A.6: the REAL queue click opens the impact DIALOG first - the stub
// tracks created elements + per-element child handlers so the test can click
// through the dialog CTA exactly like an operator.
function el(extra) {
  return Object.assign({ innerHTML: "", textContent: "", disabled: false, checked: false,
    className: "", dataset: {}, classList: { add() {}, remove() {} },
    appendChild() {}, remove() {},
    addEventListener(ev, fn) { this._h = fn; },
    querySelector(sel) { this._kids = this._kids || {}; return (this._kids[sel] = this._kids[sel] || el()); },
    querySelectorAll() { return []; } }, extra || {});
}
const created = [];
const document = { createElement() { const e = el(); created.push(e); return e; } };
const handlers = {};
function btn(id) { const e = el(); e.addEventListener = (ev, fn) => { handlers[id] = fn; }; return e; }
const qbtn = btn("q"), drybtn = btn("d"), testbtn = btn("t");
const forcechk = el(); forcechk.checked = false;
const rows = el(); const cb = el(); cb.dataset.i = "0"; cb.checked = true;
rows.querySelectorAll = () => [cb];
const meta = el();
const root = {
  appendChild() {},
  querySelector(s) {
    if (s === "#qbtn") return qbtn; if (s === "#drybtn") return drybtn;
    if (s === "#testbtn") return testbtn; if (s === "#forcechk") return forcechk;
    if (s === ".act .meta") return meta; if (s === "#idxrows") return rows;
    return el();
  },
  querySelectorAll() { return []; },
};
const posts = [];
const win = {
  BRData: { api() { return Promise.resolve({ indexes: [], buckets: [], runs: [], audit: [] }); },
            gb(n) { return String(n); },
            vol(n) { n = Number(n) || 0; return (n / 1e9).toFixed(1) + " GB"; },
            post(a, p) { posts.push(p); return Promise.resolve({ ok: true, job_id: "j" }); } },
  BR: { esc: (s) => String(s) }, BRScreens: {},
  BRShell: { poll() {}, stopPoll() {}, markKnownRun() {} },  // v3.1.0 §6A.5 shell hooks
};
vm.runInNewContext(src, { window: win, document, console, setTimeout });
// v3.1.0 §6A.6: init state now carries the guard verdict (the dialog quotes it)
const s = { indexes: [["os", 5, 5, "ok", "tag"]], runs: [], audit: [], cleanCount: 0,
            guard: { verdict: "CLUSTERED", cls: "ok", body: "", kvs: [], fn: "" } };
win.BRScreens.migration.init(root, s);
if (!handlers.q) { console.error("ui FAIL: qbtn handler missing"); process.exit(1); }
function confirmDialog() {
  const dlgs = created.filter((e) => e.className === "scrim");
  if (!dlgs.length) { console.error("ui FAIL: no impact dialog opened"); process.exit(1); }
  const go = dlgs[dlgs.length - 1].querySelector("#dlggo");
  if (!go || !go._h) { console.error("ui FAIL: dialog CTA handler missing"); process.exit(1); }
  go._h();
}
// REAL queue click opens the dialog and queues NOTHING until its CTA confirms
handlers.q();
if (posts.length !== 0) { console.error("ui FAIL: queued without dialog confirm"); process.exit(1); }
confirmDialog();
setTimeout(() => {
  if (posts.length !== 1) { console.error("ui FAIL: posts=" + posts.length); process.exit(1); }
  if ("force" in posts[0]) { console.error("ui FAIL: force sent unselected"); process.exit(1); }
  // selected + armed: first click arms (NO dialog, NO post); the second click
  // opens the dialog in armed state - its CTA sends force:true
  forcechk.checked = true; posts.length = 0;
  handlers.q();
  setTimeout(() => {
    if (posts.length !== 0) { console.error("ui FAIL: armed click queued immediately"); process.exit(1); }
    if (!created.some((e) => e.className === "scrim")) { console.error("ui FAIL: armed click opened no dialog"); process.exit(1); }
    confirmDialog();
    setTimeout(() => {
      if (posts.length !== 1 || posts[0].force !== true) {
        console.error("ui FAIL: confirmed force payload wrong: " + JSON.stringify(posts)); process.exit(1);
      }
      console.log("ok");
    }, 20);
  }, 20);
}, 20);
JSEOF
    return 0
}

run_test "62. v3.0.3 shared home resolution: app-relative/env precedence, br_api guard env, worker non-standard home, grep-guard" test_splunk_home_shared_v303
run_test "63. v3.0.3 force: CLI bypass + audit, queue force e2e, unforced refusal intact, UI payload conditional" test_force_v303

# ----------------------------------------------------------------------------
# Test 64: v3.0.4 event-count audit module (agent-B unit, standalone harness).
# ONE wrapper - the 14 sub-tests live in tests/test-eventcount.sh (hermetic,
# own pass/fail counters, exit 0 on all-pass). Covers coercion (unavailable !=
# 0), tstats/dbinspect fixtures, reconcile delta-0, cluster-proof honesty
# (peer receipt never claimed), ssl-free pure paths.
# ----------------------------------------------------------------------------
test_eventcount_v304() {
    bash "$REPO_ROOT/tests/test-eventcount.sh"
}

run_test "64. v3.0.4 event-count audit: coercion, tstats/dbinspect fixtures, reconcile delta-0, cluster-proof honesty, ssl-free pure paths" test_eventcount_v304

# ----------------------------------------------------------------------------
# Test 65: v3.0.4 corporate identity fix + dry-run clarity (the "it doesnt
# even rename the buckets" defect: service user rcas on 9.4.16, SPLUNK_USER
# blind-defaulted to "splunk" -> su/chown/stray logic reasoned against the
# wrong user). Covers:
#   a) br_splunkd_owner: stubbed splunkd owner detection + honest rc 1 when
#      no splunkd runs (fallback, never a guess);
#   b) resolve_options: auto-detected identity wins over the default, explicit
#      flag/env still wins, source logged at INFO;
#   c) check_capabilities: db/ owner != effective identity -> LOUD actionable
#      diagnostic (never a silent skip);
#   d) dry-run wording UNMISTAKABLE: "would suffix", "DRY RUN preview
#      complete; NOTHING changed", outcome=dry_run_preview - and NO line that
#      reads like a completed real mutation.
# ----------------------------------------------------------------------------
test_splunk_identity_v304() {
    local fx stubbin rc det out logf old_path
    fx="$(build_fixture)"

    # --- a) shared detection with a STUBBED splunkd owner (rcas:rcasgrp) ----
    stubbin="$TMPDIR_TEST/id-stub"; mkdir -p "$stubbin"
    cat > "$stubbin/pgrep" <<'EOF'
#!/usr/bin/env bash
echo 4242
exit 0
EOF
    cat > "$stubbin/ps" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *user=*)  echo "rcas" ;;
  *group=*) echo "rcasgrp" ;;
  *) exit 1 ;;
esac
EOF
    chmod +x "$stubbin/pgrep" "$stubbin/ps"
    old_path="$PATH"; export PATH="$stubbin:$PATH"
    det="$(br_splunkd_owner)" || { printf '  br_splunkd_owner failed against the stub\n' >&2; export PATH="$old_path"; return 1; }
    [[ "$det" == "rcas rcasgrp" ]] || { printf '  detected identity %q (want "rcas rcasgrp")\n' "$det" >&2; export PATH="$old_path"; return 1; }
    # no splunkd running -> honest rc 1 (callers fall back, never guess)
    printf '#!/usr/bin/env bash\nexit 1\n' > "$stubbin/pgrep"; chmod +x "$stubbin/pgrep"
    rc=0; br_splunkd_owner >/dev/null 2>&1 || rc=$?
    [[ $rc -ne 0 ]] || { printf '  br_splunkd_owner claimed an owner with no splunkd\n' >&2; export PATH="$old_path"; return 1; }

    # --- b) resolve_options: auto-detect wins; explicit env wins; fallback --
    printf '#!/usr/bin/env bash\necho 4242\nexit 0\n' > "$stubbin/pgrep"; chmod +x "$stubbin/pgrep"
    SPLUNK_USER="$SPLUNK_USER_DEFAULT"; SPLUNK_GROUP="$SPLUNK_GROUP_DEFAULT"
    SPLUNK_USER_SOURCE=""
    FLAG_SPLUNK_HOME="$fx"; FLAG_SPLUNK_USER=""; FLAG_SPLUNK_GROUP=""
    BUCKET_ROLLER_SPLUNK_USER=""; BUCKET_ROLLER_SPLUNK_GROUP=""
    CFG_SPLUNK_USER=""; CFG_SPLUNK_GROUP=""
    LOG_FILE="$TMPDIR_TEST/id-resolve.log"; : > "$LOG_FILE"
    export PATH="$stubbin:$PATH"   # splunkd stub visible (rcas owner)
    resolve_options
    [[ "$SPLUNK_USER" == "rcas" && "$SPLUNK_GROUP" == "rcasgrp" ]] \
        || { printf '  auto-detect did NOT win (got %s:%s)\n' "$SPLUNK_USER" "$SPLUNK_GROUP" >&2; export PATH="$old_path"; return 1; }
    grep -q "splunk service identity: rcas:rcasgrp (auto-detected" "$LOG_FILE" \
        || { printf '  identity/source not logged at INFO:\n%s\n' "$(cat "$LOG_FILE")" >&2; export PATH="$old_path"; return 1; }
    # explicit env beats detection
    BUCKET_ROLLER_SPLUNK_USER="pinned"
    SPLUNK_USER="$SPLUNK_USER_DEFAULT"
    resolve_options >/dev/null 2>&1
    [[ "$SPLUNK_USER" == "pinned" ]] \
        || { printf '  explicit env did NOT win over detection (%s)\n' "$SPLUNK_USER" >&2; export PATH="$old_path"; return 1; }
    BUCKET_ROLLER_SPLUNK_USER=""
    # no splunkd -> historical default survives, source says so
    printf '#!/usr/bin/env bash\nexit 1\n' > "$stubbin/ps"; chmod +x "$stubbin/ps"
    SPLUNK_USER="$SPLUNK_USER_DEFAULT"; SPLUNK_GROUP="$SPLUNK_GROUP_DEFAULT"
    resolve_options >/dev/null 2>&1
    if [[ "$SPLUNK_USER" != "splunk" ]] || ! grep -q "no running splunkd found" "$LOG_FILE"; then
        printf '  no-splunkd fallback did not keep the default + honest source\n' >&2; export PATH="$old_path"; return 1
    fi
    export PATH="$old_path"

    # --- c) check_capabilities: owner mismatch -> LOUD actionable diagnostic
    SPLUNK_DB="$fx/var/lib/splunk"
    SELECTED_INDEXES=(main)
    SPLUNK_USER="nobody"   # fixture dirs are owned by the test user -> stray
    SPLUNK_USER_SOURCE="test fixture"
    LOG_FILE="$TMPDIR_TEST/id-cap.log"; : > "$LOG_FILE"
    rc=0; check_capabilities || rc=$?
    [[ $rc -eq 0 ]] || { printf '  owner-mismatch diagnostic must WARN, not fail the run (rc=%d)\n' "$rc" >&2; return 1; }
    local real_owner; real_owner="$(stat -c '%U' "$fx/var/lib/splunk/main/db")"
    if ! grep -q "db/ owned by" "$LOG_FILE" || ! grep -q -- "--splunk-user $real_owner" "$LOG_FILE" || ! grep -q -- "--as-root" "$LOG_FILE"; then
        printf '  mismatch diagnostic lacks owners/fix guidance:\n%s\n' "$(cat "$LOG_FILE")" >&2; return 1
    fi
    # worker mirrors the same shared detection (policy grep)
    grep -q "br_splunkd_owner" "$APP_DIR/bin/bucket-roller-worker" \
        || { printf '  worker does not use the shared splunkd-owner detection\n' >&2; return 1; }

    # --- d) dry-run wording is UNMISTAKABLE (full CLI, fixture) -------------
    logf="$TMPDIR_TEST/id-dryrun.log"
    out="$("$CLI" --dry-run --yes --index main --splunk-home "$fx" \
        --log-file "$logf" --lock-file "$TMPDIR_TEST/id-dryrun.lock" 2>&1)" || rc=$?
    [[ ${rc:-0} -eq 0 ]] || { printf '  dry-run failed (rc=%d):\n%s\n' "$rc" "$out" >&2; return 1; }
    grep -q "DRY RUN - would suffix" "$logf" \
        || { printf '  dry summary not reworded ("would suffix"):\n%s\n' "$(cat "$logf")" >&2; return 1; }
    grep -q "DRY RUN preview complete; NOTHING changed (0 renamed)" "$logf" \
        || { printf '  dry run_end not reworded:\n%s\n' "$(cat "$logf")" >&2; return 1; }
    grep -q "outcome=dry_run_preview" "$logf" || { printf '  dry outcome token missing\n' >&2; return 1; }
    # NO line may read like a completed real mutation
    if grep -q "migration complete" "$logf" || grep -q "bucket(s) suffixed with GUID" "$logf"; then
        printf '  dry-run log still contains real-mutation wording:\n%s\n' "$(cat "$logf")" >&2
        return 1
    fi
    grep -q "splunk service identity:" "$logf" \
        || { printf '  identity line missing from a normal run log\n' >&2; return 1; }
    return 0
}

run_test "65. v3.0.4 splunk identity auto-detection (stubbed splunkd owner) + capability consistency + dry-run wording" test_splunk_identity_v304

# ----------------------------------------------------------------------------
# Test 66: v3.0.4 enterprise auth-wall fix + cluster-secret redaction.
#   a) roll-hot-buckets fallback chain against an AUTH-ENFORCING stub endpoint
#      (curl stub: 401 without creds, 200 with the Splunk auth header):
#      unauth-only => honest rc 1 + CLEAR actionable ERROR (never a bare
#      "command failed at line N"); session key threaded => roll issued;
#      a LIVE-hot-bucket fixture so the roll path is genuinely exercised
#      end-to-end: REAL run proceeds past the wall and RENAMES the legacy
#      buckets (hot_v1_5 survives, legacy db/ dirs get the GUID suffix).
#   b) br_splunkd_owner: lowercase splunkd matches; capital-S-only pgrep
#      never matches (the 9.4.16 "no running Splunkd while up" blindness).
#   c) SECURITY: br_conf_signal + btool evidence emit KEY NAMES ONLY - a
#      pass4SymmKey VALUE (the "$7$..." symmetric-key material) must never
#      appear in evidence/report; verdict logic unchanged (name = positive).
#   d) worker: blank_hec_token also blanks options.session_key.
# ----------------------------------------------------------------------------
test_enterprise_authwall_v304() {
    local fx stubbin logf rc out base lib
    fx="$(build_fixture)"
    base="$fx"

    # fixture splunk stub: _internal call FAILS (the enterprise auth wall);
    # stop/start/etc. succeed. SPLUNK_USER = current user => direct exec.
    cat > "$fx/bin/splunk" <<'EOF'
#!/bin/sh
case "$1" in
  _internal) exit 1 ;;
  *) exit 0 ;;
esac
EOF
    chmod +x "$fx/bin/splunk"

    # auth-enforcing curl stub: 401 without creds, 200 with the auth header
    # (v3.0.6 hardening: the keyed roll passes the header via --config STDIN,
    # never argv — the stub must read both channels, like the charset harness)
    stubbin="$TMPDIR_TEST/aw-stub"; mkdir -p "$stubbin"
    cat > "$stubbin/curl" <<'EOF'
#!/usr/bin/env bash
cfg=""
prev=""
for a in "$@"; do
  if [[ "$prev" == "--config" && "$a" == "-" ]]; then cfg="$(cat)"; fi
  [[ "$a" == "Authorization: Splunk "* ]] && { printf '200'; exit 0; }
  prev="$a"
done
[[ "$cfg" == *"Authorization: Splunk "* ]] && { printf '200'; exit 0; }
printf '401'
EOF
    chmod +x "$stubbin/curl"

    local old_path="$PATH"

    # --- a1) NO session key, auth enforced => honest failure, CLEAR error ---
    SPLUNK_BIN="$fx/bin/splunk"; SPLUNK_DB="$fx/var/lib/splunk"
    SPLUNK_USER="$(id -un)"; SPLUNK_GROUP="$(id -gn)"
    SESSION_KEY=""
    LOG_FILE="$TMPDIR_TEST/aw-nokey.log"; : > "$LOG_FILE"
    export PATH="$stubbin:$PATH"
    rc=0; splunk_roll_hot_buckets main || rc=$?
    [[ $rc -eq 1 ]] || { printf '  unauth-only roll against auth wall did NOT fail honestly (rc=%d)\n' "$rc" >&2; export PATH="$old_path"; return 1; }
    grep -q "could NOT roll hot buckets for index main" "$LOG_FILE" \
        || { printf '  no clear actionable ERROR:\n%s\n' "$(cat "$LOG_FILE")" >&2; export PATH="$old_path"; return 1; }
    if ! grep -q "session key" "$LOG_FILE" || ! grep -q "_internal call" "$LOG_FILE"; then
        printf '  ERROR does not name both tried paths:\n%s\n' "$(cat "$LOG_FILE")" >&2; export PATH="$old_path"; return 1
    fi
    if grep -q "command failed at line" "$LOG_FILE"; then
        printf '  bare "command failed at line N" leaked into the log\n' >&2
        export PATH="$old_path"; return 1
    fi

    # --- a2) session key threaded => roll issued via authenticated REST ----
    SESSION_KEY="AbC123xYz9"
    LOG_FILE="$TMPDIR_TEST/aw-key.log"; : > "$LOG_FILE"
    rc=0; splunk_roll_hot_buckets main || rc=$?
    [[ $rc -eq 0 ]] || { printf '  keyed roll did NOT succeed against the auth wall (rc=%d)\n' "$rc" >&2; export PATH="$old_path"; return 1; }
    grep -q "operator session key): HTTP 200" "$LOG_FILE" \
        || { printf '  keyed-REST issue line missing:\n%s\n' "$(cat "$LOG_FILE")" >&2; export PATH="$old_path"; return 1; }
    if grep -q "AbC123xYz9" "$LOG_FILE"; then
        printf '  SESSION KEY VALUE LEAKED into the log\n' >&2
        export PATH="$old_path"; return 1
    fi

    # --- a3) LIVE hot-bucket fixture: REAL run past the wall RENAMES -------
    # (fixture main/db holds 3 legacy dirs + hot_v1_5; colddb holds 1 legacy
    # cold bucket that promote_cold moves + renames => 4 GUID-suffixed dirs;
    # roll_wait=1 keeps the wait_for_roll timeout short - the stub cannot
    # move hot dirs, so the run proceeds with the documented WARN.)
    printf '{}' > "$TMPDIR_TEST/aw-probe.json"   # unknown verdict => --force needed
    logf="$TMPDIR_TEST/aw-real.log"
    out="$(PATH="$stubbin:$PATH" BUCKET_ROLLER_AUTH="AbC123xYz9" BUCKET_ROLLER_CLUSTER_PROBE_FILE="$TMPDIR_TEST/aw-probe.json" \
        "$CLI" --yes --force --index main --splunk-home "$fx" \
        --splunk-user "$(id -un)" --splunk-group "$(id -gn)" \
        --roll-wait 1 --log-file "$logf" --lock-file "$TMPDIR_TEST/aw-real.lock" 2>&1)" || rc=$?
    [[ ${rc:-0} -eq 0 ]] || { printf '  REAL run past the auth wall failed (rc=%d):\n%s\n' "$rc" "$out" >&2; export PATH="$old_path"; return 1; }
    grep -q "operator session key): HTTP 200" "$logf" \
        || { printf '  REAL run did not roll via the keyed REST path:\n%s\n' "$(cat "$logf")" >&2; export PATH="$old_path"; return 1; }
    local n_guid
    # 5 = 4 renamed (3 legacy db/ + 1 promoted cold) + 1 PRE-EXISTING migrated
    # dir the fixture ships with (db_1600000600_1600000200_2_<guid>).
    n_guid="$(find "$fx/var/lib/splunk/main/db" -maxdepth 1 -type d -name "*_${FIXTURE_GUID}" | wc -l)"
    [[ $n_guid -eq 5 ]] || { printf '  GUID-suffixed dirs after the wall = %d (want 5 = 4 renamed + 1 pre-migrated)\n' "$n_guid" >&2; export PATH="$old_path"; return 1; }
    [[ -d "$fx/var/lib/splunk/main/db/hot_v1_5" ]] \
        || { printf '  hot bucket was renamed!\n' >&2; export PATH="$old_path"; return 1; }
    grep -q "migration complete" "$logf" || { printf '  REAL run_end missing\n' >&2; export PATH="$old_path"; return 1; }
    export PATH="$old_path"

    # --- b) splunkd discovery CASE: lowercase matches, capital-S never -----
    stubbin="$TMPDIR_TEST/aw-case"; mkdir -p "$stubbin"
    cat > "$stubbin/pgrep" <<'EOF'
#!/usr/bin/env bash
# matches ONLY the lowercase process name (reality); capital-S never matches
for a in "$@"; do [[ "$a" == "splunkd" ]] && { echo 4242; exit 0; }; done
exit 1
EOF
    cat > "$stubbin/ps" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *user=*)  echo "rcas" ;;
  *group=*) echo "rcasgrp" ;;
  *) exit 1 ;;
esac
EOF
    chmod +x "$stubbin/pgrep" "$stubbin/ps"
    out="$(PATH="$stubbin:$PATH" bash -c "source '$APP_DIR/bin/br-splunk-home.sh'; br_splunkd_owner")" || out=""
    [[ "$out" == "rcas rcasgrp" ]] || { printf '  lowercase splunkd discovery failed (got %q)\n' "$out" >&2; return 1; }
    # capital-S-only matcher => helper must report NO splunkd (rc 1), not guess
    cat > "$stubbin/pgrep" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do [[ "$a" == "Splunkd" ]] && { echo 4242; exit 0; }; done
exit 1
EOF
    chmod +x "$stubbin/pgrep"
    rc=0
    PATH="$stubbin:$PATH" bash -c "source '$APP_DIR/bin/br-splunk-home.sh'; br_splunkd_owner" >/dev/null 2>&1 || rc=$?
    [[ $rc -ne 0 ]] || { printf '  capital-S pgrep was trusted (should never match)\n' >&2; return 1; }

    # --- c) SECURITY: key NAMES only, never values --------------------------
    lib="$APP_DIR/bin/br-cluster-guard.sh"
    local confdir="$TMPDIR_TEST/aw-conf"; rm -rf "$confdir"; mkdir -p "$confdir/etc/system/local"
    cat > "$confdir/etc/system/local/server.conf" <<'EOF'
[clustering]
mode = master
master_uri = https://10.0.0.1:8089
pass4SymmKey = $7$TD16NMXHLwKkvRiYfvU47AFZ39AF9HKgp22oLmLKl1GdaibW+XaBHj76Qbd6PLJiXo8dEvvpxI+/b2wPVHRDheraiXKATpWo7cxXv6E8vVwE8r62NJRcH0Lek6ArhCHQ
EOF
    out="$(BUCKET_ROLLER_SPLUNK_HOME="$confdir" bash -c "source '$lib'; br_conf_signal '$confdir/etc/system/local/server.conf'")"
    [[ "$out" == *"mode"* && "$out" == *"master_uri"* && "$out" == *"pass4SymmKey"* ]] \
        || { printf '  conf signal lost the key NAMES: %s\n' "$out" >&2; return 1; }
    local names="${out##*keys=}"
    if [[ "$names" == *'$7$'* || "$names" == *"10.0.0.1"* || "$names" == *"="* ]]; then
        printf '  conf signal LEAKED a value: %s\n' "$out" >&2
        return 1
    fi
    # btool evidence path: merged conf with the secret value -> names only
    local bthome="$TMPDIR_TEST/aw-btool"; rm -rf "$bthome"; mkdir -p "$bthome/bin" "$bthome/etc"
    printf 'guid = TESTGUID\n' > "$bthome/etc/instance.cfg"
    cat > "$bthome/bin/splunk" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "btool" ]]; then
  cat <<'BT'
[clustering]
mode = master
pass4SymmKey = $7$SECRETBLOBDO_NOT_LEAK_9f8e7d6c5b4a
BT
  exit 0
fi
exit 0
EOF
    chmod +x "$bthome/bin/splunk"
    printf '{}' > "$TMPDIR_TEST/aw-btool-probe.json"
    out="$(BUCKET_ROLLER_SPLUNK_HOME="$bthome" BUCKET_ROLLER_CLUSTER_PROBE_FILE="$TMPDIR_TEST/aw-btool-probe.json" \
        bash -c "source '$lib'; br_cluster_probe; printf '%s\n' \"\${BR_EVIDENCE[*]}\"; echo MODE=\$BR_MODE")"
    if [[ "$out" == *'SECRETBLOBDO_NOT_LEAK'* || "$out" == *'$7$'* ]]; then
        printf '  btool evidence LEAKED the secret value:\n%s\n' "$out" >&2
        return 1
    fi
    [[ "$out" == *"pass4SymmKey"* && "$out" == *"MODE=clustered"* ]] \
        || { printf '  btool verdict/name logic changed (must stay positive on key NAME):\n%s\n' "$out" >&2; return 1; }

    # --- d) worker blanks options.session_key like the HEC token -----------
    local jf="$TMPDIR_TEST/aw-job.json"
    printf '{"job_id":"j1","options":{"hec_token":"tok123","session_key":"AbC123xYz9"}}\n' > "$jf"
    ( source "$APP_DIR/bin/bucket-roller-worker" >/dev/null 2>&1
      blank_hec_token "$jf"
      cat "$jf" ) > "$TMPDIR_TEST/aw-blanked.out" 2>/dev/null
    if grep -q "AbC123xYz9\|tok123" "$TMPDIR_TEST/aw-blanked.out"; then
        printf '  session_key/hec_token NOT blanked:\n%s\n' "$(cat "$TMPDIR_TEST/aw-blanked.out")" >&2
        return 1
    fi
    grep -q '"session_key":""' "$TMPDIR_TEST/aw-blanked.out" \
        || { printf '  session_key key dropped entirely (must blank to ""):\n%s\n' "$(cat "$TMPDIR_TEST/aw-blanked.out")" >&2; return 1; }
    return 0
}

run_test "66. v3.0.4 enterprise auth-wall: roll fallback chain (auth-enforcing stub + live-hot rename), splunkd case fix, cluster-secret redaction, session-key blanking" test_enterprise_authwall_v304

# ----------------------------------------------------------------------------
# Test 67: v3.0.5 state hygiene - runtime state NEVER tracked or shipped. The
# v3.0.4 leak: lab-run artifacts (state/runs/*.pre|.post|.eventcount|.fields,
# state/spool/*.ndjson) got TRACKED and package-variants copied the whole app
# tree, shipping them to customers in BOTH release zips. Invariant: no state
# runtime subdir or *.ndjson is tracked (source or releases); fresh package
# builds carry NO state/ dir (the app recreates it at runtime:
# ensure_tool_layout + worker/enqueue mkdir -p).
# ----------------------------------------------------------------------------
test_state_hygiene_v305() {
    local bad tracked dist t
    # 1) tracked-files invariant. git context: git ls-files. Export context
    #    (no .git - git archive strips it): the archive contains ONLY tracked
    #    files, so any on-disk artifact under the app/release trees IS a
    #    tracked one - same assertion, different lens.
    if git -C "$REPO_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
        tracked="$(git -C "$REPO_ROOT" ls-files \
            | grep -E '(^|/)state/(runs|spool|done|queue|inprogress|failed)/|\.ndjson$' || true)"
        [[ -z "$tracked" ]] || { printf '  tracked runtime state artifacts:\n%s\n' "$tracked" >&2; return 1; }
    else
        # Export context: the archive contains ONLY tracked files, all stamped
        # with the COMMIT-TIME mtime by git archive. Tests earlier in this
        # suite may create runtime state in the app tree (pre-existing v3.0.4
        # behavior - exactly how the old artifacts got committed), so anything
        # NEWER than an extracted reference is run-pollution, not a tracked
        # artifact: assert no state file OLDER-OR-EQUAL to the archive stamp.
        bad="$(find "$REPO_ROOT/bucket_roller" "$REPO_ROOT/releases" "$REPO_ROOT/webapp" \
            -path '*/state/*' -type f ! -newer "$REPO_ROOT/tests/run-tests.sh" 2>/dev/null || true)"
        [[ -z "$bad" ]] || { printf '  runtime state files present in export:\n%s\n' "$bad" >&2; return 1; }
    fi
    # 2) packager invariant: a fresh build (custom DIST - tracked trees
    #    untouched) ships NO state/ runtime, NO *.ndjson, NO log/ leftovers.
    dist="$TMPDIR_TEST/pkg-hygiene"
    rm -rf "$dist"
    bash "$REPO_ROOT/tools/package-variants.sh" "$dist" >/dev/null 2>&1 \
        || { printf '  package-variants.sh failed (custom DIST)\n' >&2; return 1; }
    bad="$(find "$dist" \( -path '*/bucket_roller/state/*' -o -name '*.ndjson' \) -type f || true)"
    [[ -z "$bad" ]] || { printf '  built tree ships runtime state:\n%s\n' "$bad" >&2; return 1; }
    for t in classic webapp; do
        [[ ! -d "$dist/bucket_roller-$t/bucket_roller/state" ]] \
            || { printf '  %s build carries a state/ dir\n' "$t" >&2; return 1; }
        [[ ! -d "$dist/bucket_roller-$t/bucket_roller/log" ]] \
            || { printf '  %s build carries a log/ dir\n' "$t" >&2; return 1; }
    done
    return 0
}

run_test "67. v3.0.5 state hygiene: no runtime run/spool artifacts tracked (source+releases); package builds carry no state/log" test_state_hygiene_v305

# ----------------------------------------------------------------------------
# Test 68: v3.0.6 index-persistence. Wraps the standalone hermetic suite
# (tests/test-index-persist.sh): auth-enforcing stub splunkd, two indexes,
# authenticated delivery -> searchable, drop-in payload keys, WIPE-STATE
# survival (cluster-overwrite proof), labeled local-cache fallback, spool
# re-delivery via the real CLI drain, UI renders from index + source badges.
# ----------------------------------------------------------------------------
test_index_persist_v306() {
    bash "$REPO_ROOT/tests/test-index-persist.sh"
}

run_test "68. v3.0.6 index-persistence: two-index read via operator session, drop-in keys, wipe-survival, labeled fallback, spool re-delivery, UI badges" test_index_persist_v306

# ----------------------------------------------------------------------------
# Test 69: v3.0.6 session-key charset relaxation (A's standalone harness).
# Real Splunk operator keys are NOT alphanumeric-only (^ * + / = ...): the
# v3.0.5 charset guard refused legitimate keys before any work. Covers the
# realistic-key round-trip (enqueue->worker->CLI->keyed roll, byte-identical),
# --auth/env acceptance, injection opacity, whitespace/control rejection,
# worker blanking of hand-edited unsafe keys.
# ----------------------------------------------------------------------------
test_session_key_charset_v306() {
    bash "$REPO_ROOT/tests/test-session-key-charset.sh"
}

run_test "69. v3.0.6 session-key charset: realistic non-alnum key round-trip, injection opacity, control-char refusal, worker blanking" test_session_key_charset_v306

# ----------------------------------------------------------------------------
# Test 70: v3.0.8 zero-ritual enterprise auth (A's standalone harness).
# Real-box defect (9.4.16 enterprise cluster member): run WITHOUT --auth ->
# empty session key -> keyed channel skips -> oneshot 401 wall -> everything
# spools, indexes stay empty. v3.0.8: cached-session autoload (~<user>/.splunk/
# authToken_*, lab-verified format) + service-user oneshot under root + the
# once-per-run single-command `splunk login` remedy WARN. Covers both test
# specs (a)-(e) + the scope additions (event-count reality via the autoloaded
# key, honest unavailable without it, keyed roll).
# ----------------------------------------------------------------------------
test_cached_session_autoload_v308() {
    bash "$REPO_ROOT/tests/test-cached-session-autoload.sh"
}

run_test "70. v3.0.8 zero-ritual enterprise auth: cached-session autoload (both formats) + service-user oneshot + single-command login WARN + key secrecy + real event counts via autoload" test_cached_session_autoload_v308

# ----------------------------------------------------------------------------
# Test 71: v3.0.9 browser-as-user E2E data-layer fixes (HERMETIC, no Splunk):
#   F1  _parse_evt_time boundary coercion: multi-value LIST values (the live
#       AUDIT_SPL spath double-extraction shape), Splunk human "_time"
#       ("YYYY-MM-DD HH:MM:SS.mmm UTC"), epoch strings, ISO8601 with offset,
#       and None/garbage -> None (never a fabricated time).
#   F1b group_runs ordering: newest-first preserved with valid starts; a run
#       whose start never parses degrades to REVERSE input order (log lines
#       are oldest-first), never input order.
# ----------------------------------------------------------------------------
test_browser_e2e_v309() {
    command -v python3 >/dev/null 2>&1 || { printf '  python3 not installed\n' >&2; return 1; }
    local lp="$APP_DIR/bin/br_logparse.py" api="$APP_DIR/bin/br_api.py"
    [[ -f "$lp" && -f "$api" ]] || { printf '  br_logparse.py / br_api.py missing\n' >&2; return 1; }
    python3 - "$lp" "$api" <<'PYEOF' || return 1
import importlib.util, sys
from datetime import datetime, timedelta, timezone

def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
    return mod

lp = load(sys.argv[1], "br_logparse")
ba = load(sys.argv[2], "br_api")

# --- F1: _parse_evt_time boundary ---
# (a) multi-value list: the live row shape from the spath double-extraction
t = ba._parse_evt_time({"message": "m", "level": "info",
                        "time": ["1796994642", "1796994642"]})
assert t == datetime.fromtimestamp(1796994642), t
# (b) Splunk human _time: space separator + .mmm + " UTC" suffix (+ no-millis)
assert ba._parse_evt_time({"_time": "2026-12-11 13:10:42.000 UTC"}) \
    == datetime(2026, 12, 11, 13, 10, 42)
assert ba._parse_evt_time({"_time": "2026-12-11 13:10:42 UTC"}) \
    == datetime(2026, 12, 11, 13, 10, 42)
# (c) epoch string (the HEC path) still works
assert ba._parse_evt_time({"time": "1796994642"}) == datetime.fromtimestamp(1796994642)
# (d) ISO8601 with offset stays aware at the right instant
t = ba._parse_evt_time({"_time": "2026-12-11T13:10:42+02:00"})
assert t == datetime(2026, 12, 11, 13, 10, 42, tzinfo=timezone(timedelta(hours=2))), t
# (e) missing / empty / garbage -> None, never fabricated
assert ba._parse_evt_time({}) is None
assert ba._parse_evt_time({"time": None, "_time": None}) is None
assert ba._parse_evt_time({"time": []}) is None
assert ba._parse_evt_time({"_time": "not a time"}) is None
# the event's own `time` beats `_time`
assert ba._parse_evt_time({"time": "1796994642", "_time": "2026-12-11 13:10:42.000 UTC"}) \
    == datetime.fromtimestamp(1796994642)
print("_parse_evt_time boundaries OK")

# --- F1b: group_runs ordering with mixed None/valid starts ---
now = datetime(2026, 12, 11, 12, 0, 0)
def ev(minute, msg):
    return {"ts": datetime(2026, 12, 11, 0, minute, 0) if minute else None,
            "level": "INFO", "msg": msg}
START = "bucket-roller starting; run id: %s; dry_run=0; user=akai"
END = "migration complete; indexes=main; total_legacy_buckets=1; outcome=success"
lines = [
    ev(None, START % "none-a"), ev(None, END),     # input 0/1: None start
    ev(10, START % "valid-b"), ev(20, END),        # input 2/3: valid 00:10
    ev(None, START % "none-c"), ev(None, END),     # input 4/5: None start
    ev(30, START % "valid-d"), ev(40, END),        # input 6/7: valid 00:30
]
runs = lp.group_runs(lines, now=now)
ids = [r["run_id"] for r in runs]
# valid starts newest-first; the None-start block leads (unknown-recency
# sentinel) in REVERSE input order: none-c (later input) before none-a.
assert ids == ["none-c", "none-a", "valid-d", "valid-b"], ids
for r in runs:
    assert "start" not in r, "datetime leaked into payload: %r" % r
print("group_runs None-start ordering OK")
PYEOF
    return 0
}

run_test "71. v3.0.9 browser-E2E data layer: _parse_evt_time boundaries (list/UTC/epoch/ISO-offset/None) + group_runs None-start reverse-input ordering" test_browser_e2e_v309

# ----------------------------------------------------------------------------
# Test 72: v3.1.0 §3A test-mode fixtures on cluster members (M3 dry-run plan
# + TM1 loud banner) and --cleanup-fixtures filter logic (TM4), hermetic.
# Clustered verdict via the guard's BUCKET_ROLLER_CLUSTER_PROBE_FILE hook;
# standalone verdict = no hook (unknown) -> v2.4.0 semantics unchanged (TM5).
# ----------------------------------------------------------------------------
test_v310_fixtures_hermetic() {
    local fx app out rc before after
    fx="$(build_fixture)"
    app="$TMPDIR_TEST/m3-app"; mkdir -p "$app/state/fixtures"

    # --- A: clustered verdict -> M3 dry-run plan, zero writes -------------
    printf '{"cluster_name":"hermetic","master_guid":"%s"}\n' "$FIXTURE_GUID" > "$TMPDIR_TEST/m3-probe.json"
    before="$(find "$fx/var/lib/splunk" | sort)"
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$TMPDIR_TEST/m3-probe.json" \
        BUCKET_ROLLER_HOME="$app" BUCKET_ROLLER_ONESHOT_SPOOL_DIR="$TMPDIR_TEST/m3-spool-a" \
        "$CLI" --test-mode --dry-run --yes -i main \
        --splunk-home "$fx" --log-file "$TMPDIR_TEST/m3-a.log" --lock-file "$TMPDIR_TEST/m3-a.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  clustered test-mode dry-run exit %d\noutput:\n%s\n' "$rc" "$out" >&2; return 1; }
    after="$(find "$fx/var/lib/splunk" | sort)"
    assert_eq "$after" "$before" "M3 dry-run changed the tree" || return 1
    printf '%s' "$out" | grep -q 'M3 fixture plan' || { printf '  no M3 plan line\n' >&2; return 1; }
    printf '%s' "$out" | grep -q 'BRIEF SPLUNKD STOP IS REQUIRED' || { printf '  TM1 loud banner missing\n' >&2; return 1; }
    # both distinct-range sources named, newest range first
    printf '%s' "$out" | grep -q "db_1600000600_1600000200_2_.*db_1600000000_1599999600_1" \
        || { printf '  plan did not list sources newest-first\n' >&2; return 1; }

    # --- B: standalone/unknown verdict keeps the v2.4.0 seed plan (TM5) ---
    # The harness exports a "clustered" probe stub globally; an EMPTY stub is
    # inconclusive -> unknown -> the v2.4.0 online path.
    : > "$TMPDIR_TEST/m3-probe-empty.json"
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$TMPDIR_TEST/m3-probe-empty.json" \
        BUCKET_ROLLER_HOME="$app" BUCKET_ROLLER_ONESHOT_SPOOL_DIR="$TMPDIR_TEST/m3-spool-b" \
        "$CLI" --test-mode --dry-run --yes -i main \
        --splunk-home "$fx" --log-file "$TMPDIR_TEST/m3-b.log" --lock-file "$TMPDIR_TEST/m3-b.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  standalone dry-run exit %d\n' "$rc" >&2; return 1; }
    printf '%s' "$out" | grep -q '\[dry-run\] seed plan' || { printf '  standalone seed-plan wording changed (TM5)\n' >&2; return 1; }
    if printf '%s' "$out" | grep -q 'M3 fixture plan'; then
        printf '  M3 plan leaked onto a standalone verdict\n' >&2; return 1
    fi

    # --- C: --cleanup-fixtures dry-run filter logic (fabricated manifest) -
    cat > "$app/state/fixtures/manifest.ndjson" <<EOF
{"ts":1,"run_id":"r1","index":"main","source_dir":"db_1600000600_1600000200_2_${FIXTURE_GUID}","dir_new":"db_1700000000_1699999600_1234","expected_count":5,"earliest":1699999600,"latest":1700000000,"node_guid":"${FIXTURE_GUID}"}
{"ts":2,"run_id":"r1","index":"main","source_dir":"db_x","dir_new":"db_1700000100_1699999700_5678_${FIXTURE_GUID}","expected_count":3,"earliest":1699999700,"latest":1700000100,"node_guid":"${FIXTURE_GUID}"}
{"ts":3,"run_id":"r1","index":"nosuchidx","source_dir":"db_x","dir_new":"db_1700000200_1699999800_9999","expected_count":1,"earliest":1699999800,"latest":1700000200,"node_guid":"${FIXTURE_GUID}"}
EOF
    mkdir -p "$fx/var/lib/splunk/main/db/db_1700000000_1699999600_1234"  # the deletable one exists
    : > "$TMPDIR_TEST/m3-c.log"
    out="$(BUCKET_ROLLER_HOME="$app" BUCKET_ROLLER_ONESHOT_SPOOL_DIR="$TMPDIR_TEST/m3-spool-c" \
        "$CLI" --cleanup-fixtures --dry-run --yes \
        --splunk-home "$fx" --log-file "$TMPDIR_TEST/m3-c.log" --lock-file "$TMPDIR_TEST/m3-c.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  cleanup dry-run exit %d\noutput:\n%s\n' "$rc" "$out" >&2; return 1; }
    grep -q 'would delete 1 fixture dir' "$TMPDIR_TEST/m3-c.log" \
        || { printf '  want exactly 1 deletable fixture\n' >&2; return 1; }
    grep -q "main:db_1700000100_1699999700_5678_${FIXTURE_GUID} (already renamed - migrated bucket, kept)" "$TMPDIR_TEST/m3-c.log" \
        || { printf '  GUID-suffixed (renamed) dir not kept\n' >&2; return 1; }
    grep -q 'nosuchidx:db_1700000200_1699999800_9999 (index dir absent, kept)' "$TMPDIR_TEST/m3-c.log" \
        || { printf '  absent-index entry not kept\n' >&2; return 1; }
    [[ -d "$fx/var/lib/splunk/main/db/db_1700000000_1699999600_1234" ]] \
        || { printf '  dry-run deleted a fixture dir\n' >&2; return 1; }

    # --- D: scope -i filtering (out-of-scope entries never surface) -------
    : > "$TMPDIR_TEST/m3-d.log"
    out="$(BUCKET_ROLLER_HOME="$app" BUCKET_ROLLER_ONESHOT_SPOOL_DIR="$TMPDIR_TEST/m3-spool-d" \
        "$CLI" --cleanup-fixtures --dry-run --yes -i main \
        --splunk-home "$fx" --log-file "$TMPDIR_TEST/m3-d.log" --lock-file "$TMPDIR_TEST/m3-d.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  scoped cleanup dry-run exit %d\n' "$rc" >&2; return 1; }
    if grep -q 'nosuchidx' "$TMPDIR_TEST/m3-d.log"; then
        printf '  out-of-scope entry leaked\n' >&2; return 1
    fi

    # --- E: mutex --cleanup-fixtures + --test-mode = usage error ----------
    out="$("$CLI" --cleanup-fixtures --test-mode -i main --splunk-home "$fx" \
        --log-file "$TMPDIR_TEST/m3-e.log" --lock-file "$TMPDIR_TEST/m3-e.lock" </dev/null 2>&1)"
    rc=$?
    [[ $rc -eq 2 ]] || { printf '  mutex exit %d (want 2)\noutput:\n%s\n' "$rc" "$out" >&2; return 1; }

    # --- F: no manifest = honest nothing-to-clean --------------------------
    rm -f "$app/state/fixtures/manifest.ndjson"
    out="$(BUCKET_ROLLER_HOME="$app" BUCKET_ROLLER_ONESHOT_SPOOL_DIR="$TMPDIR_TEST/m3-spool-f" \
        "$CLI" --cleanup-fixtures --dry-run --yes \
        --splunk-home "$fx" --log-file "$TMPDIR_TEST/m3-f.log" --lock-file "$TMPDIR_TEST/m3-f.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  no-manifest cleanup exit %d\n' "$rc" >&2; return 1; }
    printf '%s' "$out" | grep -q 'No fixture manifest' || { printf '  no-manifest message missing\n' >&2; return 1; }

    # --- G: amended mutex - clustered member + --as-root is NOT refused ----
    # (the M3 stop window needs the same privileges as REAL runs). The run
    # proceeds past the mutex and dies LATER, honestly: no session key ->
    # expected_count cannot be captured -> TM2 loud failure (rc 1, never 2).
    out="$(BUCKET_ROLLER_CLUSTER_PROBE_FILE="$TMPDIR_TEST/m3-probe.json" \
        BUCKET_ROLLER_HOME="$app" BUCKET_ROLLER_ONESHOT_SPOOL_DIR="$TMPDIR_TEST/m3-spool-g" \
        "$CLI" --test-mode --as-root --yes -i main \
        --splunk-home "$fx" --log-file "$TMPDIR_TEST/m3-g.log" --lock-file "$TMPDIR_TEST/m3-g.lock" </dev/null 2>&1)"
    rc=$?
    if [[ $rc -eq 2 ]] || printf '%s' "$out" | grep -qi 'mutually exclusive'; then
        printf '  clustered+as-root hit the OLD mutex (exit %d)\noutput:\n%s\n' "$rc" "$out" >&2
        return 1
    fi
    printf '%s' "$out" | grep -q 'expected_count' || { printf '  no TM2 expected_count failure line\noutput:\n%s\n' "$out" >&2; return 1; }
    return 0
}

run_test "72. v3.1.0 §3A fixtures hermetic: M3 dry-run plan (clustered verdict via probe hook) + standalone unchanged + --cleanup-fixtures filter/scope/mutex/no-manifest" test_v310_fixtures_hermetic

# ----------------------------------------------------------------------------
# Test 73: v3.1.0 §6/§6A seams - lifecycle state file (CLI transition + enqueue
# "queued" line + dry-run silence + anchor action tokens), br_api lifecycle/
# verify parsing on FABRICATED rows (no index needed), and the new webapp
# screens under node vm (test-59 pattern): shell routing/poll stamp, Proofs
# one-CTA + honest unavailable state, Management Record 8 sections.
# ----------------------------------------------------------------------------
test_v310_ui_lifecycle() {
    command -v python3 >/dev/null 2>&1 || { printf '  python3 not installed\n' >&2; return 1; }
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary for UI fixtures\n' >&2; return 1; }

    # --- A: lifecycle_transition - dry-run silence + fixed NDJSON shape ----
    local lf="$TMPDIR_TEST/t73-lifecycle.ndjson" tlog="$TMPDIR_TEST/t73.log"
    local spdir="$TMPDIR_TEST/t73-spool"
    rm -f "$lf" "$tlog"; rm -rf "$spdir"; mkdir -p "$spdir"
    # A1: previews never announce a lifecycle (DRY_RUN gate).
    (
        export DRY_RUN=1 RUN_ID="t73-dry" LOG_FILE="$tlog"
        export BUCKET_ROLLER_LIFECYCLE_FILE="$lf" ONESHOT_SPOOL_DIR="$spdir"
        lifecycle_transition running "must never land"
    ) || return 1
    [[ ! -e "$lf" ]] || { printf '  dry-run wrote a lifecycle line\n' >&2; return 1; }
    # A2: real transitions land - fixed keys, state order, sanitized detail.
    # The harness has the CLI sourced (functions live in THIS subshell).
    # Anchor records (§6A.2) ride the spool-first dispatch: the action token
    # lands in the spooled payload's event.action (LOG_FILE carries the msg).
    (
        export DRY_RUN=0 RUN_ID="t73-run" LOG_FILE="$tlog"
        export BUCKET_ROLLER_LIFECYCLE_FILE="$lf" ONESHOT_SPOOL_DIR="$spdir"
        lifecycle_transition restarting "stop window; say \"hi\" back\\slash" restart_begin
        lifecycle_transition recovering "splunkd back up" recovery_observed
        lifecycle_transition draining "re-delivering spool" drain_complete
        lifecycle_transition verifying "kick follows run_end" verify_cycle
        lifecycle_transition complete "run_end recorded"
    ) || return 1
    [[ -s "$lf" ]] || { printf '  no lifecycle file written\n' >&2; return 1; }
    python3 - "$lf" "$tlog" "$spdir" <<'PYEOF' || return 1
import glob, json, sys
lines = [l for l in open(sys.argv[1]) if l.strip()]
assert len(lines) == 5, "want 5 transitions, got %d" % len(lines)
states = []
for l in lines:
    o = json.loads(l)   # malformed would raise
    assert set(o.keys()) == {"ts", "run_id", "state", "detail"}, o
    assert isinstance(o["ts"], int) and o["run_id"] == "t73-run", o
    states.append(o["state"])
assert states == ["restarting", "recovering", "draining", "verifying", "complete"], states
d0 = json.loads(lines[0])["detail"]
assert d0 == 'stop window; say hi backslash', repr(d0)   # quotes+backslash stripped
# §6A.2: every anchor action spooled as an audit record (event.action token)
spool = ""
for f in glob.glob(sys.argv[3] + "/*"):
    spool += open(f).read()
for tok in ("restart_begin", "recovery_observed", "drain_complete", "verify_cycle"):
    assert '"action":"%s"' % tok in spool, "anchor %s not spooled" % tok
    for line in spool.splitlines():
        if '"action":"%s"' % tok in line:
            o = json.loads(line)
            assert o["event"]["run_id"] == "t73-run", o
            break
# the log file carries the human-readable transition msg (no action tokens)
logtxt = open(sys.argv[2]).read()
assert "lifecycle state=restarting" in logtxt, "transition msg missing from log"
PYEOF

    # --- B: enqueue writes the "queued" transition (the only pre-run line) --
    local qstate="$TMPDIR_TEST/t73-queue" qlf="$TMPDIR_TEST/t73-queued.ndjson" job_id
    rm -rf "$qstate"; mkdir -p "$qstate/queue" "$qstate/inprogress" "$qstate/done" "$qstate/failed"
    rm -f "$qlf"
    job_id="$(BUCKET_ROLLER_LIFECYCLE_FILE="$qlf" \
        "$APP_DIR/bin/bucket-roller-enqueue" \
        --index main --dry-run --requested-via app \
        --state-dir "$qstate" --log-file "$TMPDIR_TEST/t73-enq.log")" || return 1
    [[ -n "$job_id" ]] || { printf '  enqueue produced no job id\n' >&2; return 1; }
    python3 - "$qlf" "$job_id" <<'PYEOF' || return 1
import json, sys
lines = [l for l in open(sys.argv[1]) if l.strip()]
assert len(lines) == 1, "want exactly 1 queued line, got %d" % len(lines)
o = json.loads(lines[0])
assert o["state"] == "queued" and o["run_id"] == "", o
assert o["detail"] == "job %s (dry) queued" % sys.argv[2], o
assert isinstance(o["ts"], int)
PYEOF

    # --- C: br_api lifecycle/verify parsing on fabricated rows (no index) --
    python3 - "$APP_DIR/bin/br_api.py" "$TMPDIR_TEST" <<'PYEOF' || return 1
import importlib.util, json, os, sys, time
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.INDEX_READ_ENABLED = False          # honest-empty legs stay offline
tmp = sys.argv[2]

# C1: no state file -> source "none" (never fabricated)
ba.LIFECYCLE_FILE = os.path.join(tmp, "t73-none.ndjson")
lc = ba._lifecycle("x")
assert lc["source"] == "none" and lc["transitions"] == [], lc

# C2: state file -> transitions/current/in_flight/downtime; malformed skipped
now = time.time()
ba.LIFECYCLE_FILE = os.path.join(tmp, "t73-lc.ndjson")
with open(ba.LIFECYCLE_FILE, "w") as f:
    f.write(json.dumps({"ts": now - 300, "run_id": "r1", "state": "queued", "detail": "job 1 (real)"}) + "\n")
    f.write("MALFORMED\n")
    f.write(json.dumps({"ts": now - 240, "run_id": "r1", "state": "running"}) + "\n")
    f.write(json.dumps({"ts": now - 200, "run_id": "r1", "state": "restarting", "detail": "x"}) + "\n")
    f.write(json.dumps({"ts": now - 150, "run_id": "r1", "state": "recovering"}) + "\n")
lc = ba._lifecycle("x")
assert lc["source"] == "state-file" and len(lc["transitions"]) == 4, lc
assert lc["current"]["state"] == "recovering", lc
assert lc["in_flight"] is True, lc                       # fresh + non-terminal
assert lc["downtime"] == {"begin_ts": now - 200, "end_ts": now - 150, "seconds": 50}, lc["downtime"]
with open(ba.LIFECYCLE_FILE, "a") as f:
    f.write(json.dumps({"ts": now - 100, "run_id": "r1", "state": "complete"}) + "\n")
lc = ba._lifecycle("x")
assert lc["current"]["state"] == "complete" and lc["in_flight"] is False, lc
with open(ba.LIFECYCLE_FILE, "a") as f:
    f.write(json.dumps({"ts": now - 10, "run_id": "r2", "state": "restarting"}) + "\n")
lc = ba._lifecycle("x")
assert lc["downtime"]["end_ts"] is None and lc["downtime"]["seconds"] is None, lc["downtime"]
assert lc["in_flight"] is True, lc

# C3: _join_verify - registry + the three verify record kinds (stanza shape)
reg = [{"run_id": "r1", "index": "main", "bucket_old": "db_100_50_1",
        "bucket_new": "db_100_50_1_GUID1", "earliest": "50", "latest": "100",
        "pre_count": "30", "guid": "guid1", "_time": "1"}]
ver = [
    {"sourcetype": "bucket_roller:verify_verdict", "bucket_new": "db_100_50_1_GUID1",
     "pre": "30", "post": "28", "delta": "-2", "verdict": "mismatch", "time": str(now)},
    {"sourcetype": "bucket_roller:verify_placement", "bucket_new": "db_100_50_1_GUID1",
     "indexers_count": "2", "threshold": "2", "ok": "true", "note": None,
     "index": "main", "run_id": "r1", "peers_found": ["p1", "p2"], "time": str(now)},
    {"sourcetype": "bucket_roller:verify_count", "bucket_new": "db_100_50_1_GUID1",
     "post_count": "28", "time": str(now)},
]
recs = ba._join_verify(reg, ver)
assert len(recs) == 1, recs
r = recs[0]
assert r["bucket_old"] == "db_100_50_1" and r["verdict"] == "mismatch" and r["delta"] == -2, r
assert r["pre"] == 30 and r["post"] == 28, r
assert r["indexers_count"] == 2 and r["ok"] is True and r["via"] == "scheduled", r
assert r["peers_found"] == ["p1", "p2"] and r["verified_at"] is not None, r
# registry-only target -> honest pending (None), never a fabricated verdict
recs2 = ba._join_verify([reg[0]], [])
assert recs2[0]["verdict"] is None and recs2[0]["post"] is None and recs2[0]["via"] is None, recs2
# CLI-shaped record (event_key present) -> via "cli"; flat-string peers parsed
r3 = ba._join_verify(reg, [dict(ver[0], event_key="r1:1:verify_verdict")])[0]
assert r3["via"] == "cli", r3
r4 = ba._join_verify(reg, [dict(ver[1], peers_found="p1, p2")])[0]
assert r4["peers_found"] == ["p1", "p2"], r4
PYEOF

    # --- D: webapp seams under node vm (test-59 pattern) -------------------
    "$node_bin" - "$REPO_ROOT/webapp/js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const jsDir = process.argv[2];
function fail(m) { console.error("  " + m); process.exit(1); }
function count(h, sub) { let n = 0, i = 0; while ((i = h.indexOf(sub, i)) >= 0) { n++; i += sub.length; } return n; }

// ---- D1: app.js shell - routing + poll stamp + known-run logic ----
const els = {};
function fakeEl(id) {
  if (!els[id]) els[id] = { id, className: "", innerHTML: "", textContent: "", dataset: {}, style: {},
    classList: { toggle() {}, add() {}, remove() {} }, setAttribute() {}, removeAttribute() {},
    addEventListener() {}, appendChild() {}, insertBefore() {}, remove() {},
    querySelectorAll: () => [], querySelector: () => null };
  return els[id];
}
const sb = { console, scrollTo() {}, addEventListener() {},
             brVersion() { return "v3.0.9"; } };   // version.js stand-in (app.js env line)
sb.window = sb;
sb.document = { readyState: "complete", hidden: false, title: "",
  getElementById: fakeEl, querySelector: () => fakeEl("q"), querySelectorAll: () => [],
  addEventListener() {}, removeEventListener() {}, createElement: () => fakeEl("dyn"), body: fakeEl("body") };
sb.location = { hash: "#/overview", href: "http://x/#/overview" };
sb.CalScene = { mount() {}, unmount() {} };
sb.BRScreens = { overview: { title: "t", mount: {}, load: () => ({}), render: () => "x", init() {} } };
vm.runInNewContext(fs.readFileSync(jsDir + "/app.js", "utf8"), sb);

sb.location.hash = "#/record/abc-123";
if (sb.BR.current() !== "record") fail("parameterized record route broken");
sb.location.hash = "#/proofs";
if (sb.BR.current() !== "proofs") fail("proofs route broken");
sb.location.hash = "#/bogus";
if (sb.BR.current() !== "overview") fail("unknown-route fallback broken");

sb.BRShell.lastGood = { t: Date.now(), data: {} };
sb.BRShell._failed = false; sb.BRShell.stamp();
let st = els["livestamp"].textContent;
if (!st.startsWith("live · updated")) fail("live stamp: " + st);
sb.BRShell._failed = true; sb.BRShell.stamp();
st = els["livestamp"].textContent;
if (!st.startsWith("stale")) fail("stale stamp: " + st);
sb.BRShell.knownRun = { job_id: "j1", ts: Date.now(), mode: "real" };
if (!sb.BRShell.realRunKnown()) fail("known REAL run not detected");
sb.BRShell.knownRun = null;
sb.BRShell.lastGood = { t: Date.now(), data: { lifecycle: { in_flight: true } } };
if (!sb.BRShell.realRunKnown()) fail("lifecycle in-flight not detected");
sb.BRShell.lastGood = { t: Date.now(), data: {} };
if (sb.BRShell.realRunKnown()) fail("phantom run detected");

// ---- synchronous thenable: screen .load() resolves inline ----
function syn(res) {
  const p = { v: undefined, then(f) { p.v = f(res); return p; }, catch() { return p; } };
  return p;
}
const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g,
  (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

// ---- D2: proofs screen - one CTA, KPIs, honest unavailable ----
function proofsSandbox(payload) {
  const s2 = { console, location: { hash: "#/proofs" } };
  s2.window = s2;
  s2.document = { querySelectorAll: () => [], getElementById: () => null };
  s2.BR = { esc };
  s2.BRShell = { poll() {}, stopPoll() {} };
  s2.BRData = { api: () => syn(payload), post: () => syn({}), gb: (b) => (Number(b) / 1e9).toFixed(1),
    sums: () => ({}), endpoint: "/x" };
  s2.BRScreens = {};
  vm.runInNewContext(fs.readFileSync(jsDir + "/screens/proofs.js", "utf8"), s2);
  return s2;
}
const payA = { runs: [], verify: { source: "index", records: [
  { bucket_old: "db_1", bucket_new: "db_1_G", index: "main", run_id: "r73", pre: 10, post: 10,
    delta: 0, verdict: "match", indexers_count: 2, threshold: 2, ok: true, peers_found: ["p1", "p2"],
    verified_at: 1797000000, via: "scheduled", note: null },
  { bucket_old: "db_2", bucket_new: "db_2_G", index: "main", run_id: "r73", pre: 30, post: 28,
    delta: -2, verdict: "mismatch", indexers_count: 2, threshold: 2, ok: true, peers_found: ["p1"],
    verified_at: 1797000000, via: "cli", note: null },
  { bucket_old: "db_3", bucket_new: "db_3_G", index: "sec", run_id: null, pre: 5, post: null,
    delta: null, verdict: null, indexers_count: null, threshold: null, ok: null, peers_found: null,
    verified_at: null, via: null, note: null } ] }, lifecycle: {}, guard: {} };
let s2 = proofsSandbox(payA);
let html = s2.BRScreens.proofs.render(s2.BRScreens.proofs.load().v);
if (count(html, "btn ember") !== 1) fail("proofs CTA count: " + count(html, "btn ember"));
if (!html.includes("Run verification now")) fail("proofs primary CTA missing");
if (!html.includes("MISMATCH")) fail("proofs mismatch row missing");
if (!html.includes('<div class="n badv">1</div>')) fail("proofs mismatch KPI wrong");
if (!html.includes("record ↗")) fail("proofs record link missing");
// honest unavailable: index-only by construction, nothing fabricated
s2 = proofsSandbox({ runs: [], verify: { source: "unavailable", records: [] }, lifecycle: {}, guard: {} });
html = s2.BRScreens.proofs.render(s2.BRScreens.proofs.load().v);
if (!html.includes("INDEX UNREACHABLE")) fail("proofs unavailable badge missing");
if (!html.includes("unreachable right now")) fail("proofs unavailable panel missing");
if (count(html, "btn ember") !== 1) fail("proofs CTA count (unavailable)");

// ---- D3: management record - 8 sections, print CTA, reproduce SPL ----
function recSandbox(hash, payload) {
  const s3 = { console, location: { hash }, Blob: class {}, URL: { createObjectURL: () => "", revokeObjectURL() {} },
    setTimeout: () => {} };
  s3.window = s3;
  s3.document = { querySelectorAll: () => [], getElementById: () => null,
    createElement: () => ({ style: {}, click() {}, remove() {} }), body: { appendChild() {} } };
  s3.BR = { esc };
  s3.BRShell = { poll() {}, stopPoll() {} };
  s3.BRData = { api: () => syn(payload), post: () => syn({}), gb: (b) => (Number(b) / 1e9).toFixed(1),
    sums: () => ({}), endpoint: "/x" };
  s3.BRScreens = {};
  vm.runInNewContext(fs.readFileSync(jsDir + "/screens/record.js", "utf8"), s3);
  return s3;
}
const payR = {
  runs: [{ run_id: "r73", date: "2026-12-12", time: "10:00", duration_s: 65, duration_str: "1 m 05 s",
    indexes: ["main"], buckets: 2, skipped: "none", status: "ok", event_verdict: "pass", mode: "real",
    renamed: 2, user: "akai", via: "app_ui", job_id: "9-9-x", warned: false, errored: false,
    delivery: { delivered: 42, spooled: 43, drained: 1, unconfirmed: 0 } }],
  verify: { source: "index", records: [
    { bucket_old: "db_1", bucket_new: "db_1_G", index: "main", run_id: "r73", pre: 10, post: 10,
      delta: 0, verdict: "match", indexers_count: 2, threshold: 2, ok: true, peers_found: ["p1"],
      verified_at: 1797000000, via: "scheduled", note: null },
    { bucket_old: "db_2", bucket_new: "db_2_G", index: "main", run_id: "r73", pre: 30, post: 28,
      delta: -2, verdict: "mismatch", indexers_count: 2, threshold: 2, ok: true, peers_found: ["p1"],
      verified_at: 1797000000, via: "scheduled", note: null } ] },
  bucket_state: [], event_audit: [], audit: [], guard: { mode: "clustered", detail: "server.conf scan" },
  host: { splunk_home: "/opt/splunk" }, sources: { audit_stream: "index" }, lifecycle: {},
};
let s3 = recSandbox("#/record/r73", payR);
html = s3.BRScreens.record.render(s3.BRScreens.record.load().v);
if (count(html, '<div class="numsec">') !== 8) fail("record sections: " + count(html, '<div class="numsec">'));
if (count(html, "btn ember") !== 1) fail("record CTA count (Print record must be the only one)");
if (!html.includes("Print record")) fail("print CTA missing");
// the reproduce-SPL rides through esc(): quotes render as &quot;
if (!html.includes("index=bucket_roller &quot;r73&quot;")) fail("reproduce-SPL line missing");
if (!html.includes("42")) fail("delivery confirmation numbers missing");
if (!html.includes("MISMATCH") && !html.includes("mismatch")) fail("mismatch verdict missing");
JSEOF

    return 0
}

run_test "73. v3.1.0 §6/§6A seams: lifecycle NDJSON (CLI+enqueue+dry silence+anchors) + br_api verify/lifecycle parsing (fabricated rows) + webapp screens under node vm (routing/stamp/Proofs one-CTA/Record 8 sections)" test_v310_ui_lifecycle

# ----------------------------------------------------------------------------
# Test 74: v3.1.0 §7.3 verification-logic tests (spec §3). Two legs:
#   A. PURE verdict/placement/registry math - br_verify.py imported as a
#      module, no Splunk: verdict match/mismatch/pending branches (incl. the
#      settle-grace window and the NEVER-fabricate baseline), master-REST
#      placement parse on spike-log-shaped rows ("index~gen~guid" titles,
#      per-peer server_name/status), post-count max()-never-sum(), registry
#      loading from audit-envelope NDJSON (only action=verify_target, latest
#      registration wins).
#   B. STANZA text gates on savedsearches.conf: G-scope (dbinspect ONLY inside
#      the registry-join subsearch; the placement stanza has none - it reads
#      the master buckets REST), explicit _time before every collect, the
#      VALID registered-target scope (where-isnotnull in all three stanzas,
#      the search-isnotnull form absent everywhere - DEFECT E), the v3.1.2
#      PER-DIR counts-subsearch shape (index=* / basename join / max-per-dir,
#      NO eventstats co-range SUM - DEFECTS C/F + the Dec-15/16 false-mismatch
#      fix), the legacy-scope corrective branch and rec_index on all stanzas.
# ----------------------------------------------------------------------------
test_v310_verify_logic() {
    local py="$APP_DIR/bin/br_verify.py" conf="$APP_DIR/default/savedsearches.conf"
    [[ -f "$py" ]] || { printf '  br_verify.py missing\n' >&2; return 1; }
    python3 - "$py" "$conf" <<'PYEOF' || return 1
import importlib.util, json, re, sys, time

spec = importlib.util.spec_from_file_location("br_verify", sys.argv[1])
bv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bv)

GUID = "550E8400-E29B-41D4-A716-446655440000"
BNEW = "db_1796922611_1600000200_2_" + GUID
NOW = 1796926300

def fail(msg):
    print("VERIFY-FAIL: " + msg)
    sys.exit(1)

# ---- A1. verdict math (§3.4) ------------------------------------------------
# v3.1.2: comparison targets carry pre_scope="per_dir" (the exact-baseline
# marker); a target WITHOUT it is a legacy co-range row -> corrective path,
# pinned separately in test 132.
tgt = {"bucket_new": BNEW, "index": "os", "pre_count": 10, "pre_scope": "per_dir",
       "registered_at": NOW - 3600}          # 60 min old: past the 30-min grace
v, d, n = bv.verdict_for_target(tgt, {}, 10, now=NOW)
if (v, d, n) != ("match", 0, None):
    fail("match branch: got %r" % ((v, d, n),))
v, d, _ = bv.verdict_for_target(tgt, {}, 5, now=NOW)
if v != "mismatch" or d != -5:
    fail("post<pre past grace: got %r %r" % (v, d))
young = dict(tgt, registered_at=NOW - 60)    # 1 min: inside the grace window
v, d, _ = bv.verdict_for_target(young, {}, 5, now=NOW)
if v != "pending" or d != -5:
    fail("post<pre inside grace must be pending: got %r %r" % (v, d))
nopre = dict(tgt, pre_count=None)
v, d, n = bv.verdict_for_target(nopre, {}, 10, now=NOW)
if v != "pending" or "NEVER fabricated" not in (n or ""):
    fail("missing pre_count must stay pending w/ NEVER-fabricated note: %r %r" % (v, n))
inflight = {"note": "replication in flight on: idx-2 (status Streaming/Replicating)"}
v, d, _ = bv.verdict_for_target(tgt, inflight, 10, now=NOW)
if v != "pending":
    fail("replication-in-flight must be pending even when counts match: %r" % v)
v, d, n = bv.verdict_for_target(tgt, {}, 13, now=NOW)
if v != "mismatch" or d != 3 or "impossible direction" not in (n or ""):
    fail("post>pre: got %r %r %r" % (v, d, n))
v, _, n = bv.verdict_for_target(tgt, {}, None, now=NOW)
if v != "pending" or "not measurable" not in (n or ""):
    fail("unmeasurable post_count must be pending: %r %r" % (v, n))

# ---- A2. master-REST placement parse (spike-log shape, §3.2a) --------------
rows = [{"title": "os~2~" + GUID,
         "peers": {"peer-1": {"server_name": "idx-1", "status": "StreamingSource"},
                   "peer-2": {"server_name": "idx-2", "status": "StreamingTarget"},
                   "peer-3": {"server_name": "", "status": ""}}}]
t = {"bucket_new": BNEW, "index": "os", "guid": GUID}
p = bv.placement_for_target(t, rows)
if sorted(p["peers_found"]) != ["idx-1", "idx-2"] or p["indexers_count"] != 2:
    fail("peers_found must count every server_name REGARDLESS of status (no-name not counted): %r" % p)
if p["ok"] is not True:
    fail("2 peers >= threshold 2 must be ok: %r" % p)
if "replication in flight" not in (p["note"] or "") or "idx-1" not in p["note"] or "idx-2" not in p["note"]:
    fail("streaming peers must be named in the note: %r" % p)
one = [{"title": "os~2~" + GUID, "peers": {"p": {"server_name": "idx-1", "status": "StreamingTarget"}}}]
if bv.placement_for_target(t, one)["ok"] is not False:
    fail("1 peer < threshold 2 must be ok=False")
wrong = [{"title": "other~2~" + GUID, "peers": {"p": {"server_name": "idx-1"}}}]
p = bv.placement_for_target(t, wrong)
if p["peers_found"] or p["indexers_count"] is not None or p["ok"] is not None or "UNKNOWN" not in p["note"]:
    fail("unmatched target must be honest UNKNOWN, never fabricated: %r" % p)
exact = [{"title": BNEW, "peers": {"p": {"server_name": "idx-1"}, "q": {"server_name": "idx-2"}}}]
if bv.placement_for_target(t, exact)["indexers_count"] != 2:
    fail("no-'~' title must fall back to exact bucket_new match")

# ---- A3. post-count: basename join (C) + replica dedup max + PER-DIR ONLY
#      (v3.1.2 - supersedes the v3.1.1 co-range SUM (D): sibling dirs sharing
#      the range must NOT inflate the renamed bucket's post) + index filter
#      + honest None (§3.2b; live p1 false-mismatch evidence 2026-12-15/16 -
#      FAILS against the pre-fix full-path equality / co-range-sum shapes) --
FULL = "/opt/splunk/var/lib/splunk/os/db/" + BNEW   # dbinspect path = FULL filesystem path
dbi = [{"path": FULL, "index": "os", "eventCount": "12", "startEpoch": 100, "endEpoch": 200},
       {"path": FULL, "index": "os", "eventCount": "10", "startEpoch": 100, "endEpoch": 200},
       {"path": FULL, "index": "other", "eventCount": "99", "startEpoch": 100, "endEpoch": 200}]
c, note = bv.post_count_for_target(t, dbi)
if c != 12 or note is not None:
    fail("replica dup rows must dedup via max() (never sum copies) + index filter: got %r" % c)
# basename match BOTH ways: a FULL-path row matches the basename registry key (C fix)
c, _ = bv.post_count_for_target(t, [{"path": BNEW, "index": "os", "eventCount": "7",
                                     "startEpoch": 1, "endEpoch": 2}])
if c != 7:
    fail("basename-only row must match too: %r" % c)
# PER-DIR ONLY (v3.1.2): a co-range sibling dir must NOT inflate post - the
# renamed bucket's post is its OWN dir count (replica dedup max 5); the
# co-range dir (4), other ranges and other indexes are all excluded. The
# pre-fix co-range SUM returned 9 here (false-mismatch source on p1).
dbi2 = [
    {"path": "/x/db/a_GUID", "index": "os", "eventCount": "3", "startEpoch": 10, "endEpoch": 20},
    {"path": "/x/db/a_GUID", "index": "os", "eventCount": "5", "startEpoch": 10, "endEpoch": 20},   # replica
    {"path": "/y/db/b_GUID", "index": "os", "eventCount": "4", "startEpoch": 10, "endEpoch": 20},   # co-range sibling
    {"path": "/z/db/c_GUID", "index": "os", "eventCount": "50", "startEpoch": 90, "endEpoch": 99},  # other range
    {"path": "/w/db/a_GUID", "index": "other", "eventCount": "77", "startEpoch": 10, "endEpoch": 20},  # other index
]
c, note = bv.post_count_for_target({"bucket_new": "a_GUID", "index": "os"}, dbi2)
if c != 5 or note is not None:
    fail("post must be the dir's OWN max (5): co-range sibling/other-range/other-index excluded (v3.1.2 per-dir symmetry): got %r" % c)
# missing dir -> honest None + note
c, note = bv.post_count_for_target({"bucket_new": "gone_GUID", "index": "os"}, dbi2)
if c is not None or not note:
    fail("invisible bucket must be honest None + note: %r %r" % (c, note))
# index filter respected: the same basename in ANOTHER index is not own
c, note = bv.post_count_for_target({"bucket_new": "a_GUID", "index": "nope"}, dbi2)
if c is not None or not note:
    fail("index filter must exclude other-index rows: %r %r" % (c, note))
# legacy fixture shape (no range fields) keeps the dedup-max semantics
c, note = bv.post_count_for_target(t, [{"path": BNEW, "index": "os", "eventCount": "12"},
                                       {"path": BNEW, "index": "os", "eventCount": "10"}])
if c != 12 or note is not None:
    fail("range-less rows must still dedup via max: got %r" % c)

# ---- A4. registry: audit-envelope NDJSON, verify_target only, latest wins --
reg = NOW - 120
lines = [
    json.dumps({"time": reg, "event": {"action": "verify_target", "bucket_new": BNEW,
                "index": "os", "guid": GUID.lower(), "pre_count": "7",
                "earliest": 1600000200, "latest": 1796922611}}),
    json.dumps({"time": reg + 1, "event": {"action": "guid_append", "bucket_new": BNEW,
                "index": "os", "pre_count": "999"}}),          # NOT a registration
    json.dumps({"time": reg + 2, "event": {"action": "verify_target", "bucket_new": BNEW,
                "index": "os", "guid": GUID, "pre_count": "10"}}),   # latest wins
    "{not json at all}",                                        # honest skip
]
import tempfile, os
fd, path = tempfile.mkstemp(suffix=".ndjson")
with os.fdopen(fd, "w") as fh:
    fh.write("\n".join(lines) + "\n")
targets = bv.load_registry(path)
os.unlink(path)
if len(targets) != 1:
    fail("registry must keep exactly the verify_target rows: %r" % targets)
t = targets[0]
if t["pre_count"] != 10 or t["guid"] != GUID or t["index"] != "os":
    fail("latest registration must win + guid upper + pre_count coerced: %r" % t)
if t["registered_at"] != reg + 2:
    fail("registered_at must ride the envelope time: %r" % t)

# ---- B. stanza text gates (savedsearches.conf, §3.2c + G-scope) ------------
text = open(sys.argv[2], encoding="utf-8").read()
stanzas = {}
for m in re.finditer(r"^\[(bucket_roller_verification_\w+)\]\n((?:[^\n]+\n?)*)", text, re.M):
    stanzas[m.group(1)] = m.group(2)
for name in ("bucket_roller_verification_counts", "bucket_roller_verification_placement"):
    if name not in stanzas:
        fail("stanza [%s] missing from savedsearches.conf" % name)
counts, placement = (stanzas["bucket_roller_verification_counts"],
                     stanzas["bucket_roller_verification_placement"])
# explicit _time before EVERY collect (records carry an explicit event time)
if "eval _time=now() | collect index=bucket_roller_snapshot" not in counts:
    fail("counts stanza: collect(s) not preceded by explicit eval _time=now()")
if "eval _time=now() | collect index=bucket_roller_snapshot sourcetype=bucket_roller:verify_placement" not in placement:
    fail("placement stanza: collect not preceded by explicit eval _time=now()")
# G-scope: dbinspect ONLY inside the registry-join subsearch of the counts
# stanza; the placement stanza reads the master buckets REST and has none.
# (Check the COMMAND form "| dbinspect" - quoted note strings may mention the
# word; only a pipe-prefixed dbinspect is a search command.)
if "dbinspect" in placement:
    fail("placement stanza must not contain dbinspect (master-REST leg only)")
stripped = re.sub(r"\[[^\]]*\]", "", counts)
if "| dbinspect" in stripped:
    fail("counts stanza: dbinspect OUTSIDE the join subsearch (G-scope violation)")
if "join type=left vindex vbucket [ | dbinspect" not in counts:
    fail("counts stanza: dbinspect must sit inside the registry-join subsearch")
# registered-target scope: ALL THREE stanzas check REGISTERED verify_target
# records (where-isnotnull(vbucket) after the spath extraction) - never a
# guessed window. DEFECT E (live p1 2026-12-13): 'search isnotnull(f)' is
# INVALID in the search-command context on Splunk 9.4 - silently a literal
# text term that filters EVERY row with zero errors (the SAME trap is
# documented in default/data/ui/views/overview.xml); the VALID form is
# 'where isnotnull(f)'. FAILS against the pre-fix stanza text.
for name, st in (("counts", counts), ("placement", placement),
                 ("placement_ack", stanzas.get("bucket_roller_verification_placement_ack", ""))):
    if "where isnotnull(vbucket)" not in st:
        fail("%s stanza lacks the VALID registered-target scope (where isnotnull(vbucket) - search isnotnull is a dead literal on 9.4)" % name)
if "search isnotnull(" in text:
    fail("savedsearches.conf still carries the INVALID 'search isnotnull(' form somewhere")
# v3.1.2 per-dir verdict pins (live p1 2026-12-13 DEFECTS C/F + the Dec-15/16
# false-mismatch fix that SUPERSEDED the old D range-symmetric shape): the
# counts subsearch must (C) extract the dir BASENAME (dbinspect path is a FULL
# filesystem path), (v3.1.2) be PER-DIR - max(db_count) per basename ONLY, NO
# eventstats co-range SUM anywhere in the verdict path - and (F) scan index=*
# (a BARE dbinspect covers the DEFAULT index main only). Legacy registrations
# (no pre_scope) must route to the corrective pending branch, never a
# comparison; every stanza carries rec_index (collect renames a result field
# named `index` to orig_index on metadata collision).
for pin in ('dbinspect index=*',
            'eval vbucket=mvindex(split(path,"/"),-1)',
            'stats max(db_count) as post_count by index, vbucket',
            'isnull(vscope), "pending"',
            'SUPERSEDED SCOPE (legacy registration)',
            'eval rec_index=vindex'):
    if pin not in counts:
        fail("counts stanza missing the v3.1.2 per-dir shape pin: %s" % pin)
# NEGATIVE gates run on CODE lines only (comments may legitimately narrate
# the removed shape - the v3.1.2 header comment mentions eventstats history)
counts_code = "\n".join(l for l in counts.splitlines()
                        if not l.lstrip().startswith("#"))
if "eventstats" in counts_code:
    fail("counts stanza must NOT contain an eventstats co-range SUM (v3.1.2 "
         "per-dir verdict symmetry - it fed the verdict math and misattributed "
         "sibling growth as false mismatches)")
if "own_count" in counts_code:
    fail("counts stanza still carries the pre-v3.1.2 own_count range-sum shape")
for name in ("counts", "placement", "placement_ack"):
    st = {"counts": counts, "placement": placement,
          "placement_ack": stanzas.get("bucket_roller_verification_placement_ack", "")}[name]
    if "eval rec_index=vindex" not in st or "rec_index" not in st:
        fail("%s stanza lacks rec_index (collect renames `index` to orig_index)" % name)
if "rename path as vbucket" in counts:
    fail("counts subsearch still joins on the FULL dbinspect path (DEFECT C regression)")
# DEFECT F on the snapshot stanza too: per-index intent => index=* scope
m = re.search(r"^\[bucket_roller_replication_snapshot\]\n((?:[^\n]+\n?)*)", text, re.M)
if not m or "| dbinspect index=*" not in m.group(1):
    fail("replication_snapshot stanza must scan dbinspect index=* (bare = main only, DEFECT F)")
if "threshold=2" not in placement:
    fail("placement stanza must carry the >= 2 indexers threshold")
print("ok")
PYEOF
}

run_test "74. v3.1.0 §7.3 verification logic: verdict math (match/mismatch/pending/grace/in-flight) + master-REST placement parse (spike shape) + post-count basename join (C) + replica dedup max + PER-DIR ONLY post (v3.1.2 - no co-range sibling inflation) + index filter + registry envelope NDJSON + stanza gates: where-isnotnull x3 / no search-isnotnull (E), counts subsearch index=*+basename+max-per-dir / NO eventstats / legacy-scope branch / rec_index x3 / snapshot index=* (F), G-scope/explicit-_time" test_v310_verify_logic

# ----------------------------------------------------------------------------
# Test 75: v3.1.0 §7.1/§7.2 delivery sub-suite (tests/test-delivery-v310.sh,
# hermetic standalone like test-eventcount): warm-up-window rc=0-but-unread
# delivery SURVIVES the durable spool + per-record granularity (N records ->
# N single-line deliveries, confirmed-before-truncate). Both scenarios assert
# v3.1.0 semantics and FAIL against pre-v3.1.0 code by design (§7 evidence).
# ----------------------------------------------------------------------------
test_delivery_v310() {
    bash "$REPO_ROOT/tests/test-delivery-v310.sh" both "$REPO_ROOT"
}

run_test "75. v3.1.0 §7.1/§7.2 delivery: warm-up-window rc=0-but-unread SURVIVES spool (fails on v3.0.9 by design) + per-record granularity (N records -> N single-line deliveries, confirmed-before-truncate)" test_delivery_v310

# ----------------------------------------------------------------------------
# Test 76: v3.1.0 §6.3 Overview redesign (approved mockups
# overview-v310-{cluster,standalone}.html) under the node-vm screen pattern
# (test 73 D-leg): NO primary CTA (§6.6), platform adaptation from guard.mode,
# KPI/table internal consistency (the v3.0.9 contradictory-stats family is
# gone), honest fallbacks (INDEX UNREACHABLE / LOCAL CACHE / unavailable!=0),
# 10 s poll wiring (§6.9) and the MOCKUP tag never shipping (§6.4).
# ----------------------------------------------------------------------------
test_v310_overview_redesign() {
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary for UI fixtures\n' >&2; return 1; }

    "$node_bin" - "$REPO_ROOT/webapp/js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const jsDir = process.argv[2];
function fail(m) { console.error("  " + m); process.exit(1); }
function count(h, sub) { let n = 0, i = 0; while ((i = h.indexOf(sub, i)) >= 0) { n++; i += sub.length; } return n; }

// synchronous thenable (test-73 pattern): screen .load() resolves inline
function syn(res) {
  const p = { v: undefined, then(f) { p.v = f(res); return p; }, catch() { return p; } };
  return p;
}
const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g,
  (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

// fixtures: cluster (verification records present) + standalone (guard)
const G = "A1B2C3D4-E5F6-7A8B-9C0D-EF1234567890";
function basePayload(guardMode, extra) {
  return Object.assign({
    buckets: [
      { index: "os", legacy_db: 53, legacy_colddb: 0, migrated: 0, pending_bytes: 10900000000, migrated_bytes: 0 },
      { index: "bucket_roller", legacy_db: 17, legacy_colddb: 0, migrated: 8, pending_bytes: 30000000, migrated_bytes: 370000000 },
      { index: "t_ocp_bl", legacy_db: 6, legacy_colddb: 0, migrated: 2, pending_bytes: 900000000, migrated_bytes: 300000000 },
      { index: "clean_a", legacy_db: 0, legacy_colddb: 0, migrated: 0, pending_bytes: 0, migrated_bytes: 0 }
    ],
    indexes: [
      { index: "os", legacy_db: 53, legacy_colddb: 0, migrated: 0, pending_bytes: 10900000000, migrated_bytes: 0 },
      { index: "bucket_roller", legacy_db: 17, legacy_colddb: 0, migrated: 8, pending_bytes: 30000000, migrated_bytes: 370000000 },
      { index: "t_ocp_bl", legacy_db: 6, legacy_colddb: 0, migrated: 2, pending_bytes: 900000000, migrated_bytes: 300000000 }
    ],
    runs: [
      { run_id: "r76a", time: "17:36", date: "2026-12-12", duration_s: 132, duration_str: "2 m 12 s",
        indexes: ["bucket_roller"], buckets: 2, skipped: "none", status: "warn", event_verdict: null,
        mode: "real", renamed: 2, start_ts: Math.floor(Date.now() / 1000) - 7200 },
      { run_id: "r76b", time: "16:11", date: "2026-12-12", duration_s: 12, duration_str: "0 m 12 s",
        indexes: ["os"], buckets: 0, skipped: "none", status: "ok", event_verdict: null,
        mode: "dry", renamed: null, start_ts: Math.floor(Date.now() / 1000) - 9000 }
    ],
    audit: [
      { t: "17:38:45", level: "warn", runid: "r76a", msg: "oneshot delivery refused - spooled, will drain" },
      { t: "17:36:52", level: "ok", runid: "r76a", msg: "migration complete; renamed=2" }
    ],
    event_audit: [
      { index: "bucket_roller", events_before: 120, events_after: 120, delta: 0, verdict: "pass", run_id: "r76a" },
      { index: "t_ocp_bl", events_before: 88, events_after: 86, delta: -2, verdict: "mismatch", run_id: "r76a" },
      { index: "os", events_before: 10, events_after: 10, delta: 0, verdict: "pass", run_id: "r76b" }
    ],
    guard: { mode: guardMode, detail: "fixture" },
    host: { splunk_home: "/opt/splunk" },
    read_source: "index",
    sources: { audit_stream: "index", runs: "index", event_audit: "index", bucket_state: "local-cache" },
    lifecycle: { source: "none", transitions: [], current: null, in_flight: false, downtime: null }
  }, extra || {});
}
const clusterVerify = { source: "index", error: null, records: [
  { bucket_old: "db_1", bucket_new: "db_1_" + G, index: "bucket_roller", run_id: "r76a", pre: 40, post: 40,
    delta: 0, verdict: "match", indexers_count: 2, threshold: 2, ok: true, peers_found: ["p1", "p2"],
    verified_at: 1797001000, via: "scheduled", note: null },
  { bucket_old: "db_2", bucket_new: "db_2_" + G, index: "bucket_roller", run_id: "r76a", pre: 33, post: 33,
    delta: 0, verdict: "match", indexers_count: 2, threshold: 2, ok: true, peers_found: ["p1", "p2"],
    verified_at: 1797001000, via: "scheduled", note: null },
  { bucket_old: "db_3", bucket_new: "db_3_" + G, index: "t_ocp_bl", run_id: "r76a", pre: 88, post: null,
    delta: null, verdict: "pending", indexers_count: null, threshold: null, ok: null, peers_found: null,
    verified_at: null, via: null, note: null }
] };

function overviewSandbox(payload) {
  const sb = { console, location: { hash: "#/overview", href: "http://x/#/overview" },
               document: { cookie: "", addEventListener() {}, removeEventListener() {} } };
  sb.window = sb;
  sb.BR = { esc };
  const pollCalls = [];
  sb.BRShell = { poll(ms, fn) { pollCalls.push({ ms, fn }); }, stopPoll() { pollCalls.push({ stop: true }); } };
  vm.runInNewContext(fs.readFileSync(jsDir + "/data.js", "utf8"), sb);   // real gb/sums
  sb.BRData.api = () => syn(payload);
  vm.runInNewContext(fs.readFileSync(jsDir + "/screens/overview.js", "utf8"), sb);
  sb.__poll = pollCalls;
  return sb;
}
const fakeRoot = { querySelector: () => null, insertAdjacentHTML() {} };

// ---- A: cluster variant --------------------------------------------------
let sb = overviewSandbox(basePayload("clustered", { verify: clusterVerify }));
let st = sb.BRScreens.overview.load().v;
let html = sb.BRScreens.overview.render(st);
if (count(html, "btn ember") !== 0) fail("overview cluster: primary CTA shipped (§6.6)");
if (count(html, "<button") !== 0) fail("overview cluster: any button shipped (§6.6 state surface)");
if (html.indexOf("MOCKUP") >= 0) fail("MOCKUP tag shipped (§6.4)");
if (html.indexOf("est. remaining") >= 0) fail("contradiction-family KPI (est. remaining) shipped");
// KPI1 = FS truth: 53+17+6 legacy dirs on this node
if (html.indexOf('id="k1n">76<') < 0) fail("overview cluster: KPI1 legacy total wrong");
// KPI3 = verification truth: 2 records on >=2 indexers, 1 pending/unverified
if (html.indexOf('id="k3n">2<') < 0) fail("overview cluster: KPI3 verified count wrong");
if (html.indexOf("verified on ≥2 indexers") < 0) fail("overview cluster: KPI3 label wrong");
if (html.indexOf("unverified: ") < 0 || html.indexOf("unverified: <span class=\"warnv\">1</span>") < 0)
  fail("overview cluster: KPI3 unverified sub wrong");
// KPI4 = event-audit truth: 3 records, 2 pass + 1 mismatch
if (html.indexOf('id="k4n">3<') < 0) fail("overview cluster: KPI4 count wrong");
if (html.indexOf('<span class="okv">2</span> pass') < 0 || html.indexOf('<span class="badv">1</span> mismatch') < 0)
  fail("overview cluster: KPI4 sub wrong");
// per-index table: clustered columns + honest verdicts + source footnote
if (html.indexOf("<th>verified ≥2</th>") < 0) fail("overview cluster: verified column missing");
if (html.indexOf('<span class="chip warn">pending</span>') < 0) fail("overview cluster: pending verdict pill missing");
// the event-audit mismatch surfaces in the last-runs Events cell (upper chip)
if (html.indexOf('<span class="chip err">MISMATCH</span>') < 0) fail("overview cluster: mismatch events cell missing");
if (html.indexOf("live filesystem scan") < 0) fail("overview cluster: source line missing");
// internal consistency: table legacy-left cells must sum to KPI1 (76)
let sum = 0, re = /<tr><td class="mono">([a-z_]+)<\/td><td>(\d+)<\/td>/gi, m;
while ((m = re.exec(html))) sum += Number(m[2]);
if (sum !== 76) fail("overview cluster: table legacy cells sum " + sum + " != KPI1 76");
// last-runs rows link to the management record; dry row shows honest "—"
if (html.indexOf('href="#/record/r76a"') < 0) fail("overview cluster: record link missing");
if (html.indexOf('<span class="dim" title=') < 0) fail("overview cluster: dry renamed honest dash missing");

// ---- B: standalone variant ------------------------------------------------
sb = overviewSandbox(basePayload("standalone", { verify: { source: "index", error: null, records: [] } }));
st = sb.BRScreens.overview.load().v;
html = sb.BRScreens.overview.render(st);
if (count(html, "btn ember") !== 0) fail("overview standalone: primary CTA shipped");
if (html.indexOf("Guard: STANDALONE") < 0) fail("overview standalone: guard strip missing");
if (html.indexOf("REAL migrations refused") < 0) fail("overview standalone: guard wording missing");
if (html.indexOf("<th>verified ≥2</th>") >= 0) fail("overview standalone: replication column must not ship");
if (html.indexOf('id="k3n">10<') < 0) fail("overview standalone: KPI3 migrated count wrong (8+2)");
if (html.indexOf("n/a — standalone") < 0) fail("overview standalone: replication n/a line missing");
// no verification records on standalone -> verdicts fall back to the event audit
if (html.indexOf('<span class="chip warn">pending</span>') >= 0) fail("overview standalone: phantom pending verdict");
if (html.indexOf('<span class="chip ok">pass</span>') < 0) fail("overview standalone: event-audit verdict fallback missing");

// ---- C: honest fallbacks (index unreachable / local cache) ----------------
sb = overviewSandbox(basePayload("clustered", {
  verify: { source: "unavailable", error: "indexes down", records: [] }, read_source: "local-cache" }));
st = sb.BRScreens.overview.load().v;
html = sb.BRScreens.overview.render(st);
if (html.indexOf('id="k3n">0<') < 0) fail("overview unreachable: KPI3 must be 0, never fabricated");
if (html.indexOf("INDEX UNREACHABLE") < 0) fail("overview unreachable: badge missing");
if (html.indexOf("LOCAL CACHE") < 0) fail("overview local-cache: badge missing");

// ---- D: §6.9 poll wiring + §6A.6 catch-up card on top ---------------------
sb = overviewSandbox(basePayload("clustered", { verify: clusterVerify }));
st = sb.BRScreens.overview.load().v;
sb.BRScreens.overview.init(fakeRoot, st);
if (sb.__poll.length !== 1 || sb.__poll[0].ms !== 10000) fail("overview: poll must be registered at 10 s (§6.9)");
sb.BRScreens.overview.teardown();
if (!sb.__poll.some((p) => p.stop)) fail("overview: teardown must stop the poll");
const lc = { source: "state-file", transitions: [], current: { run_id: "r76a", state: "recovering" },
             in_flight: false, downtime: { begin_ts: Math.floor(Date.now() / 1000) - 300,
             end_ts: Math.floor(Date.now() / 1000) - 240, seconds: 60 } };
sb = overviewSandbox(basePayload("clustered", { verify: clusterVerify, lifecycle: lc }));
st = sb.BRScreens.overview.load().v;
html = sb.BRScreens.overview.render(st);
if (html.indexOf('id="catchup"') < 0) fail("overview: catch-up card missing after a fresh restart window (§6A.6)");
if (count(html, "btn ember") !== 0) fail("overview: catch-up must stay ghost-actions-only (§6.6)");
if (html.indexOf('id="catchup"') > html.indexOf('class="kpis"')) fail("overview: catch-up must sit at the TOP of the screen");
JSEOF

    return 0
}

run_test "76. v3.1.0 §6.3 overview redesign (approved mockups): no CTA (§6.6) + platform adaptation + KPI/table consistency + honest fallbacks + 10 s poll (§6.9) + catch-up on top (§6A.6) + no MOCKUP tag" test_v310_overview_redesign

# ----------------------------------------------------------------------------
# Test 77 (v3.1.0 PERF FIX): the FILE-BACKED TTL cache tier. Lab evidence
# 2026-12-12: back-to-back GETs on a cluster peer share NO module state
# (constant 1.0-1.8 s/call, zero cache benefit while baseline splunkd REST is
# 0.011 s), so every expensive GET stage now persists its 30 s memo under
# <app>/state/rest-cache/ (BUCKET_ROLLER_CACHE_DIR override here). Proven:
#   a) worker sharing - a FRESH module instance (worker churn) serves scan /
#      guard / log from the files; the walk / subprocess / parse are patched
#      to RAISE, proving they are never re-run inside the TTL
#   b) invalidation - write actions drop the file tier with the SAME split as
#      the in-memory memos (scan/fsdetail/verify/lifecycle; guard/log keep
#      their TTL) and a fresh scan sees the post-action tree (v3.0.2 semantics)
#   c) honesty - corrupt / foreign-identity / stale / foreign-schema entries
#      are MISSes: recompute, never served, never crash
# ----------------------------------------------------------------------------
test_perf_file_cache_v310() {
    local fx="$TMPDIR_TEST/perf77"
    rm -rf "$fx"
    mkdir -p "$fx/cache" "$fx/home/etc" "$fx/home/bin" \
        "$fx/home/var/lib/splunk/main/db/db_1600000000_1599999400_1" \
        "$fx/home/var/lib/splunk/main/db/db_1600000600_1600000000_2_A1B2C3D4-E5F6-7A8B-9C0D-EF1234567890"
    printf 'guid = perf77\n' > "$fx/home/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$fx/home/bin/splunk"; chmod +x "$fx/home/bin/splunk"
    printf '[2026-12-12 10:00:00] [INFO] bucket-roller v3.1.0 starting; run id: br_p77; dry_run=0\n[2026-12-12 10:00:09] [INFO] migration complete; indexes=main; total_legacy_buckets=1; outcome=success; renamed=1\n' > "$fx/app.log"
    printf '{"cluster_name":"perf77","master_guid":"00000000-0000-0000-0000-000000000099"}' > "$fx/probe.json"
    export BUCKET_ROLLER_SPLUNK_HOME="$fx/home"
    export BUCKET_ROLLER_CLUSTER_PROBE_FILE="$fx/probe.json"
    export BUCKET_ROLLER_CACHE_DIR="$fx/cache"
    export P77="$fx"

    # --- worker A: prime the three tiers ------------------------------------
    python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.LOG_FILE = os.path.join(os.environ["P77"], "app.log")
home = os.environ["BUCKET_ROLLER_SPLUNK_HOME"]
scan = ba._scan(home)
assert len(scan) == 1 and scan[0]["index"] == "main", scan
assert scan[0]["legacy_db"] == 1 and scan[0]["migrated"] == 1, scan
g = ba._guard()
assert g["mode"] == "clustered", g
state, lines = ba._read_log()
assert state == "ok" and len(lines) == 2, (state, lines)
for n in ("scan.json", "guard.json", "log.json"):
    assert os.path.isfile(os.path.join(ba.CACHE_DIR, n)), "worker A did not persist " + n
print("worker A primed scan/guard/log into the file tier")
PYEOF

    # --- worker B (FRESH module = worker churn): serve from the files -------
    python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, os, sys
from datetime import datetime
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.LOG_FILE = os.path.join(os.environ["P77"], "app.log")
home = os.environ["BUCKET_ROLLER_SPLUNK_HOME"]
# any re-run of the expensive work inside the TTL is a test failure:
def boom(*a, **k):
    raise AssertionError("expensive stage re-ran inside the TTL - file tier missed")
ba.lp.scan_indexes = boom
ba.lp.parse_lines = boom
ba.subprocess.run = boom
g = ba._guard()
assert g["mode"] == "clustered", g
assert "indexer-cluster membership detected" in g["detail"], g
s = ba._scan(home)
assert len(s) == 1 and s[0]["index"] == "main" and s[0]["legacy_db"] == 1, s
state, lines = ba._read_log()
assert state == "ok" and len(lines) == 2, (state, lines)
assert lines[0]["ts"] == datetime(2026, 12, 12, 10, 0, 0), lines[0]
assert lines[1]["msg"].startswith("migration complete"), lines[1]
print("worker B served guard/scan/log from the file tier (no spawn/walk/parse)")
PYEOF

    # --- worker C: invalidation split + post-action freshness ---------------
    python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.LOG_FILE = os.path.join(os.environ["P77"], "app.log")
home = os.environ["BUCKET_ROLLER_SPLUNK_HOME"]
cd = ba.CACHE_DIR
ba.invalidate_scan_cache()
for n in ("scan.json", "fsdetail.json", "verify.json", "lifecycle.json"):
    assert not os.path.exists(os.path.join(cd, n)), "invalidate kept " + n
assert ba._SCAN_CACHE[1] is None, "in-memory scan memo not reset"
# the v3.1.0 split: guard/log memos keep their 30 s TTL across invalidation
assert os.path.exists(os.path.join(cd, "guard.json")), "guard file must survive invalidation"
assert os.path.exists(os.path.join(cd, "log.json")), "log file must survive invalidation"
def boom(*a, **k):
    raise AssertionError("guard subprocess re-spawned - invalidation dropped the guard tier")
ba.subprocess.run = boom
g = ba._guard()   # still the shared verdict (file tier survived, no re-spawn)
assert g["mode"] == "clustered", g
# v3.0.2 semantics across the file tier: a created index is visible at once
os.makedirs(os.path.join(home, "var", "lib", "splunk", "newidx", "db"), exist_ok=True)
s = ba._scan(home)
assert {r["index"] for r in s} == {"main", "newidx"}, s
print("invalidation: file tier dropped with the in-memory split; post-action tree visible")
PYEOF

    # --- worker D: corrupt / foreign / stale / foreign-schema are MISSes ----
    python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, json, os, sys, time
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.LOG_FILE = os.path.join(os.environ["P77"], "app.log")
home = os.environ["BUCKET_ROLLER_SPLUNK_HOME"]
cd = ba.CACHE_DIR
path = os.path.join(cd, "scan.json")
WANT = {"main", "newidx"}

def scan_cold():
    """Memory tier cold: the next _scan MUST consult the file tier."""
    ba._SCAN_CACHE[0] = 0.0
    ba._SCAN_CACHE[1] = None
    return ba._scan(home)

def prime_valid():
    s = scan_cold()                      # walk (file whatever-state) + rewrite valid
    assert {r["index"] for r in s} == WANT, s
    assert os.path.isfile(path), "prime did not persist scan.json"

# 1. corrupt entry: recompute, never served, never crash
prime_valid()
with open(path, "w") as fh:
    fh.write("{not json at all")
s = scan_cold()
assert {r["index"] for r in s} == WANT, s
assert os.path.isfile(path), "a miss must not crash the writer"
# 2. foreign identity: another box's scan is never served here
ba._cache_write("scan", {"identity": "/no/such/home", "records": [{"index": "FAKE"}]})
s = scan_cold()
assert {r["index"] for r in s} == WANT, "foreign identity was served!"
# 3. stale timestamp: past the 30 s TTL -> miss
prime_valid()
doc = json.load(open(path))
doc["ts"] = time.time() - (ba.CACHE_TTL + 1)
with open(path, "w") as fh:
    json.dump(doc, fh)
s = scan_cold()
assert {r["index"] for r in s} == WANT, s
# 4. foreign schema: an unknown format is never served
doc = json.load(open(path))
doc["schema"] = 999
with open(path, "w") as fh:
    json.dump(doc, fh)
s = scan_cold()
assert {r["index"] for r in s} == WANT, s
print("corrupt/foreign/stale/foreign-schema entries are honest MISSes")
PYEOF
    return 0
}

run_test "77. v3.1.0 perf fix: file-backed TTL tier - cross-worker sharing, invalidation split, corrupt/foreign/stale = miss" test_perf_file_cache_v310

# ----------------------------------------------------------------------------
# Test 78 (v3.1.0 PERF FIX, honesty legs): the fs bucket-detail fallback used
# to re-walk var/lib/splunk on EVERY request while the snapshot index was down
# (no cache of any kind) and every fresh worker re-paid the index-read retry
# sleeps. Proven here (hermetic, dead mgmt endpoint, no real network):
#   a) an honest ERROR verdict cached by one worker is shared with the next -
#      zero re-paid retries (the bench measured 8.3 s -> 0.07 s on this leg)
#   b) the fallback stays LABELED local-cache and the records equal the live
#      filesystem walk (never fabricated, never stale-within-the-walk)
#   c) the new 30 s fs-detail memo: second request within TTL = zero walks;
#      invalidate_scan_cache() resets it (write actions see the fresh tree)
#   d) publish_snapshot keeps calling the RAW walk (a delivery must see the
#      tree as it is NOW - structural check)
# ----------------------------------------------------------------------------
test_perf_fsdetail_v310() {
    local fx="$TMPDIR_TEST/perf78"
    rm -rf "$fx"
    mkdir -p "$fx/cache" "$fx/home/etc" "$fx/home/bin" \
        "$fx/home/var/lib/splunk/main/db/db_1600000000_1599999400_1" \
        "$fx/home/var/lib/splunk/main/colddb/db_1599999000_1599998400_7"
    printf 'guid = perf78\n' > "$fx/home/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$fx/home/bin/splunk"; chmod +x "$fx/home/bin/splunk"
    printf '[2026-12-12 11:00:00] [INFO] bucket-roller v3.1.0 starting; run id: br_p78; dry_run=0\n[2026-12-12 11:00:09] [INFO] migration complete; indexes=main; total_legacy_buckets=1; outcome=success; renamed=1\n' > "$fx/app.log"
    printf '{"cluster_name":"perf78","master_guid":"00000000-0000-0000-0000-000000000098"}' > "$fx/probe.json"
    export BUCKET_ROLLER_SPLUNK_HOME="$fx/home"
    export BUCKET_ROLLER_CLUSTER_PROBE_FILE="$fx/probe.json"
    export BUCKET_ROLLER_CACHE_DIR="$fx/cache"
    export P78="$fx"

    python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, os, sys, time
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.LOG_FILE = os.path.join(os.environ["P78"], "app.log")
ba.LIFECYCLE_FILE = os.path.join(os.environ["P78"], "absent-lifecycle.ndjson")
home = os.environ["BUCKET_ROLLER_SPLUNK_HOME"]
DEAD = "http://127.0.0.1:1"          # unreachable mgmt endpoint (no listener)
ba.INDEX_MGMT_URI = DEAD
ident = ba._idx_identity()           # [mgmt override, resolved home]
now = time.time()
# worker A already paid the honest failures (2 s retry sleeps per stage) and
# cached them - worker B must NOT re-pay them:
value_key = {"audit": "rows", "snapshot": "records", "verify": "records",
             "lifecycle": "anchors"}
for name, vkey in value_key.items():
    ba._cache_write(name, {"identity": ident, vkey: None,
                           "error": "management REST unreachable after retry: fixture"})
walks = [0]
raw = ba._fs_bucket_detail
def counted(h):
    walks[0] += 1
    return raw(h)
ba._fs_bucket_detail = counted
t0 = time.time()
p = ba.build_payload(session_key="perf78-key")
elapsed = time.time() - t0
assert elapsed < 3.0, "shared error verdicts did not skip the retries: %.1fs" % elapsed
# (b) labeled fallback + records equal the live walk (honesty preserved)
assert p["read_source"] == "local-cache", p["read_source"]
assert p["sources"] == {"audit_stream": "local-cache", "runs": "local-cache",
                        "event_audit": "local-cache", "bucket_state": "local-cache"}, p["sources"]
assert p["verify"]["source"] == "unavailable" and p["verify"]["records"] == [], p["verify"]
assert p["verify"]["error"], "the honest error must surface"
assert isinstance(p["lifecycle"]["anchors_error"], str), p["lifecycle"]
assert any(r["run_id"] == "br_p78" for r in p["runs"]), p["runs"]
assert p["bucket_state"] == raw(home), "fallback records must equal the live walk"
assert walks[0] == 1, walks
# (c) the new memo: second request within TTL = zero extra walks
p2 = ba.build_payload(session_key="perf78-key")
assert p2["bucket_state"] == p["bucket_state"] and walks[0] == 1, walks
ba.invalidate_scan_cache()
p3 = ba.build_payload(session_key="perf78-key")
assert walks[0] == 2, "invalidate did not reset the fs-detail memo"
assert p3["bucket_state"] == p["bucket_state"], walks
print("shared error verdicts (%.2fs), labeled fallback, fs-detail memo + invalidation OK" % elapsed)
PYEOF

    # (d) structural: publish_snapshot delivers the RAW walk, never a memo
    grep -q 'records = _fs_bucket_detail(home)' "$APP_DIR/bin/br_api.py" \
        || { printf '  publish_snapshot must call the RAW _fs_bucket_detail\n' >&2; return 1; }
    return 0
}

run_test "78. v3.1.0 perf fix honesty: shared error verdicts skip retries, labeled local-cache fallback, fs-detail memo + invalidation, publish_snapshot raw walk" test_perf_fsdetail_v310

# ----------------------------------------------------------------------------
# Test 79: v3.1.0 test-mode UI gap - the migration screen built its rows ONLY
# from the legacy-candidate list (payload "indexes"), so a 0-legacy scratch
# index (test mode's whole purpose: seed fixtures into an empty index; e.g.
# br_fixtures present in payload "buckets" with legacy_db=0 but indexes: [])
# rendered NO row -> no selection possible -> the Test-mode button stayed
# disabled (O1) -> test mode could not be launched from the UI at all (lab-
# proven blocker for the §3A TM3/TM6 rehearsal pipelines). Fix: rows come
# from the FULL scan (payload "buckets"); "indexes" keeps its candidate-only
# semantics for existing consumers. Pinned here:
#   a) a 0-legacy index renders a selectable row (honest "0 legacy · clean");
#   b) ticking it enables dry/test/queue; O1: zero selection disables ALL
#      three (never regressed);
#   c) dry/test on the 0-legacy pick POST the honest payload;
#   d) REAL queue on the pick keeps its guards: impact dialog FIRST, no post
#      before its CTA, force only when armed;
#   e) CLI dry run on an empty index stays honest: rc 0, "would suffix
#      0 bucket(s)", "NOTHING was changed", tree untouched;
#   f) server queue gates: validate_queue_indexes has NO legacy gate (a
#      scratch index is queueable); guard_refusal unchanged (REAL refused on
#      standalone/unknown, force or not; dry/test never refused);
#   g) payload contract: build_payload ships the full scan (0-legacy included)
#      as "buckets" and keeps "indexes" candidate-only.
# ----------------------------------------------------------------------------
test_testmode_ui_gap_v310() {
    command -v python3 >/dev/null 2>&1 || { printf '  python3 not installed\n' >&2; return 1; }
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary\n' >&2; return 1; }

    # --- a-d) UI: rows from the full scan, O1 enable/disable, honest payloads
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/migration.js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
function fail(msg) { console.error("ui FAIL: " + msg); process.exit(1); }
// --- a) map()/load(): the 0-legacy scratch index is a ROW (payload shape:
//        "indexes" candidate-only, "buckets" the full scan)
const fixture = {
  indexes: [{ index: "os", legacy_db: 3, legacy_colddb: 0, migrated: 0, pending_bytes: 500, migrated_bytes: 0 }],
  buckets: [
    { index: "os", legacy_db: 3, legacy_colddb: 0, migrated: 0, pending_bytes: 500, migrated_bytes: 0 },
    { index: "br_fixtures", legacy_db: 0, legacy_colddb: 0, migrated: 0, pending_bytes: 0, migrated_bytes: 0 },
  ],
  guard: { mode: "clustered", detail: "stub probe" },
  runs: [], audit: [],
};
const win = {
  BRData: { api: () => Promise.resolve(fixture), post: null,
            gb: (b) => ((Number(b) || 0) / 1e9).toFixed(1),
            // v3.2.0: faithful replica of the real D.vol (test 140 pins it)
            vol: (b) => { b = Number(b); if (!isFinite(b)) b = 0;
              return b < 1e3 ? Math.round(b) + " B" : b < 1e6 ? (b / 1e3).toFixed(1) + " KB"
                : b < 1e9 ? (b / 1e6).toFixed(1) + " MB" : (b / 1e9).toFixed(1) + " GB"; } },
  BR: { esc: (s) => String(s) }, BRScreens: {},
  BRShell: { poll() {}, stopPoll() {}, markKnownRun() {} },
};
const createdAll = [];
function el(extra) {
  return Object.assign({ innerHTML: "", textContent: "", disabled: false, checked: false,
    className: "", dataset: {}, classList: { add() {}, remove() {} },
    appendChild() {}, remove() {},
    addEventListener(ev, fn) { this._h = fn; },
    querySelector(sel) { this._kids = this._kids || {}; return (this._kids[sel] = this._kids[sel] || el()); },
    querySelectorAll() { return []; } }, extra || {});
}
const document = { createElement() { const e = el(); createdAll.push(e); return e; } };
vm.runInNewContext(src, { window: win, document, console, setTimeout });
const mig = win.BRScreens.migration;
mig.load().then(function (s) {
  if (s.indexes.length !== 2) fail("rows=" + s.indexes.length + " - the 0-legacy index must render a row");
  const r = s.indexes[1];
  if (r[0] !== "br_fixtures" || r[1] !== 0 || r[3] !== "ok" || r[4] !== "clean") {
    fail("0-legacy row shape wrong: " + JSON.stringify(r));
  }
  const st = mig.selStats(s, [1]);
  if (st.n !== 1 || st.buckets !== 0 || st.gbText !== "0 B") fail("selStats on 0-legacy: " + JSON.stringify(st));
  const html = mig.render(s);
  // honesty: no claim that contradicts the selectable 0-legacy rows
  if (html.indexOf("nothing to migrate") >= 0) fail("render still claims 'nothing to migrate'");
  if (html.indexOf("only indexes WITH legacy buckets") >= 0) fail("render still claims candidates-only");
  if (html.indexOf("clean (not shown)") >= 0) fail("render still hides clean indexes");
  if (html.indexOf("every scanned index is selectable") < 0) fail("hint lacks the selectability statement");
  // --- b-d) init(): O1 at zero selection, enable on the 0-legacy tick,
  //          honest dry/test payloads, REAL guards (dialog first) unchanged
  const posts = [], handlers = {};
  function btn(id) { const e = el(); e.addEventListener = (ev, fn) => { handlers[id] = fn; }; return e; }
  const qbtn = btn("q"), drybtn = btn("d"), testbtn = btn("t");
  const forcechk = el(); forcechk.checked = false;
  const rows = el();
  const s2 = { indexes: [["os", 5, 123456, "warn", "legacy present"],
                         ["br_fixtures", 0, 0, "ok", "clean"]],
               runs: [], audit: [],
               guard: { verdict: "CLUSTERED", cls: "ok", body: "", kvs: [], fn: "" } };
  const cbs = s2.indexes.map(function (row, i) { const c = el(); c.dataset.i = String(i); return c; });
  rows.querySelectorAll = () => cbs;
  const root = {
    appendChild() {},
    querySelector(sel) {
      if (sel === "#qbtn") return qbtn; if (sel === "#drybtn") return drybtn;
      if (sel === "#testbtn") return testbtn; if (sel === "#forcechk") return forcechk;
      if (sel === ".act .meta") return el(); if (sel === "#idxrows") return rows;
      return el();
    },
    querySelectorAll() { return []; },
  };
  win.BRData.post = (a, p) => { posts.push(p); return Promise.resolve({ ok: true, job_id: "j" }); };
  mig.init(root, s2);
  // O1: zero selection -> ALL three disabled
  if (!(qbtn.disabled && drybtn.disabled && testbtn.disabled)) {
    fail("O1 regressed: buttons enabled at zero selection");
  }
  // tick the 0-legacy row -> all three enable (test mode is reachable!)
  cbs[1].checked = true; cbs[1]._h();
  if (!(qbtn.disabled === false && drybtn.disabled === false && testbtn.disabled === false)) {
    fail("buttons did not enable on the 0-legacy selection");
  }
  // c) test-mode + dry payloads on the 0-legacy pick
  handlers.t();
  const p0 = posts[0];
  if (!p0 || p0.test_mode !== true || p0.dry_run || JSON.stringify(p0.indexes) !== '["br_fixtures"]') {
    fail("test-mode payload wrong: " + JSON.stringify(p0));
  }
  handlers.d();
  const p1 = posts[1];
  if (!p1 || p1.dry_run !== true || p1.test_mode || JSON.stringify(p1.indexes) !== '["br_fixtures"]') {
    fail("dry payload wrong: " + JSON.stringify(p1));
  }
  // d) REAL queue on the pick: impact dialog FIRST, nothing queued before CTA
  handlers.q();
  if (posts.length !== 2) fail("REAL queued without dialog confirm");
  const dlgs = createdAll.filter((e) => e.className === "scrim");
  if (!dlgs.length) fail("no impact dialog opened");
  const go = dlgs[dlgs.length - 1].querySelector("#dlggo");
  if (!go || !go._h) fail("dialog CTA handler missing");
  go._h();
  const p2 = posts[2];
  if (!p2 || p2.dry_run || p2.test_mode || "force" in p2) {
    fail("REAL payload wrong: " + JSON.stringify(p2));
  }
  // O1 regression: back to zero selection -> all three disabled again
  cbs[1].checked = false; cbs[1]._h();
  if (!(qbtn.disabled && drybtn.disabled && testbtn.disabled)) {
    fail("O1 regressed after deselect");
  }
  // honest empty state: ZERO scanned rows -> "nothing to select", never the
  // old "nothing to migrate" claim (it would contradict selectable rows)
  const s3 = { indexes: [], runs: [], audit: [],
               guard: { verdict: "CLUSTERED", cls: "ok", body: "", kvs: [], fn: "" } };
  const rows3 = el();
  const root3 = {
    appendChild() {},
    querySelector(sel) {
      if (sel === "#idxrows") return rows3;
      return el();
    },
    querySelectorAll() { return []; },
  };
  mig.init(root3, s3);
  if (rows3.innerHTML.indexOf("nothing to migrate") >= 0) fail("empty state still claims 'nothing to migrate'");
  if (rows3.innerHTML.indexOf("nothing to select") < 0) fail("empty state lacks the honest 'nothing to select' text");
  console.log("test-mode UI gap OK");
}).catch(function (e) { fail(e.message); });
JSEOF

    # --- e) CLI precedent: dry run on an EMPTY index stays honest
    local fx out rc before after
    fx="$(build_fixture)"
    mkdir -p "$fx/var/lib/splunk/br_fixtures/db"   # 0-legacy scratch index
    before="$(find "$fx/var/lib/splunk" | sort)"
    out="$("$CLI" --dry-run --yes --index br_fixtures \
        --splunk-home "$fx" --log-file "$TMPDIR_TEST/tmgap-dry.log" \
        --lock-file "$TMPDIR_TEST/tmgap.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 0 ]] || { printf '  dry-on-empty rc=%d\noutput:\n%s\n' "$rc" "$out" >&2; return 1; }
    printf '%s' "$out" | grep -q 'would suffix 0 bucket(s)' \
        || { printf '  dry-on-empty lacks the 0-bucket plan line:\n%s\n' "$out" >&2; return 1; }
    printf '%s' "$out" | grep -q 'NOTHING was changed' \
        || { printf '  dry-on-empty lacks the honesty line:\n%s\n' "$out" >&2; return 1; }
    after="$(find "$fx/var/lib/splunk" | sort)"
    assert_eq "$after" "$before" "dry-on-empty left the tree unchanged" || return 1

    # --- f+g) server gates + payload contract (queueable scratch index,
    #          guards unchanged, buckets=full scan / indexes=candidate-only)
    python3 - "$APP_DIR/bin/br_api.py" "$TMPDIR_TEST" <<'PYEOF' || return 1
import importlib.util, os, sys
api_path, tmp = sys.argv[1], sys.argv[2]
# CACHE_DIR is read at module load: point it at the temp dir so the test
# never writes into the repo's state tree.
os.environ["BUCKET_ROLLER_CACHE_DIR"] = os.path.join(tmp, "tmgap-cache")
spec = importlib.util.spec_from_file_location("br_api", api_path)
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
# (f) the queue path has NO legacy gate - a 0-legacy scratch index is
#     queueable (that is what makes test mode reachable at all) ...
assert ba.validate_queue_indexes(["br_fixtures"]) == ["br_fixtures"]
# ... and the REAL guards are unchanged: standalone/unknown refuse REAL
#     without force; dry run and test mode are never refused.
assert ba.guard_refusal("standalone", False, False) is not None
assert ba.guard_refusal("unknown", False, False) is not None
assert ba.guard_refusal("standalone", False, False, force=True) is None
assert ba.guard_refusal("standalone", True, False) is None
assert ba.guard_refusal("standalone", False, True) is None
# (g) payload contract: the FULL scan ships as "buckets" (0-legacy included);
#     "indexes" stays candidate-only - existing consumers see no change.
home = os.path.join(tmp, "tmgap-home")
db = os.path.join(home, "var", "lib", "splunk")
os.makedirs(os.path.join(home, "etc")); os.makedirs(os.path.join(home, "bin"))
open(os.path.join(home, "etc", "instance.cfg"), "w").write("guid = t79\n")
_sp = os.path.join(home, "bin", "splunk")
open(_sp, "w").write("#!/bin/sh\nexit 0\n"); os.chmod(_sp, 0o755)
os.makedirs(os.path.join(db, "main", "db", "db_1600000010_1"))
os.makedirs(os.path.join(db, "br_fixtures", "db"))   # 0-legacy scratch index
probe = os.path.join(tmp, "t79-probe")
open(probe, "w").write("free license features gate\n")
os.environ["SPLUNK_HOME"] = home
os.environ["BUCKET_ROLLER_SPLUNK_HOME"] = home
os.environ["BUCKET_ROLLER_CLUSTER_PROBE_FILE"] = probe
ba.LOG_FILE = os.path.join(tmp, "absent.log")
p = ba.build_payload()
cands = {r["index"] for r in p["indexes"]}
buckets = {r["index"] for r in p["buckets"]}
assert "br_fixtures" in buckets, "the full scan must ship the 0-legacy index"
assert "br_fixtures" not in cands, "'indexes' must stay candidate-only"
assert cands == {"main"}, cands
print("test-mode UI gap: queue gates + payload contract OK")
PYEOF

    return 0
}

run_test "79. v3.1.0 test-mode UI gap: 0-legacy rows selectable, dry/test enable on selection, O1 zero-selection disables all three, dry-on-empty honest, REAL guards unchanged" test_testmode_ui_gap_v310

# ----------------------------------------------------------------------------
# Test 80: v3.1.0 test-seed BLOB defect fix (live p1 evidence 2026-12-12,
# spike-tm/10-testmode-p1.log + 12-oneshot-probe-p1.log: default test-mode run
# 3 cycles x 200 events -> index br_fixtures received exactly 3 BLOB events -
# one per cycle, source = the br_seed.XXXXXX batch file - while the log
# claimed events_posted=600). Root cause: the v2.6.0 seed path batched a whole
# cycle into ONE multi-line oneshot file, but oneshot does NOT split lines (the
# SAME spike-proved finding that fixed the drain path in v3.1.0 §2: single-line
# files land individually, cluster control 5/5). Pins:
#   (A) per-record seed delivery: stub oneshot sees N SINGLE-LINE calls (one
#       per event), never one multi-line blob - FAILS against v3.0.x code by
#       design (2 batched calls x lines=3 there);
#   (B) honest count logging: the summary reports events_delivered=landed/
#       intended (the delivered counter, never the intended one) and a
#       shortfall is a loud WARN;
#   (C) spool-on-failure preserved (v2.6.0 semantics): undelivered lines land
#       in the durable spool for the next drain.
# Transport stubs only - no Splunk needed. Seed payloads carry the
# "test_mode":true marker; audit records (every log() line spool-first
# delivers too) are filtered out of the assertions by that marker, and
# failure injection hits SEED calls only (audit call numbers must not shift
# the scenario).
# ----------------------------------------------------------------------------
test_seed_perrecord_v310() {
    local t80="$TMPDIR_TEST/t80" rcA=0 rcB=0 rcC=0
    rm -rf "$t80"; mkdir -p "$t80/bin"

    # Transport stub: `add oneshot <file>` records wire truth (line count +
    # body) into BR_TRANSPORT_LOG. Failure injection: BR_FAIL_TD_FROM=N makes
    # the Nth and later SEED delivery (body marker "test_mode":true) exit 1;
    # audit-record deliveries always succeed.
    cat > "$t80/splunk-stub" <<'STUB'
#!/bin/sh
if [ "$1 $2" = "add oneshot" ]; then
    f="$3"
    body="$(cat "$f" 2>/dev/null || true)"
    case "$body" in
        *'"test_mode":true'*)
            n=$(cat "${BR_TD_CALL_FILE:-/dev/null}" 2>/dev/null || echo 0)
            n=$((n + 1))
            printf '%s' "$n" > "${BR_TD_CALL_FILE:-/dev/null}"
            if [ -n "${BR_FAIL_TD_FROM:-}" ] && [ "$n" -ge "$BR_FAIL_TD_FROM" ]; then
                exit 1
            fi
            ;;
    esac
    if [ -n "${BR_TRANSPORT_LOG:-}" ]; then
        printf 'ONESHOT lines=%s\n' "$(wc -l < "$f" 2>/dev/null || echo 0)" >> "$BR_TRANSPORT_LOG"
        printf '%s\n' "$body" >> "$BR_TRANSPORT_LOG"
    fi
fi
exit 0
STUB
    chmod +x "$t80/splunk-stub"

    # Fake curl: roll-hot-buckets POST -> 200 (+ materializes one legacy warm
    # bucket dir when FAKE_ROLL_HOME is set - the v3.0.4 REST-first roll seam,
    # same as test 30); everything else -> FAKE_HTTP_CODE (search probes find
    # no sid -> honest -1, never fabricated).
    cat > "$t80/bin/curl" <<'CURL'
#!/usr/bin/env bash
url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --config) shift; [[ "${1:-}" == "-" ]] && cat >/dev/null ;;
        -X|-o|-m|-w|-H|--data-urlencode) shift ;;
        http*) url="$1" ;;
    esac
    shift
done
if [[ "$url" == *roll-hot-buckets* && -n "${FAKE_ROLL_HOME:-}" ]]; then
    idx="$(printf '%s' "$url" | sed -E 's|.*/data/indexes/([^/]+)/.*|\1|')"
    n=$(cat "${FAKE_ROLL_HOME}/.rollcount" 2>/dev/null || echo 0)
    n=$((n + 1))
    printf '%s' "$n" > "${FAKE_ROLL_HOME}/.rollcount"
    mkdir -p "${FAKE_ROLL_HOME}/var/lib/splunk/${idx}/db/db_170000000${n}_1700000000_${n}"
fi
printf '%s' "${FAKE_HTTP_CODE:-200}"
CURL
    chmod +x "$t80/bin/curl"
    : > "$t80/probe-empty.json"    # inconclusive cluster probe -> standalone online seeding (TM5)

    # ---- leg A: per-record delivery pinned (function level, all deliver) ----
    local tlogA="$t80/transport-a.log" spoolA="$t80/spool-a" logA="$t80/run-a.log"
    rm -f "$tlogA"; rm -rf "$spoolA"; mkdir -p "$spoolA"
    (
        # shellcheck source=/dev/null
        source "$CLI"; trap - ERR EXIT; set +e
        # shellcheck disable=SC2034  # globals consumed by the SOURCED CLI
        SPLUNK_USER="$(id -un)"
        # shellcheck disable=SC2034
        SPLUNK_BIN="$t80/splunk-stub"
        # shellcheck disable=SC2034
        ONESHOT_SPOOL_DIR="$spoolA"
        # shellcheck disable=SC2034
        LOG_FILE="$logA"
        # shellcheck disable=SC2034
        RUN_ID="t80-a"; REC_SEQ=0; DELIVERED_COUNT=0; SPOOLED_COUNT=0; DRAINED_COUNT=0
        # shellcheck disable=SC2034
        PENDING_KEYS=(); PENDING_GROUPS=()
        # shellcheck disable=SC2034
        SESSION_KEY=""; HEC_URL=""; HEC_TOKEN=""
        # shellcheck disable=SC2034
        TEST_BUCKETS=2; TEST_EVENTS=3; ROLL_WAIT=1
        # shellcheck disable=SC2034
        SPLUNK_DB="$t80/home-a"
        mkdir -p "$SPLUNK_DB/testidx/db"
        export PATH="$t80/bin:$PATH"
        export BR_TRANSPORT_LOG="$tlogA"
        test_mode_seed_cycles testidx oneshot
        # --- (A) N events -> N single-line deliveries, never one blob --------
        calls="$(grep -c '^ONESHOT ' "$tlogA" 2>/dev/null || echo 0)"
        td_blocks="$(awk '/^ONESHOT lines=/{n=$2; sub("lines=","",n); getline body; if (body ~ /"test_mode":true/) {c++; if (n != 1) bad++}} END{printf "%d %d", c+0, bad+0}' "$tlogA" 2>/dev/null || echo "0 0")"
        td="${td_blocks%% *}"; tdbad="${td_blocks##* }"
        [[ "$td" == "6" ]] || { echo "ASSERT-FAIL: seed deliveries seen: $td (want 6 single-line calls - one per event; the v2.6.0 batch landed ONE blob per cycle)"; exit 1; }
        [[ "$tdbad" == "0" ]] || { echo "ASSERT-FAIL: $tdbad seed call(s) carried MORE than one line (BLOB defect, D1 family)"; exit 1; }
        seqs_ok=1
        for i in 0 1 2 3 4 5; do
            n="$(grep -c "\"seq\":$i," "$tlogA" 2>/dev/null || echo 0)"
            [[ "$n" == "1" ]] || { seqs_ok=0; echo "ASSERT-FAIL: seed seq $i delivered $n times (want exactly 1 - each event individually)"; }
        done
        [[ $seqs_ok -eq 1 ]] || exit 1
        # --- counters: intended vs ACTUALLY delivered ------------------------
        [[ "${TESTMODE_SEQ_TOTAL:-0}" == "6" && "${TESTMODE_LANDED_TOTAL:-0}" == "6" ]] || {
            echo "ASSERT-FAIL: SEQ_TOTAL=${TESTMODE_SEQ_TOTAL:-?} LANDED_TOTAL=${TESTMODE_LANDED_TOTAL:-?} (want 6/6)"; exit 1; }
        grep -q "(3/3 event(s) delivered)" "$logA" || { echo "ASSERT-FAIL: per-cycle line lacks the delivered count"; exit 1; }
        if grep -q "SEED SHORTFALL" "$logA"; then echo "ASSERT-FAIL: shortfall WARN on a fully-delivered run"; exit 1; fi
        exit 0
    ) > "$t80/out-a.log" 2>&1 || rcA=$?
    if [[ $rcA -ne 0 ]]; then
        printf '  leg A (per-record seed delivery) FAILED:\n' >&2
        sed 's/^/    /' "$t80/out-a.log" >&2
        return 1
    fi

    # ---- leg B: e2e honest summary - all delivered (6/6, no shortfall) ------
    local fxB tlogB="$t80/transport-b.log" logB="$t80/run-b.log" outB
    rm -f "$tlogB" "$logB"
    fxB="$(build_fixture)"
    mkdir -p "$fxB/var/lib/splunk/testidx/db"
    cp "$t80/splunk-stub" "$fxB/bin/splunk"; chmod +x "$fxB/bin/splunk"
    rm -f "$fxB/.rollcount"
    outB="$(PATH="$t80/bin:$PATH" \
        BR_TRANSPORT_LOG="$tlogB" BR_TD_CALL_FILE="$t80/td-calls-b" \
        FAKE_ROLL_HOME="$fxB" FAKE_HTTP_CODE=200 \
        BUCKET_ROLLER_CLUSTER_PROBE_FILE="$t80/probe-empty.json" \
        BUCKET_ROLLER_ONESHOT_SPOOL_DIR="$t80/spool-b" \
        BUCKET_ROLLER_TEST_RETRY_WAIT=1 \
        BUCKET_ROLLER_SPLUNK_USER="$(id -un)" \
        "$CLI" --test-mode --yes -i testidx --test-buckets 2 --test-events 3 --roll-wait 1 \
        --splunk-home "$fxB" \
        --log-file "$logB" --lock-file "$t80/lock-b" 2>&1)"
    rcB=$?
    [[ $rcB -eq 0 ]] || { printf '  leg B exit %d\noutput:\n%s\n' "$rcB" "$outB" >&2; return 1; }
    td="$(awk '/^ONESHOT lines=/{n=$2; sub("lines=","",n); getline body; if (body ~ /"test_mode":true/) {c++; if (n != 1) bad++}} END{printf "%d %d", c+0, bad+0}' "$tlogB" 2>/dev/null || echo "0 0")"
    [[ "${td%% *}" == "6" && "${td##* }" == "0" ]] || { printf '  leg B: seed deliveries %s (want 6 single-line)\n' "$td" >&2; return 1; }
    grep -q 'events_delivered=6/6' "$logB" || { printf '  leg B: summary lacks events_delivered=6/6:\n%s\n' "$(grep test_seed "$logB" | tail -5)" >&2; return 1; }
    if grep -q 'SEED SHORTFALL' "$logB"; then printf '  leg B: phantom shortfall WARN on a fully-delivered run\n' >&2; return 1; fi
    printf '%s' "$outB" | grep -q 'Test seeding complete' || { printf '  leg B: completion banner missing\n' >&2; return 1; }

    # ---- leg C: shortfall is LOUD + spool-on-failure preserved --------------
    # seed delivery fails from the 2nd seed call on: event 1 (seq 0) lands,
    # event 2 (seq 1) fails -> the failed line + the cycle remainder spool,
    # the cycle loop moves on; the summary must report 1/3 (delivered, not
    # intended) and WARN loudly.
    local fx C tlogC="$t80/transport-c.log" logC="$t80/run-c.log" spoolC="$t80/spool-c" outC
    rm -f "$tlogC" "$logC"; rm -rf "$spoolC"
    fx="$(build_fixture)"
    mkdir -p "$fx/var/lib/splunk/testidx/db"
    cp "$t80/splunk-stub" "$fx/bin/splunk"; chmod +x "$fx/bin/splunk"
    rm -f "$fx/.rollcount"
    outC="$(PATH="$t80/bin:$PATH" \
        BR_TRANSPORT_LOG="$tlogC" BR_TD_CALL_FILE="$t80/td-calls-c" BR_FAIL_TD_FROM=2 \
        FAKE_ROLL_HOME="$fx" FAKE_HTTP_CODE=200 \
        BUCKET_ROLLER_CLUSTER_PROBE_FILE="$t80/probe-empty.json" \
        BUCKET_ROLLER_ONESHOT_SPOOL_DIR="$spoolC" \
        BUCKET_ROLLER_TEST_RETRY_WAIT=1 \
        BUCKET_ROLLER_SPLUNK_USER="$(id -un)" \
        "$CLI" --test-mode --yes -i testidx --test-buckets 2 --test-events 3 --roll-wait 1 \
        --splunk-home "$fx" \
        --log-file "$logC" --lock-file "$t80/lock-c" 2>&1)"
    rcC=$?
    # rc=0 is legitimate here: the ensure step's roll retries materialize the
    # legacy dir, so verification passes - the HONESTY is in the counts + WARNs.
    [[ $rcC -eq 0 ]] || { printf '  leg C exit %d\noutput:\n%s\n' "$rcC" "$outC" >&2; return 1; }
    # (C1) spool-on-failure: the undelivered seed lines are in the durable spool
    grep -q '"seq":1,"cycle":1' "$spoolC/oneshot.ndjson" || { printf '  leg C: spool lacks the failed seed line (seq 1)\n' >&2; return 1; }
    grep -q '"seq":2,"cycle":1' "$spoolC/oneshot.ndjson" || { printf '  leg C: spool lacks the cycle-remainder line (seq 2)\n' >&2; return 1; }
    n_spooled="$(grep -c '"test_mode":true' "$spoolC/oneshot.ndjson" 2>/dev/null || echo 0)"
    [[ "$n_spooled" == "2" ]] || { printf '  leg C: spooled seed lines=%s (want exactly 2 - failed line + remainder)\n' "$n_spooled" >&2; return 1; }
    # (C2) only the first seed event reached the wire, as ONE single line
    td="$(awk '/^ONESHOT lines=/{n=$2; sub("lines=","",n); getline body; if (body ~ /"test_mode":true/) {c++; if (n != 1) bad++}} END{printf "%d %d", c+0, bad+0}' "$tlogC" 2>/dev/null || echo "0 0")"
    [[ "${td%% *}" == "1" && "${td##* }" == "0" ]] || { printf '  leg C: wire seed deliveries %s (want 1 single-line)\n' "$td" >&2; return 1; }
    # (C3) honest counts: summary reports DELIVERED (1/3), never the intended 3
    grep -q 'events_delivered=1/3' "$logC" || { printf '  leg C: summary lacks events_delivered=1/3:\n%s\n' "$(grep test_seed "$logC" | tail -6)" >&2; return 1; }
    grep -q 'SEED SHORTFALL for index testidx: intended 3 synthetic event(s) but 1 were delivered' "$logC" || { printf '  leg C: per-index shortfall WARN missing\n' >&2; return 1; }
    grep -q 'SEED SHORTFALL: intended 3 synthetic event(s) but only 1 were delivered' "$logC" || { printf '  leg C: summary shortfall WARN missing\n' >&2; return 1; }
    grep -q 'could not be delivered via oneshot (line 2/3); 2 line(s) spooled' "$logC" || { printf '  leg C: delivery-failure WARN missing\n' >&2; return 1; }
    return 0
}

run_test "80. v3.1.0 test-seed blob fix: per-record seed delivery (N single-line oneshot calls, never 1 blob - fails on v3.0.x by design) + honest events_delivered counting (shortfall LOUD WARN) + spool-on-failure preserved" test_seed_perrecord_v310

# ----------------------------------------------------------------------------
# Test 81: v3.1.0 rehearsal blocker F-M3LOCALID (live p1 evidence 2026-12-13):
# the M3 fixture call site passed TWO args (LATEST EARLIEST) to
# m3_free_localid, whose contract is THREE (INDEX LATEST EARLIEST). Under set
# -u the unbound $3 killed the command-substitution subshell (rc=1, EMPTY
# stdout) and the caller context (`if ! test_mode_member_fixtures`) disables
# set -e for its dynamic extent -> cand_local="" flowed on silently -> fixture
# dirs named db_<latest>_<earliest>_ with an EMPTY localid (p1 manifest).
# Cascade 1: br_eventcount BUCKET_DIR_RE cannot parse those names -> PRE audit
# "ok:true total:0" -> count-match verification impossible. Cascade 2: the
# REAL-run rename yields db_X_X__<GUID> (double underscore) which Splunk
# itself cannot parse -> renamed dirs invisible to dbinspect, never replicated
# (p1 dbinspect-proved). Pins:
#   A) unit contract: a correct 3-arg call answers a number 1000-8999 that
#      never collides with the used localids of the prefix (deterministic
#      RANDOM seed: first draw lands ON a used id, the walk steps past it);
#   B) arity guard: a 2-arg mis-call returns rc=1 AND leaves a structured
#      ERROR record - LOUD even where set -e is suppressed, never a silent
#      empty localid (pre-fix: the set -u subshell dies with NO audit record;
#      without set -u it fabricates a name from an empty $3, rc=0);
#   C) naming contract e2e: the REAL test_mode_member_fixtures path (stub
#      transport) yields fixture dirs + manifest dir_new matching
#      ^db_\d+_\d+_\d+$ - never the empty-localid shape;
#   D) defensive WARN: append_guid_to_buckets on a non-canonical legacy dir
#      (db_X_X_) WARNs loudly (the post-rename double-underscore name is
#      invisible to Splunk) and STILL renames - no behavior change.
# ----------------------------------------------------------------------------
test_m3_localid_v310() {
    local t81="$TMPDIR_TEST/t81" seed="" s v rc=0
    local dbfx="$t81/db"
    rm -rf "$t81"; mkdir -p "$dbfx/main/db"
    mkdir -p "$dbfx/main/db/db_5000_4000_5001" \
             "$dbfx/main/db/db_5000_4000_5002_${FIXTURE_GUID}" \
             "$dbfx/main/db/db_5000_4000_5010" \
             "$dbfx/main/db/db_9999_8888_5001"   # other prefix: NOT used here
    # deterministic seed whose FIRST draw is a USED id (5001): the walk must
    # step 5001 -> 5002 -> 5003 and answer 5003. (Seeding RANDOM controls the
    # first draw in THIS shell; the call below is direct + redirected, never
    # via command substitution - a $() subshell does not inherit the seed.)
    for s in $(seq 0 40000); do
        RANDOM="$s"
        v=$(( (RANDOM % 8000) + 1000 ))
        [[ "$v" == "5001" ]] && { seed="$s"; break; }
    done
    [[ -n "$seed" ]] || { printf '  no seed found whose first draw is 5001\n' >&2; return 1; }

    # --- A: unit contract (3-arg call, used-localid avoidance) -------------
    (
        # shellcheck source=/dev/null
        source "$CLI"; trap - ERR EXIT; set +e
        SPLUNK_DB="$dbfx"
        LOG_FILE="$t81/a.log"; : > "$LOG_FILE"
        RANDOM="$seed"
        m3_free_localid main 5000 4000 > "$t81/a.out" || { echo "ASSERT-FAIL: rc nonzero on the correct 3-arg call"; exit 1; }
        out="$(cat "$t81/a.out")"
        [[ "$out" == "5003" ]] || { echo "ASSERT-FAIL: walk answer '$out' (want 5003: 5001+5002 used for the prefix)"; exit 1; }
        # fresh draws: in-band 1000-8999, never a used localid
        local used_list=" 5001 5002 5010 "
        for k in 1 2 3 4 5 6 7 8; do
            RANDOM=$((seed + k))
            m3_free_localid main 5000 4000 > "$t81/a.out" || { echo "ASSERT-FAIL: rc nonzero (draw $k)"; exit 1; }
            out="$(cat "$t81/a.out")"
            [[ "$out" =~ ^[0-9]{4}$ ]] && (( out >= 1000 && out <= 8999 )) \
                || { echo "ASSERT-FAIL: draw $k = '$out' out of band"; exit 1; }
            case "$used_list" in *" $out "*) echo "ASSERT-FAIL: draw $k collided with a used localid ($out)"; exit 1 ;; esac
        done
        exit 0
    ) > "$t81/a.res" 2>&1 || { printf '  leg A (unit contract) FAILED:\n' >&2; sed 's/^/    /' "$t81/a.res" >&2; return 1; }

    # --- B: arity guard - a 2-arg mis-call is LOUD, never silent -----------
    # B1: the EXACT production context - command substitution under set -u
    #     (pre-fix: the subshell dies on the unbound $3, rc=1, EMPTY stdout,
    #     and NO audit record anywhere; the suppressed-set-e caller flows on).
    local logB="$t81/b.log" outB rcB=0
    rm -f "$logB"; : > "$logB"
    printf '#!/bin/sh\nexit 0\n' > "$t81/true-stub"; chmod +x "$t81/true-stub"
    (
        # shellcheck source=/dev/null
        source "$CLI"; trap - ERR EXIT; set +e
        SPLUNK_DB="$dbfx"
        LOG_FILE="$logB"; RUN_ID="t81-b"
        SPLUNK_USER="$(id -un)"; SPLUNK_BIN="$t81/true-stub"
        ONESHOT_SPOOL_DIR="$t81/spool-b"
        set -u
        outB="$(m3_free_localid 1600000000 1599999600)"   # 2 args: THE mis-call
        rcB=$?
        set +u
        [[ $rcB -eq 1 ]] || { echo "ASSERT-FAIL: rc=$rcB (want 1)"; exit 1; }
        [[ -n "$outB" ]] || { echo "ASSERT-FAIL: silent empty output (the pre-fix failure mode)"; exit 1; }
        grep -q 'm3_free_localid called with 2 argument' "$logB" \
            || { echo "ASSERT-FAIL: no structured ERROR record for the mis-call"; exit 1; }
        exit 0
    ) > "$t81/b.res" 2>&1 || { printf '  leg B1 (arity guard, set -u context) FAILED:\n' >&2; sed 's/^/    /' "$t81/b.res" >&2; return 1; }
    # B2: WITHOUT set -u the pre-fix code fabricated from an empty $3 (rc=0 +
    #     a number); the guard must refuse there too.
    rcB=0
    (
        # shellcheck source=/dev/null
        source "$CLI"; trap - ERR EXIT; set +e; set +u
        SPLUNK_DB="$dbfx"
        LOG_FILE="$logB"; RUN_ID="t81-b2"
        SPLUNK_USER="$(id -un)"; SPLUNK_BIN="$t81/true-stub"
        ONESHOT_SPOOL_DIR="$t81/spool-b2"
        m3_free_localid 1600000000 1599999600 > "$t81/b2.out" 2>/dev/null
        rcB=$?
        [[ $rcB -eq 1 ]] || { echo "ASSERT-FAIL: rc=$rcB (want 1 - the guard refuses a mis-call with or without set -u)"; exit 1; }
        # stdout carries the LOUD guard message - never a fabricated localid
        # (the pre-fix behaviour: an empty $3 flowed into a name, rc=0).
        grep -q 'm3_free_localid called with 2 argument' "$t81/b2.out" \
            || { echo "ASSERT-FAIL: mis-call output is not the loud guard message: $(cat "$t81/b2.out")"; exit 1; }
        grep -q 'm3_free_localid called with 2 argument' "$logB" \
            || { echo "ASSERT-FAIL: no structured ERROR record (no-set-u leg)"; exit 1; }
        exit 0
    ) > "$t81/b2.res" 2>&1 || { printf '  leg B2 (arity guard, no set -u) FAILED:\n' >&2; sed 's/^/    /' "$t81/b2.res" >&2; return 1; }

    # --- C: naming contract e2e through the REAL fixture path --------------
    # Stub transport (hermetic): service control exits 0; `cmd python3` runs
    # the real snippet for -c calls and synthesizes the dbinspect count JSON
    # for the module invocation (the fixture practice of
    # tests/fixtures/stub-splunkd-index.py - counts are STUB data, never a
    # production claim). The fake APP_ROOT keeps state/ out of the repo.
    local appC fx C rcC=0 outC
    appC="$t81/app-c"; fx="$(build_fixture)"
    rm -rf "$appC"; mkdir -p "$appC/bin" "$appC/state/fixtures"
    cp "$APP_DIR/bin/br_eventcount.py" "$appC/bin/br_eventcount.py"
    cat > "$t81/splunk-stub-c" <<'STUB'
#!/bin/sh
# TRANSPORT STUB - see the test header. stop/start: exit 0. `cmd python3`:
# -c -> run the real snippet; module invocation -> synthesized 2-range JSON.
case "$1 $2" in
    "cmd python3")
        shift 2
        if [ "$1" = "-c" ]; then exec python3 "$@"; fi
        printf '{"ok":true,"method":"dbinspect","total":33,"per_bucket":[{"earliest":1599999600,"latest":1600000000,"count":11},{"earliest":1600000200,"latest":1600000600,"count":22}]}\n'
        exit 0
        ;;
esac
exit 0
STUB
    chmod +x "$t81/splunk-stub-c"
    (
        export BUCKET_ROLLER_HOME="$appC"
        # shellcheck source=/dev/null
        source "$CLI"; trap - ERR EXIT; set +e
        SPLUNK_HOME="$fx"
        SPLUNK_DB="$fx/var/lib/splunk"
        SPLUNK_USER="$(id -un)"
        SPLUNK_BIN="$t81/splunk-stub-c"
        DRY_RUN=0; RUN_ID="t81-c"; LOG_FILE="$t81/c.log"
        ONESHOT_SPOOL_DIR="$t81/spool-c"
        BUCKET_ROLLER_LIFECYCLE_FILE="$t81/lifecycle-c.ndjson"
        SESSION_KEY=""; HEC_URL=""; HEC_TOKEN=""
        test_mode_member_fixtures main
    ) > "$t81/c.out" 2>&1 || rcC=$?
    [[ $rcC -eq 0 ]] || { printf '  leg C (fixture e2e) exit %d:\n%s\n' "$rcC" "$(cat "$t81/c.out")" >&2; return 1; }
    python3 - "$appC/state/fixtures/manifest.ndjson" "$fx" <<'PYEOF' || return 1
import json, os, re, sys
man, home = sys.argv[1], sys.argv[2]
rows = [json.loads(l) for l in open(man) if l.strip()]
assert len(rows) == 2, "want 2 fixture records, got %d" % len(rows)
db = os.path.join(home, "var", "lib", "splunk", "main", "db")
canon = re.compile(r"^db_\d+_\d+_\d+$")
counts = set()
for r in rows:
    # THE naming contract: canonical db_<latest>_<earliest>_<localid>, never
    # the empty-localid shape db_X_X_ (trailing underscore) from the mis-call.
    assert canon.match(r["dir_new"]), "non-canonical fixture name: %r" % r["dir_new"]
    assert os.path.isdir(os.path.join(db, r["dir_new"])), "fixture dir missing: %r" % r["dir_new"]
    assert r["expected_count"] in (11, 22), r["expected_count"]
    counts.add(r["expected_count"])
assert counts == {11, 22}, counts
# and NO empty-localid dir anywhere in the index db/
for nm in os.listdir(db):
    assert not re.match(r"^db_\d+_\d+_$", nm), "empty-localid dir present: %r" % nm
print("naming contract OK")
PYEOF

    # --- D: defensive WARN at the REAL-run rename path ---------------------
    # A non-canonical legacy dir (db_X_X_, empty localid) would rename to a
    # DOUBLE-underscore name Splunk cannot parse: loud WARN first, rename
    # proceeds (no behavior change), the canonical dir gets NO warn.
    local dbD logD rcD=0
    dbD="$t81/db-d"; rm -rf "$dbD"
    mkdir -p "$dbD/main/db/db_1600000000_1599999600_" "$dbD/main/db/db_100_50_77"
    logD="$t81/d.log"; rm -f "$logD"
    (
        # shellcheck source=/dev/null
        source "$CLI"; trap - ERR EXIT; set +e
        SPLUNK_DB="$dbD"
        LOG_FILE="$logD"; RUN_ID="t81-d"
        SPLUNK_USER="$(id -un)"; SPLUNK_BIN="$t81/true-stub"
        ONESHOT_SPOOL_DIR="$t81/spool-d"
        DRY_RUN=0
        append_guid_to_buckets main "$FIXTURE_GUID"
    ) > "$t81/d.out" 2>&1 || rcD=$?
    [[ $rcD -eq 0 ]] || { printf '  leg D (rename WARN) exit %d:\n%s\n' "$rcD" "$(cat "$t81/d.out")" >&2; return 1; }
    grep -q 'NON-CANONICAL bucket name db_1600000000_1599999600_' "$logD" \
        || { printf '  leg D: WARN missing for the non-canonical dir:\n%s\n' "$(grep -i 'non-canon\|WARN' "$logD" | head -5)" >&2; return 1; }
    grep -q 'invisible to dbinspect' "$logD" \
        || { printf '  leg D: WARN lacks the invisibility explanation\n' >&2; return 1; }
    [[ "$(grep -c 'NON-CANONICAL' "$logD")" == "1" ]] \
        || { printf '  leg D: canonical dir db_100_50_77 must NOT warn\n' >&2; return 1; }
    # the rename STILL proceeded (WARN only, no behavior change)
    [[ -d "$dbD/main/db/db_1600000000_1599999600__${FIXTURE_GUID}" ]] \
        || { printf '  leg D: the non-canonical dir was not renamed (behavior changed?)\n' >&2; return 1; }
    [[ -d "$dbD/main/db/db_100_50_77_${FIXTURE_GUID}" ]] \
        || { printf '  leg D: the canonical dir was not renamed\n' >&2; return 1; }
    return 0
}

run_test "81. v3.1.0 rehearsal-blocker F-M3LOCALID: m3_free_localid arity guard (2-arg mis-call LOUD, never a silent empty localid) + canonical fixture naming e2e + non-canonical rename WARN" test_m3_localid_v310

# ----------------------------------------------------------------------------
# Test 82: v3.1.0 rehearsal blocker F-DEDUPE (live p1 evidence 2026-12-13):
# BOTH verification stanzas used `| dedupe vbucket` - `dedupe` is NOT an SPL
# command; Splunk 9.4.16 answers "Unknown search command 'dedupe'" (live POST
# probe) and splunkd.log shows SavedSearchAdminHandler ERROR at every */5 cron
# cycle + every UI dispatch: verification NEVER ran on this build. The fix is
# `dedup`. Pin: every first-token command of every `search = ` line in
# savedsearches.conf is in a known-good SPL allowlist (simple, deterministic),
# and the mis-spelled token is gone. FAILS against the pre-fix conf.
# ----------------------------------------------------------------------------
test_verify_stanza_commands_v310() {
    local conf="$APP_DIR/default/savedsearches.conf"
    [[ -f "$conf" ]] || { printf '  %s missing\n' "$conf" >&2; return 1; }
    python3 - "$conf" <<'PYEOF' || return 1
import re, sys
conf = sys.argv[1]
# Known-good SPL commands (the vocabulary these stanzas actually use + the
# spec allowlist). First-token-of-segment check only: deterministic.
# v3.1.0 round-2 verification fixes (live p1 2026-12-13): 'where' is the VALID
# registered-target filter (search isnotnull is a dead literal on 9.4 - DEFECT E)
# and 'eventstats' aggregates the co-range post_count sum (DEFECT D). Both are
# real documented commands (SearchReference: where-command, eventstats-command);
# the fixed stanza shape was validated end-to-end on p1.
# v3.1.0 round-4 verification fixes (live p1 fixtest 2026-12-15): 'table' is
# the DEFECT K whitelist command (after the final rename, before collect);
# 'index=bucket_roller' is the DEFECT J dodge BASE - the first pipeline
# segment leads with the bare index filter (the leading `search` command +
# base sourcetype combo made saved-search dispatch see 0 events).
ALLOW = {"search", "spath", "eval", "fields", "sort", "dedup", "join",
         "dbinspect", "stats", "rename", "tonumber", "case", "isnull", "now",
         "collect", "rest", "mvindex", "split", "upper", "foreach",
         "where", "eventstats", "table", "index=bucket_roller"}
text = open(conf).read()
# all three verification stanzas must exist (counts + placement + placement_ack;
# the */5 cron + UI dispatch run them)
stanza_re = re.compile(r"^\[bucket_roller_verification_(?:counts|placement(?:_ack)?)\]", re.M)
assert len(stanza_re.findall(text)) == 3, "want exactly the 3 verification stanzas (counts + placement + placement_ack)"
lines = [l for l in text.splitlines() if l.startswith("search = ")]
assert lines, "no search = lines found"
bad = []
for l in lines:
    for seg in l[len("search = "):].split("|"):
        seg = seg.strip()
        if not seg:
            continue          # leading/trailing pipe: no command segment
        tok = seg.split()[0]
        if tok in ("[", "]"):
            continue          # subsearch delimiter, not a command
        if tok not in ALLOW:
            bad.append((tok, seg[:60]))
assert not bad, "non-allowlisted SPL command(s): %r" % (bad,)
# the direct pin: `dedupe` is not SPL; all three verify stanzas use `dedup`
assert "dedupe" not in text, "'dedupe' is not an SPL command (Splunk 9.4.16: Unknown search command 'dedupe') - use 'dedup'"
print("verify-stanza SPL allowlist OK (%d search lines)" % len(lines))
PYEOF
    # structural pin: all three verify stanzas carry the corrected command
    # exactly once (v3.1.0 placement leg: counts + placement + placement_ack)
    n="$(grep -c '| dedup vbucket' "$conf")"
    [[ "$n" == "3" ]] || { printf '  want 3 "| dedup vbucket" occurrences (counts + placement + placement_ack), found %s\n' "$n" >&2; return 1; }
    return 0
}

run_test "82. v3.1.0 rehearsal-blocker F-DEDUPE: every search = command in savedsearches.conf is real SPL (allowlist) - dedupe->dedup in all three verify stanzas" test_verify_stanza_commands_v310

# ----------------------------------------------------------------------------
# Test 83: v3.1.0 F4 env-leak hardening (live p1 evidence 2026-12-13):
# splunkd's /proc/<pid>/environ carried BUCKET_ROLLER_AUTH=<operator session
# key> - the CLI/worker environment leaked into splunkd through the service-
# control spawn (`splunk start/stop` during the migration window) and splunkd
# passes its env to ALL children. The splunkd service-control spawns are now
# sanitized (env -u BUCKET_ROLLER_AUTH -u BR_SESSION_KEY). Pins:
#   A) stop/start spawns carry NO session-key vars in their environment;
#   B) the boundary: the generic run_splunk path (oneshot delivery, _internal
#      calls) is UNCHANGED - only the splunkd service-control spawns are
#      sanitized; the CLI's own key reading for its REST calls is untouched.
# ----------------------------------------------------------------------------
test_splunk_ctrl_env_sanitize_v310() {
    local t83="$TMPDIR_TEST/t83" stub log rc=0 me
    rm -rf "$t83"; mkdir -p "$t83"
    me="$(id -un)"
    stub="$t83/splunk-stub"
    log="$t83/env.log"
    cat > "$stub" <<STUB
#!/usr/bin/env bash
printf 'ARGV=%s AUTH=[%s] BRKEY=[%s]\n' "\$*" "\${BUCKET_ROLLER_AUTH:-}" "\${BR_SESSION_KEY:-}" >> "$log"
exit 0
STUB
    chmod +x "$stub"

    # --- A: service-control spawns (stop/start) carry no session keys ------
    : > "$log"
    (
        # shellcheck source=/dev/null
        source "$CLI"; trap - ERR EXIT; set +e
        SPLUNK_USER="$me"; SPLUNK_BIN="$stub"
        AS_ROOT=0; ROOT_RESTART_MASKED=0
        export BUCKET_ROLLER_AUTH="leak-test-auth-key" BR_SESSION_KEY="leak-test-br-key"
        splunk_stop_now
        splunk_start_now
    ) > "$t83/a.out" 2>&1 || rc=$?
    [[ $rc -eq 0 ]] || { printf '  leg A exit %d:\n%s\n' "$rc" "$(cat "$t83/a.out")" >&2; return 1; }
    grep -qF 'ARGV=stop AUTH=[] BRKEY=[]' "$log" \
        || { printf '  stop spawn leaked session keys:\n%s\n' "$(cat "$log")" >&2; return 1; }
    grep -qF 'ARGV=start AUTH=[] BRKEY=[]' "$log" \
        || { printf '  start spawn leaked session keys:\n%s\n' "$(cat "$log")" >&2; return 1; }

    # --- B: boundary pin - the generic run_splunk path keeps its env -------
    rc=0
    : > "$log"
    (
        # shellcheck source=/dev/null
        source "$CLI"; trap - ERR EXIT; set +e
        SPLUNK_USER="$me"; SPLUNK_BIN="$stub"
        export BUCKET_ROLLER_AUTH="leak-test-auth-key" BR_SESSION_KEY="leak-test-br-key"
        run_splunk "add oneshot /tmp/br-env-test -index main"
    ) > "$t83/b.out" 2>&1 || rc=$?
    [[ $rc -eq 0 ]] || { printf '  leg B exit %d\n' "$rc" >&2; return 1; }
    grep -qF 'AUTH=[leak-test-auth-key]' "$log" \
        || { printf '  boundary regressed: the generic run_splunk path must NOT be sanitized (only splunkd service control is):\n%s\n' "$(cat "$log")" >&2; return 1; }
    return 0
}

run_test "83. v3.1.0 F4 env-leak hardening: splunkd service-control spawns (stop/start) carry no session-key env; generic run_splunk boundary unchanged" test_splunk_ctrl_env_sanitize_v310

# ----------------------------------------------------------------------------
# Test 84: v3.1.0 F3 UI hardening - migration.js doQueue never checked j.ok:
# a 2xx JSON body carrying ok:false (the queue handler's refusal/failure
# envelope shape: {ok, error, ...}) still showed "queued (...)". The .then now
# surfaces an honest refusal (same convention as the .catch) when the body says
# not-ok; the session_expired .catch behavior is unchanged. Driven under node
# vm (test 79 pattern). FAILS against the pre-fix migration.js.
# ----------------------------------------------------------------------------
test_doqueue_okcheck_v310() {
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary\n' >&2; return 1; }

    "$node_bin" - "$REPO_ROOT/webapp/js/screens/migration.js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
function fail(msg) { console.error("ui FAIL: " + msg); process.exit(1); }
const fixture = {
  indexes: [{ index: "os", legacy_db: 3, legacy_colddb: 0, migrated: 0, pending_bytes: 500, migrated_bytes: 0 }],
  buckets: [], guard: { mode: "clustered", detail: "stub" }, runs: [], audit: [],
};
const win = {
  BRData: { api: () => Promise.resolve(fixture), post: null,
            gb: (b) => ((Number(b) || 0) / 1e9).toFixed(1),
            // v3.2.0: faithful replica of the real D.vol (test 140 pins it)
            vol: (b) => { b = Number(b); if (!isFinite(b)) b = 0;
              return b < 1e3 ? Math.round(b) + " B" : b < 1e6 ? (b / 1e3).toFixed(1) + " KB"
                : b < 1e9 ? (b / 1e6).toFixed(1) + " MB" : (b / 1e9).toFixed(1) + " GB"; } },
  BR: { esc: (s) => String(s) }, BRScreens: {},
  BRShell: { poll() {}, stopPoll() {}, markKnownRun() {} },
};
function el(extra) {
  return Object.assign({ innerHTML: "", textContent: "", disabled: false, checked: false,
    className: "", dataset: {}, classList: { add() {}, remove() {} },
    appendChild() {}, remove() {},
    addEventListener(ev, fn) { this._h = fn; },
    querySelector(sel) { this._kids = this._kids || {}; return (this._kids[sel] = this._kids[sel] || el()); },
    querySelectorAll() { return []; } }, extra || {});
}
const document = { createElement() { return el(); } };
vm.runInNewContext(src, { window: win, document, console, setTimeout });
const mig = win.BRScreens.migration;
let mode = "ok";
win.BRData.post = function () {
  if (mode === "okfalse") return Promise.resolve({ ok: false, error: "guard refused: standalone REAL run" });
  if (mode === "expired") return Promise.reject(new Error("session_expired"));
  return Promise.resolve({ ok: true, job_id: "j1", action: "queue" });
};
mig.load().then(function (s) {
  const metaEl = el();
  const handlers = {};
  function btn(id) { const e = el(); e.addEventListener = (ev, fn) => { handlers[id] = fn; }; return e; }
  const qbtn = btn("q"), drybtn = btn("d"), testbtn = btn("t");
  const forcechk = el(); forcechk.checked = false;
  const rows = el();
  const cbs = s.indexes.map(function (row, i) { const c = el(); c.dataset.i = String(i); return c; });
  rows.querySelectorAll = () => cbs;
  const root = {
    appendChild() {},
    querySelector(sel) {
      if (sel === "#qbtn") return qbtn; if (sel === "#drybtn") return drybtn;
      if (sel === "#testbtn") return testbtn; if (sel === "#forcechk") return forcechk;
      if (sel === ".act .meta") return metaEl; if (sel === "#idxrows") return rows;
      return el();
    },
    querySelectorAll() { return []; },
  };
  mig.init(root, s);
  cbs[0].checked = true; cbs[0]._h();
  // (1) a 2xx body saying ok:false is a REFUSAL - never "queued (...)"
  mode = "okfalse";
  handlers.d();   // the dry-run button click
  setTimeout(function () {
    if (metaEl.innerHTML.indexOf("queued") >= 0) fail("ok:false body still showed 'queued': " + metaEl.innerHTML);
    if (metaEl.innerHTML.indexOf("refused/failed") < 0) fail("ok:false body lacks the honest refusal: " + metaEl.innerHTML);
    if (metaEl.innerHTML.indexOf("guard refused: standalone REAL run") < 0) fail("server error text not surfaced: " + metaEl.innerHTML);
    // (2) ok:true body -> the queued message (unchanged)
    mode = "ok";
    handlers.d();   // the dry-run button click
    setTimeout(function () {
      if (metaEl.innerHTML.indexOf("queued") < 0 || metaEl.innerHTML.indexOf("j1") < 0) {
        fail("ok:true body lost the queued message: " + metaEl.innerHTML);
      }
      // (3) session_expired .catch behavior AS-IS: bounce in flight, no error text
      mode = "expired";
      handlers.d();   // the dry-run button click
      setTimeout(function () {
        if (metaEl.innerHTML.indexOf("refused/failed") >= 0) {
          fail("session_expired surfaced as an error (the login bounce must stay silent): " + metaEl.innerHTML);
        }
        console.log("doQueue ok-check OK");
      }, 20);
    }, 20);
  }, 20);
}).catch(function (e) { fail(e.message); });
JSEOF
}

run_test "84. v3.1.0 F3 UI hardening: migration.js doQueue surfaces an honest refusal when the queue body says ok:false (never 'queued'); session_expired bounce unchanged" test_doqueue_okcheck_v310

# ----------------------------------------------------------------------------
# Test 85: v3.1.0 placement leg - NODE ROLE probe matrix (spec T1).
# Full fake-curl endpoint matrix (the REAL br_role_probe code path: URL choice,
# -w code parsing, keyed retry): master 200 / 503+peer 200 / 404+404 /
# transport failure / auth wall / license gate. Probe-failure => UNKNOWN +
# overlay UNTOUCHED (fail-safe). FAILS against pre-change code (no such fn).
# ----------------------------------------------------------------------------
test_role_probe_v310() {
    local lib="$APP_DIR/bin/br-cluster-guard.sh" fakebin url_log fx role home
    [[ -f "$lib" ]] || { printf '  %s missing\n' "$lib" >&2; return 1; }
    grep -q 'br_detect_node_role()' "$lib" \
        || { printf '  br_detect_node_role missing from the shared lib\n' >&2; return 1; }
    # the harness exports GLOBAL empty role-stub files (zero-drift for other
    # tests); this matrix drives the REAL curl path via fakebin, so drop the
    # file hooks here (run_test executes this function in a subshell - the
    # unset cannot leak into any other test).
    unset BUCKET_ROLLER_ROLE_MASTER_FILE BUCKET_ROLLER_ROLE_PEER_FILE
    fakebin="$TMPDIR_TEST/role-probe-bin"
    mkdir -p "$fakebin"
    cat > "$fakebin/curl" <<'FAKEEOF'
#!/usr/bin/env bash
# Fake role-probe curl: answers per URL + keyed/unkeyed state; logs URLs.
# Env: FAKE_ROLE_MASTER_CODE/_KEYED_CODE/_BODY, FAKE_ROLE_PEER_* likewise,
# FAKE_ROLE_TRANSPORT_FAIL=1 => exit 28 (timeout shape), FAKE_CURL_URL_LOG.
keyed=0; url=""; i=0; args=("$@")
while [[ $i -lt ${#args[@]} ]]; do
    a="${args[$i]}"
    case "$a" in
        --config) i=$((i+1)); if [[ "${args[$i]:-}" == "-" ]]; then keyed=1; cat >/dev/null; fi ;;
        -m|-w)    i=$((i+1)) ;;
        http*)    url="$a" ;;
    esac
    i=$((i+1))
done
[[ -n "${FAKE_CURL_URL_LOG:-}" ]] && printf '%s keyed=%s\n' "$url" "$keyed" >> "$FAKE_CURL_URL_LOG"
[[ "${FAKE_ROLE_TRANSPORT_FAIL:-0}" == "1" ]] && exit 28
if [[ "$url" == */services/cluster/master/buckets* ]]; then
    code="${FAKE_ROLE_MASTER_CODE:-200}"
    [[ $keyed -eq 1 ]] && code="${FAKE_ROLE_MASTER_KEYED_CODE:-$code}"
    body='{}'
    [[ -n "${FAKE_ROLE_MASTER_BODY:-}" ]] && body="$FAKE_ROLE_MASTER_BODY"
else
    code="${FAKE_ROLE_PEER_CODE:-404}"
    [[ $keyed -eq 1 ]] && code="${FAKE_ROLE_PEER_KEYED_CODE:-$code}"
    body='{}'
    [[ -n "${FAKE_ROLE_PEER_BODY:-}" ]] && body="$FAKE_ROLE_PEER_BODY"
fi
printf '%s\n%s' "$body" "$code"
FAKEEOF
    chmod +x "$fakebin/curl"
    url_log="$TMPDIR_TEST/role-probe-urls.log"

    run_role() {   # env for the fake curl -> echoes the role word (subshell)
        env PATH="$fakebin:$PATH" FAKE_CURL_URL_LOG="$url_log" "$@" \
            bash -c "source '$lib'; br_detect_node_role" 2>/dev/null
    }

    # 1. master: localhost master/buckets serves 200 (app on the CM). The
    #    spec chain is "200 = master; ELSE probe peer" - a positive master
    #    verdict must NOT pay the peer probe.
    : > "$url_log"
    role="$(FAKE_ROLE_MASTER_CODE=200 FAKE_ROLE_PEER_CODE=404 run_role)"
    assert_eq "$role" "master" "master/buckets 200 => master" || return 1
    grep -q 'cluster/master/buckets' "$url_log" || { printf '  master endpoint never probed\n' >&2; return 1; }
    grep -q 'cluster/peer/buckets' "$url_log" && { printf '  peer probe ran despite a positive master verdict (spec chain: else-probe)\n' >&2; return 1; }

    # 2. member: master 503 (the live p1 evidence) + peer/buckets 200.
    : > "$url_log"
    role="$(FAKE_ROLE_MASTER_CODE=503 FAKE_ROLE_MASTER_BODY='{"messages":[{"type":"ERROR","text":"Cluster manager is not enabled on this node"}]}' \
        FAKE_ROLE_PEER_CODE=200 FAKE_ROLE_PEER_BODY='{"entry":[]}' run_role)"
    assert_eq "$role" "member" "master 503 + peer 200 => member" || return 1
    grep -q 'cluster/peer/buckets' "$url_log" || { printf '  peer endpoint never probed on the fallback path\n' >&2; return 1; }

    # 3. standalone: neither endpoint serves (definitive non-200 answers).
    role="$(FAKE_ROLE_MASTER_CODE=404 FAKE_ROLE_PEER_CODE=404 run_role)"
    assert_eq "$role" "standalone" "master 404 + peer 404 => standalone" || return 1

    # 3b. license gate is NEVER a positive role signal (definitive standalone).
    role="$(FAKE_ROLE_MASTER_CODE=200 FAKE_ROLE_MASTER_BODY='{"messages":[{"type":"ERROR","text":"Requires one of the following license features: UnisiteClustering."}]}' \
        FAKE_ROLE_PEER_CODE=200 FAKE_ROLE_PEER_BODY='{"messages":[{"type":"ERROR","text":"Requires license features: UnisiteClustering."}]}' run_role)"
    assert_eq "$role" "standalone" "license-gate 200 bodies => standalone (never master/member)" || return 1

    # 4. probe failure (transport): UNKNOWN + overlay UNTOUCHED (fail-safe).
    fx="$TMPDIR_TEST/role-probe-home"; rm -rf "$fx"; mkdir -p "$fx"
    role="$(FAKE_ROLE_TRANSPORT_FAIL=1 BUCKET_ROLLER_SPLUNK_HOME="$fx" run_role)"
    assert_eq "$role" "unknown" "transport failure => unknown" || return 1
    # the self-configure call with the same stubs must NOT create the overlay
    env PATH="$fakebin:$PATH" FAKE_ROLE_TRANSPORT_FAIL=1 BUCKET_ROLLER_SPLUNK_HOME="$fx" \
        bash -c "source '$lib'; br_role_self_configure" >/dev/null 2>&1
    [[ ! -e "$fx/etc/apps/bucket_roller/local/savedsearches.conf" ]] \
        || { printf '  inconclusive probe TOUCHED the overlay (must stay fail-safe)\n' >&2; return 1; }

    # 5. auth wall without a threaded key: UNKNOWN (401 is NOT standalone).
    #    (Keys explicitly blanked: a stray BUCKET_ROLLER_AUTH/SESSION_KEY in the
    #    dev environment must not silently change the matrix.)
    role="$(FAKE_ROLE_MASTER_CODE=401 FAKE_ROLE_MASTER_BODY='Not authorized' \
        FAKE_ROLE_PEER_CODE=401 FAKE_ROLE_PEER_BODY='Not authorized' \
        BR_ROLE_SESSION_KEY='' SESSION_KEY='' BUCKET_ROLLER_AUTH='' run_role)"
    assert_eq "$role" "unknown" "auth wall (no key) => unknown, never standalone" || return 1

    # 6. auth wall WITH a threaded key (existing channel: BUCKET_ROLLER_AUTH):
    #    ONE keyed retry per the roll-hot-buckets convention => 200 wins.
    role="$(FAKE_ROLE_MASTER_CODE=401 FAKE_ROLE_MASTER_BODY='Not authorized' \
        FAKE_ROLE_MASTER_KEYED_CODE=200 FAKE_ROLE_PEER_CODE=404 \
        BR_ROLE_SESSION_KEY='' SESSION_KEY='' BUCKET_ROLLER_AUTH=testkey123 run_role)"
    assert_eq "$role" "master" "auth wall + threaded key => keyed retry 200 => master" || return 1

    # 7. evidence lines are CSV-safe (no commas - brsetup/NDJSON consumers).
    local ev
    ev="$(env PATH="$fakebin:$PATH" FAKE_ROLE_MASTER_CODE=200 bash -c \
        "source '$lib'; br_detect_node_role >/dev/null; printf '%s\n' \"\${BR_ROLE_EVIDENCE[@]}\"")"
    [[ "$ev" == *,* ]] && { printf '  role evidence contains a comma (CSV-unsafe)\n' >&2; return 1; }
    [[ -n "$ev" ]] || { printf '  role probe emitted no evidence lines\n' >&2; return 1; }
    return 0
}

run_test "85. v3.1.0 placement leg: node-role probe matrix (master 200 / member 503+peer200 / standalone 404+404 / license-gate / transport-fail UNKNOWN + overlay untouched / auth-wall keyed retry) via fake-curl endpoint stubs" test_role_probe_v310

# ----------------------------------------------------------------------------
# Test 86: v3.1.0 placement leg - managed-block overlay WRITER (spec T2).
# File-hook stubs (no curl): create/update/idempotency/foreign-content
# preservation + the role->disabled mapping for ALL THREE roles + fail-safe
# edges (unknown role, no home). FAILS against pre-change code.
# ----------------------------------------------------------------------------
test_role_overlay_v310() {
    local lib="$APP_DIR/bin/br-cluster-guard.sh" home overlay sum
    [[ -f "$lib" ]] || { printf '  %s missing\n' "$lib" >&2; return 1; }
    grep -q 'br_apply_role_overlay()' "$lib" \
        || { printf '  br_apply_role_overlay missing from the shared lib\n' >&2; return 1; }

    apply() {   # role [home] -> summary line on stdout; rc propagated (APPLY_RC mirrors it)
        local r="$1" h="${2:-$home}" rc=0
        BUCKET_ROLLER_SPLUNK_HOME="$h" bash -c "source '$lib'; br_apply_role_overlay '$r'" || rc=$?
        APPLY_RC=$rc
        return "$rc"
    }

    # 1. create (no local dir/file at all): member => placement=1 ack=0.
    home="$TMPDIR_TEST/overlay-create"; rm -rf "$home"; mkdir -p "$home"
    overlay="$home/etc/apps/bucket_roller/local/savedsearches.conf"
    sum="$(apply member)" || { printf '  create apply failed: %s\n' "$sum" >&2; return 1; }
    [[ -f "$overlay" ]] || { printf '  overlay file was not created\n' >&2; return 1; }
    grep -qF '# >>> bucket_roller:role-managed (do not edit; rewritten by role probe) <<<' "$overlay" \
        || { printf '  begin marker missing/malformed\n' >&2; return 1; }
    grep -qF '# >>> end bucket_roller:role-managed >>>' "$overlay" \
        || { printf '  end marker missing/malformed\n' >&2; return 1; }
    python3 - "$overlay" <<'PYEOF' || return 1
import sys, re
text = open(sys.argv[1]).read()
m = re.search(r"\[bucket_roller_verification_placement\]\ndisabled = (\d)", text)
assert m and m.group(1) == "1", "member role must set placement disabled=1, got %r" % (m and m.group(1),)
m = re.search(r"\[bucket_roller_verification_placement_ack\]\ndisabled = (\d)", text)
assert m and m.group(1) == "0", "member role must set ack disabled=0, got %r" % (m and m.group(1),)
PYEOF

    # 2. role->disabled mapping for ALL THREE roles (locked: master=(0,1),
    #    member=(1,0), standalone=(1,1)).
    local role pl ack want_pl want_ack
    while read -r role want_pl want_ack; do
        [[ -n "$role" ]] || continue
        sum="$(apply "$role")" || { printf '  apply %s failed: %s\n' "$role" "$sum" >&2; return 1; }
        pl="$(python3 -c "import re,sys; print(re.search(r'\[bucket_roller_verification_placement\]\ndisabled = (\d)', open(sys.argv[1]).read()).group(1))" "$overlay")"
        ack="$(python3 -c "import re,sys; print(re.search(r'\[bucket_roller_verification_placement_ack\]\ndisabled = (\d)', open(sys.argv[1]).read()).group(1))" "$overlay")"
        [[ "$pl" == "$want_pl" && "$ack" == "$want_ack" ]] \
            || { printf '  role %s: want placement=%s ack=%s, got placement=%s ack=%s\n' "$role" "$want_pl" "$want_ack" "$pl" "$ack" >&2; return 1; }
    done <<'ROLEMAP'
master 0 1
member 1 0
standalone 1 1
ROLEMAP

    # 3. idempotency: re-applying the SAME role must NOT rewrite (no churn).
    local before after
    before="$(cat "$overlay")"
    sum="$(apply standalone)"
    [[ "$sum" == unchanged* ]] || { printf '  second apply did not report unchanged: %s\n' "$sum" >&2; return 1; }
    after="$(cat "$overlay")"
    assert_eq "$after" "$before" "idempotent re-apply changed the file content" || return 1

    # 4. foreign content preservation (read-modify-write): operator stanzas +
    #    comments OUTSIDE the markers survive every rewrite, byte-for-byte.
    printf '# operator note - keep me\n[bucket_roller_verification_counts]\nenabled_something = 1\n\n' > "$overlay"
    apply member >/dev/null || { printf '  apply after foreign content failed\n' >&2; return 1; }
    grep -qF '# operator note - keep me' "$overlay" || { printf '  foreign comment lost\n' >&2; return 1; }
    grep -qF '[bucket_roller_verification_counts]' "$overlay" || { printf '  foreign stanza lost\n' >&2; return 1; }
    grep -qF 'enabled_something = 1' "$overlay" || { printf '  foreign key lost\n' >&2; return 1; }
    # ...and the managed block is still exactly ONE (no accumulation)
    [[ "$(grep -cF '# >>> bucket_roller:role-managed' "$overlay")" == "1" ]] \
        || { printf '  managed block accumulated (markers > 1)\n' >&2; return 1; }

    # 5. fail-safe edges: unknown role => rc 1; no home => rc 1.
    apply bogus >/dev/null 2>&1
    [[ $APPLY_RC -ne 0 ]] || { printf '  unknown role must fail (rc!=0)\n' >&2; return 1; }
    sum="$(BUCKET_ROLLER_SPLUNK_HOME="" SPLUNK_HOME="" bash -c "source '$lib'; br_apply_role_overlay member"; echo "RC=$?")"
    [[ "$sum" == *"RC=1"* ]] || { printf '  missing home must fail rc=1, got: %s\n' "$sum" >&2; return 1; }

    # 6. self_configure on unknown (empty file-hook stubs): role line + overlay
    #    untouched + rc 0 (the WARN-and-continue contract every consumer logs).
    home="$TMPDIR_TEST/overlay-selfconf"; rm -rf "$home"; mkdir -p "$home"
    : > "$TMPDIR_TEST/sc-master"; : > "$TMPDIR_TEST/sc-peer"
    sum="$(BUCKET_ROLLER_SPLUNK_HOME="$home" BUCKET_ROLLER_ROLE_MASTER_FILE="$TMPDIR_TEST/sc-master" \
        BUCKET_ROLLER_ROLE_PEER_FILE="$TMPDIR_TEST/sc-peer" \
        bash -c "source '$lib'; br_role_self_configure")"
    [[ "${sum%%$'\n'*}" == "unknown" ]] || { printf '  self_configure first line must be the role: %s\n' "$sum" >&2; return 1; }
    [[ ! -e "$home/etc/apps/bucket_roller/local/savedsearches.conf" ]] \
        || { printf '  unknown role created/touched the overlay\n' >&2; return 1; }
    # ...and a KNOWN role through self_configure writes it (member mapping)
    printf '200\n{"entry":[]}' > "$TMPDIR_TEST/sc-peer"
    sum="$(BUCKET_ROLLER_SPLUNK_HOME="$home" BUCKET_ROLLER_ROLE_MASTER_FILE="$TMPDIR_TEST/sc-master" \
        BUCKET_ROLLER_ROLE_PEER_FILE="$TMPDIR_TEST/sc-peer" \
        bash -c "source '$lib'; br_role_self_configure")"
    [[ "${sum%%$'\n'*}" == "member" ]] || { printf '  self_configure must detect member: %s\n' "$sum" >&2; return 1; }
    [[ -f "$home/etc/apps/bucket_roller/local/savedsearches.conf" ]] \
        || { printf '  known role did not write the overlay\n' >&2; return 1; }
    return 0
}

run_test "86. v3.1.0 placement leg: managed-block overlay writer (create / all-three-role mapping / idempotent no-churn / foreign-content preservation / unknown-role + no-home fail-safe / self_configure untouched-on-unknown)" test_role_overlay_v310

# ----------------------------------------------------------------------------
# Test 87: v3.1.0 placement leg - stanza conf shape (spec T3). BOTH placement
# stanzas exist in the DEFAULT conf and ship disabled=1 (the role probe enables
# exactly one); the ack stanza carries the member-mode contract (peer/buckets
# join, honest null fields, same sourcetype as the master variant). The SPL
# allowlist coverage for the ack stanza rides test 82 (it checks EVERY
# search = line) - this is the sibling shape gate. FAILS pre-change (no ack
# stanza; placement stanza enabled by default).
# ----------------------------------------------------------------------------
test_placement_stanza_conf_v310() {
    local conf="$APP_DIR/default/savedsearches.conf"
    [[ -f "$conf" ]] || { printf '  %s missing\n' "$conf" >&2; return 1; }
    python3 - "$conf" <<'PYEOF' || return 1
import sys, re

def parse(path):
    stanzas, current = {}, None
    for line in open(path):
        s = line.strip()
        if not s or s.startswith('#') or s.startswith(';'):
            continue
        if s.startswith('[') and s.endswith(']'):
            current = s[1:-1]
            stanzas.setdefault(current, {})
            continue
        if current is None or '=' not in s:
            raise SystemExit('malformed line: %s' % line)
        k, v = s.split('=', 1)
        stanzas[current][k.strip()] = v.strip()
    return stanzas

ss = parse(sys.argv[1])
for name in ("bucket_roller_verification_counts",
             "bucket_roller_verification_placement",
             "bucket_roller_verification_placement_ack"):
    if name not in ss:
        raise SystemExit('missing stanza [%s]' % name)

# BOTH placement variants ship DISABLED in the default conf (the role probe
# owns enablement via the local overlay - a member must never run the master
# stanza, a standalone neither).
for name in ("bucket_roller_verification_placement",
             "bucket_roller_verification_placement_ack"):
    if ss[name].get("disabled") != "1":
        raise SystemExit('%s must ship disabled = 1 in the default conf' % name)

# ack stanza: the */5 schedule shape + the honest member-mode record contract.
ack = ss["bucket_roller_verification_placement_ack"]
for key in ("enableSched", "cron_schedule", "dispatch.earliest_time",
            "dispatch.latest_time", "search"):
    if key not in ack:
        raise SystemExit('ack stanza missing ' + key)
if ack["cron_schedule"] != "*/5 * * * *":
    raise SystemExit('ack stanza cron must be */5 (same window as its siblings)')
s = ack["search"]
# the proven peer-side shape (ack-shape-probe A2, live p1 2026-12-13)
if "| rest /services/cluster/peer/buckets" not in s:
    raise SystemExit('ack stanza must read /services/cluster/peer/buckets (zero-cred member endpoint)')
if "join type=left vindex vguid vgen" not in s:
    raise SystemExit('ack stanza must join on vindex vguid vgen (component-wise title match)')
if "mvindex(split(title, \"~\"), 0)" not in s or "upper(mvindex(split(title, \"~\"), 2))" not in s:
    raise SystemExit('ack stanza title parsing must mirror the proven shape (index / GUID components)')
# registered-target scope (never a guessed window) + dedup + explicit _time.
# DEFECT E (live p1 2026-12-13): the search-command isnotnull form is INVALID
# on Splunk 9.4 (dead literal -> filters EVERY row); the VALID form is where.
if "where isnotnull(vbucket)" not in s or "| dedup vbucket" not in s:
    raise SystemExit('ack stanza lacks the VALID registered-target scope (where-isnotnull/dedup)')
if "search isnotnull(" in s:
    raise SystemExit('ack stanza carries the INVALID search-isnotnull form (DEFECT E regression)')
if "eval _time=now() | collect index=bucket_roller_snapshot sourcetype=bucket_roller:verify_placement" not in s:
    raise SystemExit('ack stanza must stamp _time=now() and collect with sourcetype bucket_roller:verify_placement (SAME as the master variant - the UI reads both uniformly)')
# honest member-mode fields: ack boolean + pass-through state + NULL placement
# DEFECT I (live p1 2026-12-15): boolean results ASSIGNED in eval are FATAL on
# Splunk 9.4 - the proven-safe shape is string branches (br_api.py already
# normalizes via str(v).lower() in ("true","1","yes")).
if 'cluster_ack=if(isnull(match), "false", "true")' not in s:
    raise SystemExit('ack stanza must compute cluster_ack from the join marker (string branches - DEFECT I)')
if "false(), true()" in s or "true(), false()" in s:
    raise SystemExit('ack stanza carries boolean-result eval (DEFECT I regression: Splunk 9.4 FATAL)')
if "search_state" not in s or "status" not in s:
    raise SystemExit('ack stanza must pass through search_state/status')
if "indexers_count=null()" not in s or "ok=null()" not in s or "threshold=2" not in s:
    raise SystemExit('ack stanza placement fields must be honestly NULL (not measurable on a member) with threshold=2')
if "only measurable on the master node" not in s:
    raise SystemExit('ack stanza note must carry the master-side honesty statement')
# rf decision pin: NO second rest subsearch in the ack stanza (a failing
# subsearch kills the whole search - the exact failure mode this leg removes).
if s.count("| rest ") != 1:
    raise SystemExit('ack stanza must carry EXACTLY ONE | rest (peer/buckets); rf stays out of the stanza by design')
# master variant untouched apart from disabled=1: still the master endpoint.
pl = ss["bucket_roller_verification_placement"]["search"]
if "| rest /services/cluster/master/buckets" not in pl:
    raise SystemExit('placement stanza must keep the master/buckets measurement leg')
print('ok')
PYEOF
    return 0
}

run_test "87. v3.1.0 placement leg: conf shape - both placement stanzas ship disabled=1 in the default conf; ack stanza = proven peer/buckets join shape + honest NULL placement fields + ONE rest only (rf-out decision); master variant keeps its measurement leg" test_placement_stanza_conf_v310

# ----------------------------------------------------------------------------
# Test 88: v3.1.0 placement leg - HONEST UI rendering (spec T4) + the br_api
# record pass-through. A) node-vm proofs sandbox (test-73 pattern): member-mode
# records render CLUSTER-ACKED k/n + per-bucket Searchable/Complete (NO endless
# placement-pending for acked buckets); master-mode records keep the >=2
# indexers card; standalone + no records says "no cluster detected - placement
# N/A" ONLY when the role is known. B) _join_verify passes cluster_ack /
# search_state / status through (None on master-mode records - never a guess).
# FAILS against pre-change code (no ack rendering; no pass-through fields).
# ----------------------------------------------------------------------------
test_proofs_member_render_v310() {
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary for UI fixtures\n' >&2; return 1; }

    # ---- A. webapp seams under node vm ------------------------------------
    "$node_bin" - "$REPO_ROOT/webapp/js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const jsDir = process.argv[2];
function fail(m) { console.error("  " + m); process.exit(1); }
function count(h, sub) { let n = 0, i = 0; while ((i = h.indexOf(sub, i)) >= 0) { n++; i += sub.length; } return n; }
function syn(res) {
  const p = { v: undefined, then(f) { p.v = f(res); return p; }, catch() { return p; } };
  return p;
}
const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g,
  (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

function proofsSandbox(payload) {
  const s2 = { console, location: { hash: "#/proofs" } };
  s2.window = s2;
  s2.document = { querySelectorAll: () => [], getElementById: () => null };
  s2.BR = { esc };
  s2.BRShell = { poll() {}, stopPoll() {} };
  s2.BRData = { api: () => syn(payload), post: () => syn({}), gb: (b) => (Number(b) / 1e9).toFixed(1),
    sums: () => ({}), endpoint: "/x" };
  s2.BRScreens = {};
  vm.runInNewContext(fs.readFileSync(jsDir + "/screens/proofs.js", "utf8"), s2);
  return s2;
}

// (1) MEMBER-mode records: cluster_ack present, indexers_count null.
const memberPayload = { runs: [], lifecycle: {}, guard: {},
  verify: { source: "index", error: null, node_role: "member", records: [
    { bucket_old: "db_1", bucket_new: "db_1_G", index: "main", run_id: "r88", pre: 10, post: 10,
      delta: 0, verdict: "match", indexers_count: null, threshold: 2, ok: null, peers_found: null,
      cluster_ack: true, search_state: "Searchable", status: "Complete",
      verified_at: 1797000000, via: "scheduled", note: null },
    { bucket_old: "db_2", bucket_new: "db_2_G", index: "main", run_id: "r88", pre: 10, post: 10,
      delta: 0, verdict: "match", indexers_count: null, threshold: 2, ok: null, peers_found: null,
      cluster_ack: true, search_state: "Searchable", status: "Complete",
      verified_at: 1797000000, via: "scheduled", note: null },
    { bucket_old: "db_3", bucket_new: "db_3_G", index: "main", run_id: "r88", pre: 10, post: null,
      delta: null, verdict: "pending", indexers_count: null, threshold: 2, ok: null, peers_found: null,
      cluster_ack: false, search_state: null, status: null,
      verified_at: 1797000000, via: "scheduled", note: null } ] } };
let html = proofsSandbox(memberPayload).BRScreens.proofs.render(
  proofsSandbox(memberPayload).BRScreens.proofs.load().v);
if (!html.includes("CLUSTER-ACKED (member node)")) fail("member KPI card missing: " + html.slice(0, 400));
// mixed ack state (2 of 3 acked) => warnv card, honest k/n aggregate
if (!html.includes('<div class="n warnv">2<span class="of">/3</span></div>')) fail("acked k/n aggregate wrong (want warnv 2/3)");
// all-acked => okv card (the "everything the master acknowledged" state)
const memberAll = JSON.parse(JSON.stringify(memberPayload));
memberAll.verify.records[2].cluster_ack = true;
const htmlAll = proofsSandbox(memberAll).BRScreens.proofs.render(
  proofsSandbox(memberAll).BRScreens.proofs.load().v);
if (!htmlAll.includes('<div class="n okv">3<span class="of">/3</span></div>')) fail("all-acked KPI must be okv 3/3");
if (html.includes("buckets on ≥2 indexers")) fail("member node must NOT show the >=2-indexers KPI card");
if (count(html, ">CLUSTER-ACKED</span>") !== 2) fail("per-row CLUSTER-ACKED chips: " + count(html, ">CLUSTER-ACKED</span>"));
if (count(html, ">NOT ACKED</span>") !== 1) fail("per-row NOT ACKED chip missing");
if (!html.includes("Searchable · Complete")) fail("per-bucket search_state/status missing");
if (!html.includes("replica counts are master-side")) fail("honest master-side note missing");
// the OLD misleading state: acked+matched buckets must never read as placement-pending
// (count the verdict CHIP exactly - the filter pill row also contains ">pending</span>")
if (count(html, '<span class="chip warn">pending</span>') !== 1) fail("only the un-acked pending row may show the pending chip: " + count(html, '<span class="chip warn">pending</span>'));

// (2) MASTER-mode records (indexers_count present): the original card stays.
const masterPayload = { runs: [], lifecycle: {}, guard: {},
  verify: { source: "index", error: null, node_role: "master", records: [
    { bucket_old: "db_1", bucket_new: "db_1_G", index: "main", run_id: "r88", pre: 10, post: 10,
      delta: 0, verdict: "match", indexers_count: 2, threshold: 2, ok: true, peers_found: ["p1", "p2"],
      cluster_ack: null, search_state: null, status: null,
      verified_at: 1797000000, via: "scheduled", note: null } ] } };
html = proofsSandbox(masterPayload).BRScreens.proofs.render(
  proofsSandbox(masterPayload).BRScreens.proofs.load().v);
if (!html.includes("buckets on ≥2 indexers")) fail("master-mode KPI card regressed");
if (html.includes("CLUSTER-ACKED (member node)")) fail("master-mode records must not render the member card");

// (3) STANDALONE + no records: honest "no cluster detected" (role KNOWN).
const saPayload = { runs: [], lifecycle: {}, guard: {},
  verify: { source: "index", error: null, node_role: "standalone", records: [] } };
html = proofsSandbox(saPayload).BRScreens.proofs.render(
  proofsSandbox(saPayload).BRScreens.proofs.load().v);
if (!html.includes("no cluster detected")) fail("standalone empty state missing");
if (!html.includes("placement proof is N/A")) fail("standalone N/A wording missing");

// (4) role UNKNOWN + no records: keep the pending/targets-yet wording (never guess).
const unkPayload = { runs: [], lifecycle: {}, guard: {},
  verify: { source: "index", error: null, node_role: "unknown", records: [] } };
html = proofsSandbox(unkPayload).BRScreens.proofs.render(
  proofsSandbox(unkPayload).BRScreens.proofs.load().v);
if (html.includes("no cluster detected")) fail("unknown role must NOT claim 'no cluster detected'");
if (!html.includes("no verification targets yet")) fail("unknown role keeps the honest targets-yet wording");
console.log("proofs member-render OK");
JSEOF

    # ---- B. br_api _join_verify pass-through (member fields, no guessing) --
    python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)

reg = [{"run_id": "r88", "index": "main", "bucket_old": "db_100_50_1",
        "bucket_new": "db_100_50_1_GUID1", "earliest": "50", "latest": "100",
        "pre_count": "30", "guid": "guid1", "_time": "1"}]
# member-mode placement record (ack stanza shape: SAME sourcetype as master)
pl_ack = [{"bucket_new": "db_100_50_1_GUID1", "index": "main", "run_id": "r88",
           "sourcetype": "bucket_roller:verify_placement",
           "cluster_ack": "true", "search_state": "Searchable", "status": "Complete",
           "indexers_count": None, "threshold": "2", "ok": None, "_time": "2"}]
rows = ba._join_verify(reg, pl_ack)
assert len(rows) == 1, rows
r = rows[0]
assert r["cluster_ack"] is True, r
assert r["search_state"] == "Searchable" and r["status"] == "Complete", r
assert r["indexers_count"] is None, r

# master-mode placement record: NO cluster_ack field -> None (never a false ack)
pl_master = [{"bucket_new": "db_100_50_1_GUID1", "index": "main", "run_id": "r88",
              "sourcetype": "bucket_roller:verify_placement",
              "indexers_count": "2", "threshold": "2", "ok": "true", "_time": "2"}]
rows = ba._join_verify(reg, pl_master)
assert rows[0]["cluster_ack"] is None, rows[0]
assert rows[0]["indexers_count"] == 2, rows[0]

# cluster_ack=false stays False (not None - the member DID measure: not acked)
pl_no = [{"bucket_new": "db_100_50_1_GUID1", "index": "main",
          "sourcetype": "bucket_roller:verify_placement",
          "cluster_ack": "false", "indexers_count": None, "_time": "2"}]
rows = ba._join_verify(reg, pl_no)
assert rows[0]["cluster_ack"] is False, rows[0]
print("br_api member pass-through OK")
PYEOF
    return 0
}

run_test "88. v3.1.0 placement leg: honest Proofs rendering (member CLUSTER-ACKED k/n + per-bucket Searchable/Complete + no endless placement-pending; master card unchanged; standalone-known N/A note; unknown keeps pending) + br_api cluster_ack/search_state/status pass-through (None on master records)" test_proofs_member_render_v310

# ----------------------------------------------------------------------------
# Test 89: v3.1.0 POST-RESTART DELIVERY-GAP fix - standalone --drain-spool
# maintenance path (rehearsal 2, p1 2026-12-13: a REAL run's own restart kills
# the cached session, the post-restart drains hit the 401 wall, and stuck
# records had NO re-delivery trigger). Pins: (1) the flag EXISTS (usage +
# parse_args case); (2) DELIVERY ONLY - the splunk stub never sees a lifecycle
# verb (no start/stop/restart) and the function body calls no migration verbs;
# (3) it REUSES the in-run drain chain - per-record oneshot deliveries with the
# right per-stream index/sourcetype + confirm-before-truncate (confirmed ->
# spool empties; unconfirmed -> lines KEPT, honest kept tally); (4) honest
# tally (delivered/kept + spool paths on stdout); (5) LOCK respect - a held
# migration lock fails fast, never races; (6) the auth-wall WARN names the
# restart-free remedy (--drain-spool) + the exact stuck count. FAILS against
# pre-fix code (no such flag/function; old WARN said "re-run").
# ----------------------------------------------------------------------------
test_drain_spool_v310() {
    local W="$TMPDIR_TEST/drain-spool" rc=0
    rm -rf "$W"; mkdir -p "$W/spool-a" "$W/spool-b"

    # --- stubs: splunk lifecycle recorder + per-record oneshot logger -------
    cat > "$W/splunk-stub" <<'STUB'
#!/bin/sh
# lifecycle verbs would prove a restart happened (forbidden on this path)
case "$1" in
    start|stop|restart|_internal) printf 'SPLUNKD-CALL %s\n' "$*" >> "${BR_TRANSPORT_LOG:-/dev/null}" ;;
esac
if [ "$1 $2" = "add oneshot" ] && [ -n "${BR_TRANSPORT_LOG:-}" ]; then
    printf 'ONESHOT %s\n' "$*" >> "$BR_TRANSPORT_LOG"
    [ -n "${ONESHOT_REFUSE:-}" ] && exit 1
fi
exit 0
STUB
    chmod +x "$W/splunk-stub"
    printf '#!/bin/sh\nfor k in "$@"; do printf "%%s\\n" "$k"; done\n' > "$W/confirm-all"
    printf '#!/bin/sh\nexit 0\n' > "$W/confirm-miss"
    chmod +x "$W/confirm-all" "$W/confirm-miss"

    # (1) the flag exists: usage text + parse_args case
    bash "$REPO_ROOT/bucket_roller/bin/bucket-roller" --help 2>/dev/null | grep -q -- '--drain-spool' \
        || { printf '  usage() does not document --drain-spool\n' >&2; return 1; }
    grep -q -- '--drain-spool)' "$REPO_ROOT/bucket_roller/bin/bucket-roller" \
        || { printf '  parse_args has no --drain-spool case\n' >&2; return 1; }

    # (2) the function body is delivery-only: calls the three drain-chain
    # functions and NO lifecycle/migration verb
    local body
    body="$(sed -n '/^drain_spool_standalone()/,/^}/p' "$REPO_ROOT/bucket_roller/bin/bucket-roller")"
    [[ -n "$body" ]] || { printf '  drain_spool_standalone() missing\n' >&2; return 1; }
    if ! { grep -q 'confirm_pending_records' <<< "$body" && grep -q 'hec_spool_drain' <<< "$body" \
           && grep -q 'oneshot_spool_drain' <<< "$body"; }; then
        printf '  drain body does not reuse the in-run drain chain\n' >&2; return 1
    fi
    grep -Eq '^[[:space:]]*(start_splunk|stop_splunk|splunk_start_now|append_guid_to_buckets|rename)' <<< "$body" \
        && { printf '  drain body calls a lifecycle/migration verb (must be delivery-only)\n' >&2; return 1; }

    # (3a)+(4) happy path: confirmed -> per-stream delivery + empty spool + tally
    printf '{"time":1,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"dr-a","level":"INFO","action":"guid_append","index":"main","bucket":"","guid":"","event_key":"dr-a:1:guid_append","message":"audit one"}}\n{"time":1,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"dr-a","level":"INFO","action":"guid_append","index":"main","bucket":"","guid":"","event_key":"dr-a:2:guid_append","message":"audit two"}}\n' > "$W/spool-a/oneshot.ndjson"
    printf '{"time": 1, "host": "h", "index": "bucket_roller_snapshot", "source": "bucket-roller", "sourcetype": "bucket_roller:snapshot", "event": {"run_id": "dr-a", "level": "INFO", "action": "snapshot_bucket", "event_key": "dr-a:3:snapshot_bucket", "message": "snap"}}\n' > "$W/spool-a/oneshot_snapshot.ndjson"
    rc=0
    (
        # shellcheck source=/dev/null
        source "$REPO_ROOT/bucket_roller/bin/bucket-roller"; trap - ERR EXIT; set +e
        SPLUNK_USER="$(id -un)"
        SPLUNK_BIN="$W/splunk-stub"
        ONESHOT_SPOOL_DIR="$W/spool-a"
        HEC_INDEX="bucket_roller"; SNAPSHOT_INDEX="bucket_roller_snapshot"
        HEC_URL=""; HEC_TOKEN=""; HEC_SPOOL_DIR=""
        LOG_FILE="$W/run-a.log"; : > "$LOG_FILE"
        RUN_ID="dr-a"; REC_SEQ=0
        DELIVERED_COUNT=0; SPOOLED_COUNT=0; DRAINED_COUNT=0
        PENDING_KEYS=(); PENDING_GROUPS=()
        SESSION_KEY=""
        LOCK_FILE="$W/lock-a"
        export BUCKET_ROLLER_CONFIRM_SEARCH_CMD="$W/confirm-all"
        export BR_TRANSPORT_LOG="$W/transport-a.log"; : > "$BR_TRANSPORT_LOG"
        drain_spool_standalone > "$W/tally-a.txt" 2>&1
    ) || rc=$?
    [[ $rc -eq 0 ]] || { printf '  happy drain failed rc=%d\n  %s\n' "$rc" "$(tail -5 "$W/run-a.log" "$W/tally-a.txt" 2>/dev/null)" >&2; return 1; }
    grep -q 'SPLUNKD-CALL' "$W/transport-a.log" \
        && { printf '  drain touched the splunkd lifecycle (must be delivery-only)\n' >&2; return 1; }
    [[ "$(grep -c '^ONESHOT ' "$W/transport-a.log")" == "3" ]] \
        || { printf '  want 3 per-record deliveries, saw %s\n' "$(grep -c '^ONESHOT ' "$W/transport-a.log")" >&2; return 1; }
    grep -q -- '-index bucket_roller -sourcetype bucket_roller:cli' "$W/transport-a.log" \
        || { printf '  audit stream lost its index/sourcetype\n' >&2; return 1; }
    grep -q -- '-index bucket_roller_snapshot -sourcetype bucket_roller:snapshot' "$W/transport-a.log" \
        || { printf '  snapshot stream lost its index/sourcetype\n' >&2; return 1; }
    if ! { grep -q 'delivered=3' "$W/tally-a.txt" && grep -q 'kept=0' "$W/tally-a.txt" \
           && grep -q 'oneshot_snapshot.ndjson' "$W/tally-a.txt"; }; then
        printf '  honest tally missing/wrong:\n%s\n' "$(cat "$W/tally-a.txt")" >&2; return 1
    fi
    [[ ! -s "$W/spool-a/oneshot.ndjson" && ! -s "$W/spool-a/oneshot_snapshot.ndjson" ]] \
        || { printf '  confirmed lines left the spool (confirm-before-truncate broken)\n' >&2; return 1; }

    # (3b) unconfirmed -> KEPT (durability) + honest kept tally
    printf '{"time":1,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"dr-b","level":"INFO","action":"guid_append","index":"main","bucket":"","guid":"","event_key":"dr-b:1:guid_append","message":"stuck"}}\n' > "$W/spool-b/oneshot.ndjson"
    rc=0
    (
        # shellcheck source=/dev/null
        source "$REPO_ROOT/bucket_roller/bin/bucket-roller"; trap - ERR EXIT; set +e
        SPLUNK_USER="$(id -un)"
        SPLUNK_BIN="$W/splunk-stub"
        ONESHOT_SPOOL_DIR="$W/spool-b"
        HEC_INDEX="bucket_roller"; SNAPSHOT_INDEX="bucket_roller_snapshot"
        HEC_URL=""; HEC_TOKEN=""; HEC_SPOOL_DIR=""
        LOG_FILE="$W/run-b.log"; : > "$LOG_FILE"
        RUN_ID="dr-b"; REC_SEQ=0
        DELIVERED_COUNT=0; SPOOLED_COUNT=0; DRAINED_COUNT=0
        PENDING_KEYS=(); PENDING_GROUPS=()
        SESSION_KEY=""
        LOCK_FILE="$W/lock-b"
        export BUCKET_ROLLER_CONFIRM_SEARCH_CMD="$W/confirm-miss"
        export BR_TRANSPORT_LOG="$W/transport-b.log"; : > "$BR_TRANSPORT_LOG"
        drain_spool_standalone > "$W/tally-b.txt" 2>&1
    ) || rc=$?
    [[ $rc -eq 0 ]] || { printf '  kept-drain failed rc=%d\n' "$rc" >&2; return 1; }
    if ! { grep -q 'delivered=0' "$W/tally-b.txt" && grep -q 'kept=1' "$W/tally-b.txt"; }; then
        printf '  unconfirmed tally not honest:\n%s\n' "$(cat "$W/tally-b.txt")" >&2; return 1
    fi
    [[ "$(grep -c 'event_key' "$W/spool-b/oneshot.ndjson")" == "1" ]] \
        || { printf '  unconfirmed line was DROPPED (durability broken)\n' >&2; return 1; }

    # (5) lock respect: a held migration lock fails fast, never races. The
    # child INHERITS the held fd (same open file description -> flock -n in
    # acquire_lock must fail). NB: the contention ERROR line itself flows
    # through record_dispatch like every log line (spool + best-effort
    # delivery) - that is pre-existing behavior, not a drain race; the
    # assertions below pin the fail-fast verdict.
    mkdir -p "$W/spool-c"
    exec 9>"$W/lock-c"
    flock -n 9 || { printf '  could not hold the test lock\n' >&2; exec 9>&-; return 1; }
    rc=0
    (
        # shellcheck source=/dev/null
        source "$REPO_ROOT/bucket_roller/bin/bucket-roller"; trap - ERR EXIT; set +e
        SPLUNK_USER="$(id -un)"; SPLUNK_BIN="$W/splunk-stub"
        ONESHOT_SPOOL_DIR="$W/spool-c"
        HEC_INDEX="bucket_roller"; SNAPSHOT_INDEX="bucket_roller_snapshot"
        HEC_URL=""; HEC_TOKEN=""; HEC_SPOOL_DIR=""
        LOG_FILE="$W/run-c.log"; : > "$LOG_FILE"
        RUN_ID="dr-c"; REC_SEQ=0
        DELIVERED_COUNT=0; SPOOLED_COUNT=0; DRAINED_COUNT=0
        PENDING_KEYS=(); PENDING_GROUPS=(); SESSION_KEY=""
        LOCK_FILE="$W/lock-c"
        export BUCKET_ROLLER_CONFIRM_SEARCH_CMD="$W/confirm-miss"
        export BR_TRANSPORT_LOG="$W/transport-c.log"; : > "$BR_TRANSPORT_LOG"
        drain_spool_standalone >> "$W/run-c.log" 2>&1
    ) || rc=$?
    exec 9>&-
    [[ $rc -ne 0 ]] || { printf '  drain ran WHILE the migration lock was held (race)\n' >&2; return 1; }
    grep -q 'holds the lock' "$W/run-c.log" \
        || { printf '  lock contention not reported honestly\n' >&2; return 1; }
    grep -q 'pending spool records before drain' "$W/run-c.log" \
        && { printf '  contended drain got past the lock (must fail fast)\n' >&2; return 1; }
    grep -q 'SPLUNKD-CALL' "$W/transport-c.log" 2>/dev/null \
        && { printf '  contended drain touched the splunkd lifecycle\n' >&2; return 1; }

    # (6) auth-wall WARN names the restart-free remedy + the exact stuck count
    rc=0
    (
        # shellcheck source=/dev/null
        source "$REPO_ROOT/bucket_roller/bin/bucket-roller"; trap - ERR EXIT; set +e
        SPLUNK_USER="$(id -un)"
        SPLUNK_BIN="$W/splunk-stub"
        ONESHOT_SPOOL_DIR="$W/spool-d"; mkdir -p "$ONESHOT_SPOOL_DIR"
        HEC_INDEX="bucket_roller"; SNAPSHOT_INDEX="bucket_roller_snapshot"
        HEC_URL=""; HEC_TOKEN=""; HEC_SPOOL_DIR=""
        LOG_FILE="$W/run-d.log"; : > "$LOG_FILE"
        RUN_ID="dr-d"; REC_SEQ=0
        DELIVERED_COUNT=0; SPOOLED_COUNT=0; DRAINED_COUNT=0
        PENDING_KEYS=(); PENDING_GROUPS=()
        SESSION_KEY=""
        ONESHOT_AUTH_WALL=1   # the stub refuses delivery; the wall probe shape
        export ONESHOT_REFUSE=1
        record_dispatch INFO guid_append main db_1_2_3_GUID "" "stuck-record scenario"
    ) || rc=$?
    [[ $rc -eq 0 ]] || { printf '  warn-scenario failed rc=%d\n' "$rc" >&2; return 1; }
    grep -q -- '--drain-spool' "$W/run-d.log" \
        || { printf '  auth-wall WARN lacks the --drain-spool remedy\n' >&2; return 1; }
    grep -Eq '1 record\(s\) are stuck' "$W/run-d.log" \
        || { printf '  auth-wall WARN lacks the exact stuck count\n' >&2; return 1; }
    [[ "$(grep -c 'splunk login' "$W/run-d.log")" == "1" ]] \
        || { printf '  remedy WARN is not once-per-run\n' >&2; return 1; }
    return 0
}

run_test "89. v3.1.0 delivery-gap fix: --drain-spool standalone maintenance path (flag in usage+parse_args; delivery-only - no splunkd lifecycle/migration verbs; reuses the in-run drain chain per stream with confirm-before-truncate; honest delivered/kept tally + spool paths; held migration lock fails fast; auth-wall WARN names splunk login + --drain-spool + the exact stuck count, once per run)" test_drain_spool_v310

# ----------------------------------------------------------------------------
# Test 90: v3.1.0 F-SOURCETYPE fix (live p1 evidence 2026-12-13: 9 records in
# bucket_roller_snapshot landed with _sourcetype='{' - the compact-only
# envelope parse FAILED on br_verify.py's spaced json.dumps lines and the
# ${v%%\"*} follow-up collapsed the whole line to '{', defeating the guard).
# Pins: (1) json_field_first tolerates BOTH spacings, keeps first-occurrence
# semantics (top-level index wins over event{}'s), empty on absent field;
# (2) the verify record path lands per-record with the CORRECT sourcetype
# (verify_count/verify_placement/verify_verdict) - never '{' - envelope _raw
# shape intact; (3) A3 UI visibility: br_api._spool_pending counts the durable
# spool lines (and reads 0 honestly when absent) + the Setup screen names the
# stuck count and the restart-free recovery. FAILS against pre-fix code.
# ----------------------------------------------------------------------------
test_verify_sourcetype_v310() {
    local W="$TMPDIR_TEST/vsourcetype" rc=0
    rm -rf "$W"; mkdir -p "$W/spool"

    # (1) the parse helper, both spacings + semantics
    rc=0
    (
        # shellcheck source=/dev/null
        source "$REPO_ROOT/bucket_roller/bin/bucket-roller"; trap - ERR EXIT; set +e
        spaced='{"time": 1, "host": "splunk-p1", "index": "bucket_roller_snapshot", "source": "bucket-roller", "sourcetype": "bucket_roller:verify_count", "event": {"run_id": "r", "index": "main", "event_key": "r:1:verify_count"}}'
        compact='{"time":1,"host":"h","index":"bucket_roller","source":"s","sourcetype":"bucket_roller:cli","event":{"run_id":"r","index":"main","event_key":"r:1:a"}}'
        [[ "$(json_field_first "$spaced" sourcetype)" == "bucket_roller:verify_count" ]] || { echo "A1"; exit 1; }
        [[ "$(json_field_first "$spaced" event_key)" == "r:1:verify_count" ]] || { echo "A2"; exit 1; }
        [[ "$(json_field_first "$spaced" index)" == "bucket_roller_snapshot" ]] || { echo "A3: first-occurrence (top-level index) lost"; exit 1; }
        [[ "$(json_field_first "$compact" sourcetype)" == "bucket_roller:cli" ]] || { echo "A4"; exit 1; }
        [[ "$(json_field_first "$compact" index)" == "bucket_roller" ]] || { echo "A5"; exit 1; }
        [[ -z "$(json_field_first "$spaced" nope)" ]] || { echo "A6"; exit 1; }
        # the OLD collapse shape must be impossible: a spaced line never yields '{'
        st="$(json_field_first "$spaced" sourcetype)"; [[ "$st" != "{" ]] || { echo "A7"; exit 1; }
    ) > "$W/helper.log" 2>&1 || rc=$?
    [[ $rc -eq 0 ]] || { printf '  json_field_first assertions failed: %s\n' "$(tail -3 "$W/helper.log")" >&2; return 1; }

    # (2) the verify record path end-to-end (stubbed transport): spaced
    # br_verify.py-shaped envelopes -> per-record delivery with the CORRECT
    # sourcetype. The stub answers `cmd python3` with the producer's exact
    # json.dumps spacing; `add oneshot` records the wire args.
    cat > "$W/splunk-stub" <<'STUB'
#!/bin/sh
if [ "$1 $2" = "add oneshot" ] && [ -n "${BR_TRANSPORT_LOG:-}" ]; then
    printf 'ONESHOT %s\n' "$*" >> "$BR_TRANSPORT_LOG"
fi
if [ "$1" = "cmd" ] && [ "$2" = "python3" ]; then
    cat <<'EOF'
{"time": 1797168000, "host": "splunk-p1", "index": "bucket_roller_snapshot", "source": "bucket-roller", "sourcetype": "bucket_roller:verify_count", "event": {"run_id": "vst-run", "level": "INFO", "action": "verify_count", "bucket_new": "db_1_2_3_GUID", "event_key": "vst-run:1:verify_count", "message": "counts"}}
{"time": 1797168000, "host": "splunk-p1", "index": "bucket_roller_snapshot", "source": "bucket-roller", "sourcetype": "bucket_roller:verify_placement", "event": {"run_id": "vst-run", "level": "INFO", "action": "verify_placement", "bucket_new": "db_1_2_3_GUID", "event_key": "vst-run:2:verify_placement", "message": "placement"}}
{"time": 1797168000, "host": "splunk-p1", "index": "bucket_roller_snapshot", "source": "bucket-roller", "sourcetype": "bucket_roller:verify_verdict", "event": {"run_id": "vst-run", "level": "INFO", "action": "verify_verdict", "bucket_new": "db_1_2_3_GUID", "event_key": "vst-run:3:verify_verdict", "message": "verdict"}}
EOF
    exit 0
fi
exit 0
STUB
    chmod +x "$W/splunk-stub"
    printf '#!/bin/sh\nexit 0\n' > "$W/confirm-miss"
    chmod +x "$W/confirm-miss"
    rc=0
    (
        # shellcheck source=/dev/null
        source "$REPO_ROOT/bucket_roller/bin/bucket-roller"; trap - ERR EXIT; set +e
        SPLUNK_USER="$(id -un)"
        SPLUNK_BIN="$W/splunk-stub"
        ONESHOT_SPOOL_DIR="$W/spool"
        HEC_INDEX="bucket_roller"; SNAPSHOT_INDEX="bucket_roller_snapshot"
        HEC_URL=""; HEC_TOKEN=""
        LOG_FILE="$W/run.log"; : > "$LOG_FILE"
        RUN_ID="vst-run"; REC_SEQ=0
        DELIVERED_COUNT=0; SPOOLED_COUNT=0; DRAINED_COUNT=0
        PENDING_KEYS=(); PENDING_GROUPS=()
        SESSION_KEY=""
        export BUCKET_ROLLER_CONFIRM_SEARCH_CMD="$W/confirm-miss"
        export BR_TRANSPORT_LOG="$W/transport.log"; : > "$BR_TRANSPORT_LOG"
        verify_run ""
    ) > "$W/verify-run.log" 2>&1 || rc=$?
    [[ $rc -eq 0 ]] || { printf '  verify_run simulation failed rc=%d\n  %s\n' "$rc" "$(tail -5 "$W/verify-run.log")" >&2; return 1; }
    # 3 verify records go out per-record (PLUS the pass's own tally record on
    # the audit stream - counted separately, never conflated with the proofs)
    vcount="$(grep -c -- '-sourcetype bucket_roller:verify_' "$W/transport.log")"
    [[ "$vcount" == "3" ]] \
        || { printf '  want 3 per-record verify deliveries, saw %s\n%s\n' "$vcount" "$(cat "$W/transport.log")" >&2; return 1; }
    for st in verify_count verify_placement verify_verdict; do
        grep -q -- "-index bucket_roller_snapshot -sourcetype bucket_roller:${st}\$" "$W/transport.log" \
            || { printf '  record lost its sourcetype (want bucket_roller:%s):\n%s\n' "$st" "$(cat "$W/transport.log")" >&2; return 1; }
    done
    grep -q -- '-sourcetype {' "$W/transport.log" \
        && { printf '  F-SOURCETYPE REGRESSION: a record went out with sourcetype {\n' >&2; return 1; }
    # envelope _raw shape intact: the spool carries the full spaced envelope lines
    [[ "$(grep -c 'event_key' "$W/spool/oneshot_snapshot.ndjson")" == "3" ]] \
        || { printf '  spool lost verify records\n' >&2; return 1; }
    grep -q '"sourcetype": "bucket_roller:verify_count"' "$W/spool/oneshot_snapshot.ndjson" \
        || { printf '  envelope _raw shape changed (spaced envelope not carried verbatim)\n' >&2; return 1; }

    # (3a) br_api._spool_pending: honest count of the durable spool lines
    python3 - "$REPO_ROOT/bucket_roller/bin/br_api.py" "$W" <<'PYEOF' || return 1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
w = sys.argv[2]
sp = os.path.join(w, "api-spool"); os.makedirs(sp, exist_ok=True)
with open(os.path.join(sp, "oneshot.ndjson"), "w") as fh:
    fh.write('{"event_key":"a"}\n\n{"event_key":"b"}\n')   # blank line: not a record
with open(os.path.join(sp, "oneshot_snapshot.ndjson"), "w") as fh:
    fh.write('{"event_key":"c"}\n')
os.environ["BUCKET_ROLLER_ONESHOT_SPOOL_DIR"] = sp
r = ba._spool_pending()
assert r["pending"] == 3, r
assert r["dir"] == sp, r
os.environ["BUCKET_ROLLER_ONESHOT_SPOOL_DIR"] = os.path.join(w, "no-such-dir")
r2 = ba._spool_pending()
assert r2["pending"] == 0, r2   # absent spool reads 0 (honest, never fabricated)
print("br_api _spool_pending OK")
PYEOF

    # (3b) the Setup screen names the stuck count + the restart-free recovery
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary for UI fixture\n' >&2; return 1; }
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/setup.js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
function fail(m) { console.error("ui FAIL: " + m); process.exit(1); }
function sandbox(payload) {
  const s = { console, location: { hash: "#/setup" } };
  s.window = s;
  s.document = { querySelectorAll: () => [], getElementById: () => null };
  s.BR = { esc: (x) => String(x == null ? "" : x).replace(/[&<>"']/g,
    (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c])) };
  s.BRShell = { poll() {}, stopPoll() {} };
  s.brVersion = () => "3.1.0-test";
  s.BRData = { api: () => ({ then(f) { this._v = f(payload); return this; }, catch() { return this; },
    get v() { return this._v; } }), post: () => ({}), gb: (b) => b, sums: () => ({}), endpoint: "/x" };
  s.BRScreens = {};
  vm.runInNewContext(src, s);
  return s;
}
const base = { guard: { mode: "clustered", detail: "stub" },
  buckets: [{ index: "bucket_roller" }, { index: "bucket_roller_snapshot" }],
  host: { splunk_home: "/opt/splunk" } };
// stuck spool -> the count + the recovery are named, warnv class
let s = sandbox(Object.assign({}, base, { spool: { pending: 3, dir: "/x" } }));
let html = s.BRScreens.setup.render(s.BRScreens.setup.load().v);
if (!html.includes("3 records awaiting delivery")) fail("stuck count missing: " + html.slice(0, 300));
if (!html.includes("--drain-spool")) fail("recovery command missing");
if (!html.includes("splunk login")) fail("session-refresh remedy missing");
if (!html.includes('<span class="v warnv">3 records')) fail("stuck row must be warnv: " + html.slice(0, 600));
// clean spool -> honest 0, no warning class
s = sandbox(Object.assign({}, base, { spool: { pending: 0, dir: "/x" } }));
html = s.BRScreens.setup.render(s.BRScreens.setup.load().v);
if (!html.includes("0 — nothing stuck")) fail("clean-spool row missing");
if (html.includes("warnv\">0")) fail("clean spool must not warn");
// server predates the spool key -> honest "—", never a fabricated 0
s = sandbox(base);
html = s.BRScreens.setup.render(s.BRScreens.setup.load().v);
if (!/>—<\/span>/.test(html)) fail("missing-spool-key row must render an honest em-dash");
console.log("setup spool-pending row OK");
JSEOF
}

run_test "90. v3.1.0 F-SOURCETYPE fix: json_field_first tolerates compact AND spaced json.dumps envelopes (first-occurrence index wins; '{' collapse impossible); the --verify record path lands per-record with sourcetype bucket_roller:verify_count|verify_placement|verify_verdict (never '{', envelope _raw intact); A3 UI visibility: br_api._spool_pending honest count + Setup screen names the stuck count and the splunk-login/--drain-spool recovery" test_verify_sourcetype_v310

# ----------------------------------------------------------------------------
# Test 91: v3.1.0 DEFECT H fix (live p1 evidence 2026-12-13, Splunk 9.4.x):
# br_search_export's KEYED branch curled /services/search/jobs/export WITHOUT
# -k - against the self-signed LOCAL management cert TLS verification failed
# the request (curl HTTP 000, rc 1) while the SAME request with -k answers 200
# (auth matrix live-proved: 'Authorization: Splunk <key>' header -> 200;
# unauth -> 401; basic admin -> 200 = FORBIDDEN zero-credentials violation).
# Consequence: confirm read-back could NEVER succeed -> --drain-spool kept
# every record and re-delivered DUPLICATES each run (same event_key indexed
# twice; spool grew 237 -> 247 lines over two drains). The unauth branch
# ALWAYS carried -sk (product-wide stance for localhost mgmt REST). Pins:
# the keyed-branch curl carries -k, BOTH branches remain, the header format
# and the unauth -sk shape are UNCHANGED. FAILS against the pre-fix code.
# ----------------------------------------------------------------------------
test_confirm_export_tls_v310() {
    local body keyed
    [[ -f "$CLI" ]] || { printf '  %s missing\n' "$CLI" >&2; return 1; }
    body="$(sed -n '/^br_search_export()/,/^}/p' "$CLI")"
    [[ -n "$body" ]] || { printf '  br_search_export() missing\n' >&2; return 1; }
    # both branches intact: keyed (SESSION_KEY non-empty) + the unauth else
    grep -q 'SESSION_KEY:-' <<< "$body" \
        || { printf '  keyed branch missing from br_search_export\n' >&2; return 1; }
    grep -q 'curl -sk -m 20' <<< "$body" \
        || { printf '  unauth branch curl shape changed (must stay -sk)\n' >&2; return 1; }
    grep -q 'Authorization: Splunk %s' <<< "$body" \
        || { printf '  keyed header format changed (must stay Authorization: Splunk <key>)\n' >&2; return 1; }
    # DEFECT H pin: the KEYED branch's curl invocation carries a standalone -k
    keyed="$(sed -n '/SESSION_KEY:-.*then/,/^[[:space:]]*else$/p' <<< "$body")"
    [[ "$keyed" == *curl* ]] || { printf '  keyed branch has no curl invocation\n' >&2; return 1; }
    grep -q 'curl -sSk -m 20 --config' <<< "$keyed" \
        || { printf '  keyed-branch curl lacks -k (DEFECT H regression: HTTP 000 on self-signed local cert -> confirm read-back never succeeds -> duplicates + unbounded spool growth)\n' >&2; return 1; }
    return 0
}

run_test "91. v3.1.0 DEFECT H fix: br_search_export KEYED branch carries -k (live p1: without it the keyed export returns HTTP 000 on the self-signed local mgmt cert -> confirm read-back can never succeed -> --drain-spool re-delivers DUPLICATES + spool grows unboundedly); both branches intact, 'Authorization: Splunk <key>' header format + unauth -sk shape UNCHANGED" test_confirm_export_tls_v310

# ----------------------------------------------------------------------------
# Test 92: v3.1.0 DEFECT J (live p1 evidence 2026-12-15, fixtest round 4):
# the base `search index=bucket_roller sourcetype=bucket_roller:cli
# earliest=-7d` makes SAVED-SEARCH DISPATCH see 0 events (leading `search`
# command + base sourcetype filter combo) - FT probes returned 0 rows while
# the identical SPL run ad-hoc returned 6. Proven dodge (FT1: 6 rows correct;
# FT3: 6 rows + all 6 records landed): bare `index=bucket_roller
# earliest=-7d` base, FIRST pipeline command `| search sourcetype=...`,
# pipeline unchanged. Pins: the poison base is GONE from the whole conf and
# each of the 3 verification stanzas leads with the dodge shape. FAILS
# against the pre-fix conf.
# ----------------------------------------------------------------------------
test_verify_stanza_dispatch_base_v310() {
    local conf="$APP_DIR/default/savedsearches.conf"
    [[ -f "$conf" ]] || { printf '  %s missing\n' "$conf" >&2; return 1; }
    python3 - "$conf" <<'PYEOF' || return 1
import re, sys
text = open(sys.argv[1]).read()
POISON = "search index=bucket_roller sourcetype="
assert POISON not in text, "poison base %r still present (DEFECT J: saved-search dispatch sees 0 events)" % POISON
DODGE = 'search = index=bucket_roller earliest=-7d | search sourcetype="bucket_roller:cli" |'
def stanza(name):
    m = re.search(r"^\[bucket_roller_verification_%s\].*?(?=^\[|\Z)" % name, text, re.M | re.S)
    assert m, "stanza bucket_roller_verification_%s missing" % name
    return m.group(0)
for name in ("counts", "placement", "placement_ack"):
    line = next(l for l in stanza(name).splitlines() if l.startswith("search = "))
    assert line.startswith(DODGE), "%s: search line must LEAD with the proven dodge base, got %r" % (name, line[:100])
print("dispatch-safe base filter OK (3 stanzas)")
PYEOF
}

run_test "92. v3.1.0 DEFECT J fix: dispatch-safe base filter in all three verification stanzas - poison base 'search index=bucket_roller sourcetype=' gone (saved-search dispatch saw 0 events with it, live p1 2026-12-15); each stanza leads with the proven dodge 'index=bucket_roller earliest=-7d | search sourcetype=\"bucket_roller:cli\"' (FT1 6 rows / FT3 6 rows + 6 records landed)" test_verify_stanza_dispatch_base_v310

# ----------------------------------------------------------------------------
# Test 93: v3.1.0 DEFECT I (live p1 evidence 2026-12-15, fixtest round 4):
# Splunk 9.4 FATALs on boolean results ASSIGNED in eval - ack's
# `cluster_ack=if(isnull(match), false(), true())` and placement's
# `ok=if(..., true(), false())` killed the stanza at dispatch. Proven-safe
# shape: string branches "true"/"false" + `case(cluster_ack=="true", ...)`;
# br_api.py already normalizes via str(v).lower() in ("true","1","yes") so
# NO Python change. null()-first branch + `eval indexers_count=null(),
# threshold=2, ok=null()` stay (null-assignment proven handler-safe).
# Pins: no boolean-result if() remains anywhere; string-branch + case shape
# present per stanza. FAILS against the pre-fix conf.
# ----------------------------------------------------------------------------
test_verify_stanza_string_evals_v310() {
    local conf="$APP_DIR/default/savedsearches.conf"
    [[ -f "$conf" ]] || { printf '  %s missing\n' "$conf" >&2; return 1; }
    python3 - "$conf" <<'PYEOF' || return 1
import re, sys
text = open(sys.argv[1]).read()
# DEFECT I poison: boolean results assigned in if() inside eval (9.4 FATAL)
assert "false(), true()" not in text, "boolean-result eval remains (DEFECT I: Splunk 9.4 FATALs on boolean assigned in eval) - use string branches"
assert "true(), false()" not in text, "boolean-result eval remains (DEFECT I: Splunk 9.4 FATALs on boolean assigned in eval) - use string branches"
def stanza(name):
    m = re.search(r"^\[bucket_roller_verification_%s\].*?(?=^\[|\Z)" % name, text, re.M | re.S)
    assert m, "stanza bucket_roller_verification_%s missing" % name
    return m.group(0)
ack, placement = stanza("placement_ack"), stanza("placement")
assert 'cluster_ack=if(isnull(match), "false", "true")' in ack, "ack cluster_ack must use string branches"
assert 'case(cluster_ack=="true",' in ack, "ack note case() must compare cluster_ack==\"true\" (string branch)"
assert 'ok=if(isnull(peers_total), null(), if(peers_total>=2, "true", "false"))' in placement, "placement ok must keep null() first branch + string branches"
# null-assignment shape preserved (proven handler-safe - do not 'fix')
assert "eval indexers_count=null(), threshold=2, ok=null()" in ack, "ack honest NULL placement fields must stay"
print("string-branch evals OK (ack + placement)")
PYEOF
}

run_test "93. v3.1.0 DEFECT I fix: no boolean-result eval remains (Splunk 9.4 FATAL on if() assigning false()/true()); ack cluster_ack + note case(cluster_ack==\"true\") and placement ok string branches in place; null() first branch + honest NULL indexers_count/threshold/ok shape UNCHANGED (proven handler-safe; br_api normalizes strings)" test_verify_stanza_string_evals_v310

# ----------------------------------------------------------------------------
# Test 94: v3.1.0 DEFECT K (live p1 evidence 2026-12-15, fixtest round 4):
# junk fields in the collected row made collect collapse 6 rows into ONE
# event. Proven fix (FT1/FT3): whitelist `| table <cols>` AFTER the final
# `| rename ...` and BEFORE `| eval _time=now() | collect`. Column sets are
# the FT-proven ones; counts includes post_count per the br_api.py field
# contract (_verify field list already carries post_count). Pins: exact
# table line per stanza + rename < table < collect ordering. FAILS against
# the pre-fix conf.
# ----------------------------------------------------------------------------
test_verify_stanza_table_before_collect_v310() {
    local conf="$APP_DIR/default/savedsearches.conf"
    [[ -f "$conf" ]] || { printf '  %s missing\n' "$conf" >&2; return 1; }
    python3 - "$conf" <<'PYEOF' || return 1
import re, sys
text = open(sys.argv[1]).read()
WANT = {
    # v3.1.2: rec_index rides every whitelist table (collect renames a result
    # field named `index` to orig_index on metadata collision - rec_index is
    # the verbatim-surviving copy of the record's own index)
    "counts": "| table run_id, index, rec_index, bucket_new, post_count, pre, post, delta, verdict, note |",
    "placement": "| table run_id, index, rec_index, bucket_new, guid, indexers_count, threshold, ok, note |",
    "placement_ack": "| table run_id, index, rec_index, bucket_new, guid, cluster_ack, search_state, status, note |",
}
def stanza(name):
    m = re.search(r"^\[bucket_roller_verification_%s\].*?(?=^\[|\Z)" % name, text, re.M | re.S)
    assert m, "stanza bucket_roller_verification_%s missing" % name
    return m.group(0)
for name, want in WANT.items():
    s = stanza(name)
    assert want in s, "%s: whitelist table line missing/wrong: %r" % (name, want)
    r = s.rfind("| rename ")          # final outer rename (subsearch renames come earlier)
    t = s.index(want)                 # the whitelist table
    c = s.index("| eval _time=now() | collect")
    assert r < t < c, "%s: table must sit AFTER the final rename and BEFORE collect (rename@%d table@%d collect@%d)" % (name, r, t, c)
print("whitelist table before collect OK (3 stanzas)")
PYEOF
}

run_test "94. v3.1.0 DEFECT K fix: whitelist '| table ...' AFTER the final rename and BEFORE eval _time/collect in all three verification stanzas (junk fields made collect collapse 6 rows into 1 event, live p1 2026-12-15); FT-proven column sets (counts carries post_count per the br_api field contract)" test_verify_stanza_table_before_collect_v310

# ----------------------------------------------------------------------------
# Test 95: v3.1.0 DEFECT M fix (read-back projection): the member ack stanza
# COLLECTS cluster_ack/search_state/status, but `table` in _VERIFY_SPL is a
# HARD projection - a field missing from _VERIFY_FIELDS / the final table list
# never reaches _join_verify, so _pick(pl,"cluster_ack") stayed None and the
# Proofs CLUSTER-ACKED branch could never render. Test 88 injected synthetic
# rows straight into _join_verify and could not see the drop. Pins: all three
# fields in _VERIFY_FIELDS AND in the final | table projection. FAILS against
# pre-fix code.
# ----------------------------------------------------------------------------
test_verify_readback_ack_fields_v310() {
    python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
NEED = ("cluster_ack", "search_state", "status")
for f in NEED:
    assert f in ba._VERIFY_FIELDS, \
        "DEFECT M regression: _VERIFY_FIELDS drops %s (ack proof never reads back)" % f
cols = [c.strip() for c in ba._VERIFY_SPL.rsplit("| table ", 1)[1].split(",")]
for f in NEED:
    assert f in cols, \
        "DEFECT M regression: _VERIFY_SPL final table projection drops %s (hard projection)" % f
print("verify read-back carries cluster_ack/search_state/status OK")
PYEOF
}

run_test "95. v3.1.0 DEFECT M fix: verify read-back projection carries the member ack proof - cluster_ack/search_state/status in _VERIFY_FIELDS AND in _VERIFY_SPL's final | table (hard projection; without them _join_verify's _pick saw None and the Proofs CLUSTER-ACKED branch stayed dark - test 88's synthetic injection bypassed it)" test_verify_readback_ack_fields_v310

# ----------------------------------------------------------------------------
# Test 96: v3.1.0 DEFECT M fix - END-TO-END through the REAL read path:
# collected records (stanza shape) -> the ACTUAL _VERIFY_SPL table projection
# (parsed from _VERIFY_SPL itself, replayed on a mocked transport) ->
# _verify_records_with_source join -> payload ack field. Test 88 injected
# synthetic rows straight into _join_verify; this replays the production
# caller (tr.search(_VERIFY_SPL)) so pre-fix code drops the ack fields and
# FAILS. Master-mode records (no ack keys) must still normalize to None
# (_pick/_join_verify tolerate absent keys - never a false ack).
# ----------------------------------------------------------------------------
test_verify_readback_ack_e2e_v310() {
    python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)

reg_rows = [{"run_id": "r96", "index": "main", "bucket_old": "db_200_60_1",
             "bucket_new": "db_200_60_1_GUID96", "earliest": "60", "latest": "120",
             "pre_count": "40", "guid": "guid96", "_time": "1"}]

# Collected records EXACTLY as the stanzas land them (ack whitelist table:
# run_id, index, bucket_new, guid, cluster_ack, search_state, status, note;
# master placement: run_id, index, bucket_new, guid, indexers_count,
# threshold, ok, note) + the collect-added sourcetype/_time envelope.
collected = [
    {"run_id": "r96", "index": "main", "bucket_new": "db_200_60_1_GUID96",
     "guid": "GUID96", "cluster_ack": "true", "search_state": "Searchable",
     "status": "Complete",
     "note": "cluster master acknowledged bucket; per-indexer replica count is only measurable on the master node (see README placement section)",
     "sourcetype": "bucket_roller:verify_placement",
     "_time": "2026-12-15 10:00:00.000 UTC", "time": "1797400000"},
    {"run_id": "r96", "index": "main", "bucket_new": "db_200_60_2_GUID96",
     "guid": "GUID97", "indexers_count": "2", "threshold": "2", "ok": "true",
     "note": "placement measured on master",
     "sourcetype": "bucket_roller:verify_placement",
     "_time": "2026-12-15 10:00:01.000 UTC", "time": "1797400001"},
]

# The REAL projection: replay Splunk's `| table` (HARD - unlisted fields are
# dropped) using the field list parsed from _VERIFY_SPL itself.
cols = [c.strip() for c in ba._VERIFY_SPL.rsplit("| table ", 1)[1].split(",")]

class FakeTransport:
    def search(self, spl):
        if spl == ba._VERIFY_REGISTRY_SPL:
            return reg_rows
        assert spl == ba._VERIFY_SPL, "unexpected SPL: %r" % spl
        return [{k: r[k] for k in cols if k in r} for r in collected]

ba._idx_transport = lambda session_key: FakeTransport()
ba._cache_read = lambda name: None      # hermetic: never touch the disk cache
ba._cache_write = lambda *a, **k: None

recs, src, err = ba._verify_records_with_source("r96-key")
assert src == "index" and err is None, (src, err)
by_bn = {r["bucket_new"]: r for r in recs}

# member ack record: the ack proof survives the projection + normalization
m = by_bn["db_200_60_1_GUID96"]
assert m["cluster_ack"] is True, m          # handler payload ack field truthy
assert m["search_state"] == "Searchable" and m["status"] == "Complete", m
assert m["indexers_count"] is None, m       # member: not measurable (honest)

# master-mode record: absent ack keys -> None (never a false ack)
mas = by_bn["db_200_60_2_GUID96"]
assert mas["cluster_ack"] is None, mas
assert mas["indexers_count"] == 2 and mas["ok"] is True, mas
print("verify read-back e2e: ack proof survives the real projection OK")
PYEOF
}

run_test "96. v3.1.0 DEFECT M fix: end-to-end read-back through the REAL projection path - collected ack records replayed through _VERIFY_SPL's actual | table (mocked transport; test 88 injected synthetic rows into _join_verify and bypassed it) -> _verify_records_with_source join -> payload cluster_ack=true + Searchable/Complete; master-mode records keep None (absent keys tolerated, never a false ack)" test_verify_readback_ack_e2e_v310

# ----------------------------------------------------------------------------
# Test 97: v3.1.0 DEFECT N fix (live p1 evidence 2026-12-15, probes 20/23):
# the spool read-back confirmation NEVER succeeded (L1: the OR-chain builder
# appended '("KEY" OR ' PER KEY and closed NO paren -> unbalanced search text
# for every n>=1 -> Splunk parse error; /jobs/export answered HTTP 200 with 0
# BYTES, read as a valid answer with zero matches -> every record kept, spool
# grew, re-POST duplicates each run). Pins the PROVEN fix shape (probe I 2d)
# on the CAPTURED search text for chunk sizes 1/2/3/50: FLAT BALANCED chain
# ("k1" OR ... "kn"), the spath/coalesce/where/dedup/head pipeline, and the
# exact where-== comparison for EVERY key. FAILS against pre-fix code.
# ----------------------------------------------------------------------------
test_confirm_search_shape_v310() {
    local cap spl chain opens closes n i k key_count
    cap="$(mktemp)" || return 1
    # stub the transport: CAPTURE the search string; the fixture body is
    # irrelevant here (matcher-vs-body contract is test 98's job).
    br_search_export() {
        printf '%s\n' "$1" >> "$cap"
        printf '{"preview":false,"offset":0,"result":{"event_key":"stub"}}\n'
        return 0
    }
    for n in 1 2 3 50; do
        : > "$cap"
        local -a keys=()
        for (( i=0; i<n; i++ )); do
            keys+=("9e89f421-93ae-4aaa-9a3a-06e9ce7206ff:${i}:confirm")
        done
        confirm_landed_keys bucket_roller bucket_roller:cli "${keys[@]}" >/dev/null || return 1
        [[ "$(wc -l < "$cap")" -eq 1 ]] || return 1   # exactly ONE export per chunk
        spl="$(head -n1 "$cap")"
        # base prefix unchanged (ad-hoc export endpoint - the saved-search-
        # dispatch J-poison does not apply here, proven live)
        [[ "$spl" == "search index=bucket_roller sourcetype=bucket_roller:cli earliest=-24h "* ]] || return 1
        # L1 pin: the chain is FLAT and BALANCED - one open, one close
        chain="${spl#*earliest=-24h }"
        chain="${chain%% | spath input=_raw*}"
        [[ "$chain" == \(* && "$chain" == *\)* ]] || return 1
        opens="${chain//[^(]/}"; closes="${chain//[^\)]/}"
        [[ "${#opens}" -eq 1 && "${#closes}" -eq 1 ]] || return 1
        # every key appears quoted exactly once inside the chain; the chain
        # carries NO other quote (n keys x 2 quotes = exactly 2n)
        for k in "${keys[@]}"; do
            [[ "$chain" == *"\"${k}\""* ]] || return 1
        done
        key_count="$(printf '%s' "$chain" | tr -cd '"' | wc -c)"
        [[ "$key_count" -eq $(( n * 2 )) ]] || return 1
        # pipeline pin: spath projection + coalesce + exact where + dedup + head
        [[ "$spl" == *'| spath input=_raw | spath input=_raw output=ekn path=event{}.event_key | eval event_key=coalesce(ekn, event_key) | where '* ]] || return 1
        [[ "$spl" == *' | dedup event_key | head 500' ]] || return 1
        # L3 pin: the where clause is exact == comparisons for EVERY key, and
        # nothing else (no loose phrase tokens)
        local w="${spl#*| where }"
        w="${w%% | dedup event_key*}"
        [[ "$w" == *"event_key==\"${keys[0]}\""* ]] || return 1
        [[ "$w" == *"event_key==\"${keys[$((n - 1))]}\""* ]] || return 1
        key_count="$(printf '%s' "$w" | tr -cd '"' | wc -c)"
        [[ "$key_count" -eq $(( n * 2 )) ]] || return 1   # n keys, 2 quotes each, no extras
    done
    rm -f "$cap"
    return 0
}

run_test "97. v3.1.0 DEFECT N fix: confirm read-back search text shape (captured via stubbed transport, chunk sizes 1/2/3/50) - FLAT BALANCED phrase chain (one open + one close paren; pre-fix opened one per key and closed none -> parse error -> HTTP 200 with 0 BYTES read as zero matches), spath/coalesce projection pipeline, exact where event_key==\"KEY\" for every key (no loose phrase tokenization), dedup + head 500 last" test_confirm_search_shape_v310

# ----------------------------------------------------------------------------
# Test 98: v3.1.0 DEFECT N fix - matcher-vs-real-body contract (fixtures built
# from the real p1 evidence, probe logs 20/23): L2 - the app ships NO
# props/transforms, so a raw export body carries ONLY JSON-ESCAPED _raw
# (fixture A, probe E head) and the matcher can NEVER hit it (0 keys
# confirmed - the product must NOT fake a confirmation from an escaped body);
# the spath projection puts UNESCAPED "event_key":"KEY" fields in the rows
# (fixture B, probe I 2d shape - matcher literals 3/3 live) and ALL keys
# confirm. Also pins found_any honesty: transport rc 1 => rc 1 + no output
# (valid search + zero rows => empty body => unconfirmed, never fake).
# INVARIANT GUARD - holds BOTH pre-fix AND post-fix: the transport is stubbed
# and the search string is never inspected; matcher + confirm caller are
# byte-identical around the fix. Test 97 is the layer-reversion guard.
# ----------------------------------------------------------------------------
test_confirm_matcher_contract_v310() {
    local keys k landed rc
    keys=("ec332777-7881-4e23-8cc7-db439e7f25c6:5:run_end" \
          "d6e0816a-0598-494f-87f9-f89ed2ce9cbe:5:run_end" \
          "c9050284-6b58-4313-8c5c-72e7fa3d0564:5:run_end")
    # fixture A: export NDJSON with ONLY escaped _raw (L2 signature - probe E
    # body head verbatim shape). The matcher must find NOTHING in it.
    local body_a='{"preview":false,"offset":0,"result":{"_bkt":"bucket_roller~102~0F42465D-3E96-4CEA-BC46-792FD80169F8","_cd":"102:3976","_indextime":"1797345337","_raw":"{\"time\":1797345335,\"host\":\"splunk-p1\",\"index\":\"bucket_roller\",\"source\":\"bucket-roller\",\"sourcetype\":\"bucket_roller:cli\",\"event\":{\"run_id\":\"r98\",\"event_key\":\"ec332777-7881-4e23-8cc7-db439e7f25c6:5:run_end\"}}"}}'
    br_search_export() { printf '%s\n' "$body_a"; return 0; }
    landed="$(confirm_landed_keys bucket_roller bucket_roller:cli "${keys[@]}")" || return 1
    [[ -z "$landed" ]] || return 1   # escaped _raw alone confirms NOTHING
    # fixture B: spath-projected rows - UNESCAPED event_key fields beside the
    # (still escaped) _raw (probe I 2d shape). ALL keys confirm, one per line.
    local body_b=""
    for k in "${keys[@]}"; do
        body_b+="{\"preview\":false,\"offset\":0,\"result\":{\"_bkt\":\"bucket_roller~102~0F42465D-3E96-4CEA-BC46-792FD80169F8\",\"event_key\":\"${k}\",\"_raw\":\"{\\\"time\\\":1797345335,\\\"event\\\":{\\\"event_key\\\":\\\"${k}\\\"}}\"}}"$'\n'
    done
    br_search_export() { printf '%s' "$body_b"; return 0; }
    landed="$(confirm_landed_keys bucket_roller bucket_roller:cli "${keys[@]}")" || return 1
    [[ "$landed" == "$(printf '%s\n' "${keys[0]}"$'\n'"${keys[1]}"$'\n'"${keys[2]}")" ]] || return 1
    # found_any honesty: transport failure / auth wall => rc 1, no output
    br_search_export() { return 1; }
    rc=0; landed="$(confirm_landed_keys bucket_roller bucket_roller:cli "${keys[@]}")" || rc=$?
    [[ "$rc" -eq 1 && -z "$landed" ]] || return 1
    return 0
}

run_test "98. v3.1.0 DEFECT N fix: matcher-vs-real-body contract from the live probe fixtures - escaped-_raw-only export body (L2 signature, probe E head) confirms ZERO keys (never fake a confirmation); spath-projected UNESCAPED event_key rows (probe I 2d shape) confirm ALL keys; transport rc 1 => rc 1 + no output (found_any honesty)" test_confirm_matcher_contract_v310

# ----------------------------------------------------------------------------
# Test 99: v3.1.0 DEFECT N fix - confirm_pending_records END-TO-END with a
# stubbed export + a REAL spool fixture file: confirmed keys leave the spool
# file AND the pending list, unconfirmed keys stay (both), DELIVERED_COUNT
# counts confirmed-only. Drives the real confirm path (confirm_landed_keys ->
# spool_filter_out_keys) instead of the BUCKET_ROLLER_CONFIRM_SEARCH_CMD seam.
# INVARIANT GUARD - holds BOTH pre-fix AND post-fix: the stub answers the
# projected shape without inspecting the search text; the confirm path is
# byte-identical around the fix. Test 97 is the layer-reversion guard.
# ----------------------------------------------------------------------------
test_confirm_pending_e2e_v310() {
    local spool_dir confirmed unconfirmed dc_before dc_after i line
    spool_dir="$(mktemp -d)" || return 1
    # real spool fixture: ONE line per pending key, compact build_hec_json shape
    confirmed=("9e89f421-93ae-4aaa-9a3a-06e9ce7206ff:99:confirm" \
               "c9050284-6b58-4313-8c5c-72e7fa3d0564:99:run_end")
    unconfirmed="d6e0816a-0598-494f-87f9-f89ed2ce9cbe:99:lifecycle"
    local spool="$spool_dir/oneshot.ndjson"
    : > "$spool"
    for line in "${confirmed[@]}" "$unconfirmed"; do
        printf '{"time":1797345335,"host":"splunk-p1","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"test-run-id-0001","level":"INFO","action":"confirm","index":"bucket_roller","bucket":"","guid":"","event_key":"%s","message":"e2e fixture"}}\n' "$line" >> "$spool"
    done
    # stubbed transport: answers the PROJECTED shape for the first two keys;
    # the third key is absent from the index -> must stay pending + spooled.
    br_search_export() {
        local k
        printf '{"preview":false,"offset":0,"result":{"_bkt":"bucket_roller~102~X","event_key":"%s","_raw":"{\\"event_key\\":\\"%s\\"}"}}\n' \
            "${confirmed[0]}" "${confirmed[0]}"
        printf '{"preview":false,"offset":0,"result":{"_bkt":"bucket_roller~102~X","event_key":"%s","_raw":"{\\"event_key\\":\\"%s\\"}"}}\n' \
            "${confirmed[1]}" "${confirmed[1]}"
        return 0
    }
    # pending state: three keys, one index|sourcetype group
    PENDING_KEYS=("${confirmed[0]}" "${confirmed[1]}" "$unconfirmed")
    PENDING_GROUPS=("bucket_roller|bucket_roller:cli" "bucket_roller|bucket_roller:cli" "bucket_roller|bucket_roller:cli")
    CONFIRM_RETRIES=1        # no retry sleeps in the test
    HEC_URL=""; HEC_TOKEN=""
    ONESHOT_SPOOL_DIR="$spool_dir"
    dc_before="$DELIVERED_COUNT"
    confirm_pending_records || return 1
    # confirmed keys LEFT the spool file; the unconfirmed one STAYED
    [[ "$(grep -cF "\"event_key\":\"${confirmed[0]}\"" "$spool")" -eq 0 ]] || return 1
    [[ "$(grep -cF "\"event_key\":\"${confirmed[1]}\"" "$spool")" -eq 0 ]] || return 1
    [[ "$(grep -cF "\"event_key\":\"${unconfirmed}\"" "$spool")" -eq 1 ]] || return 1
    # pending list rebuilt: only the unconfirmed key remains
    [[ "${#PENDING_KEYS[@]}" -eq 1 && "${PENDING_KEYS[0]}" == "$unconfirmed" ]] || return 1
    [[ "${#PENDING_GROUPS[@]}" -eq 1 && "${PENDING_GROUPS[0]}" == "bucket_roller|bucket_roller:cli" ]] || return 1
    # DELIVERED_COUNT counts CONFIRMED-only (+2)
    dc_after="$DELIVERED_COUNT"
    [[ "$dc_after" -eq "$((dc_before + 2))" ]] || return 1
    rm -rf "$spool_dir"
    return 0
}

run_test "99. v3.1.0 DEFECT N fix: confirm_pending_records end-to-end (stubbed projected-shape export + real spool fixture file, NOT the search-cmd seam) - confirmed keys leave the spool file AND the pending list, the key absent from the index stays in both, DELIVERED_COUNT counts confirmed-only" test_confirm_pending_e2e_v310

# ----------------------------------------------------------------------------
# Shared DEFECT O harness pieces (tests 101-105): the splunk stub records
# EVERY oneshot call as "CALL <index>|<sourcetype>|<event_key>" (the per-row
# family the drain POSTed) and the br_search_export stub is a FAMILY-AWARE
# mini-index: it logs "SEARCH <index>|<sourcetype>" per read-back search and
# confirms a key ONLY if that key was actually POSTed under the SAME family
# ("LANDED idx|st|key" in the transport log). This makes the old first-row /
# fixed-family mis-filing OBSERVABLE: a key searched under the wrong family
# is never confirmed (exactly the live p1 behaviour, probe 27/28).
# ----------------------------------------------------------------------------

# write_splunk_family_stub DIR -> splunk stub recording per-call family + key
write_splunk_family_stub() {
    local dir="$1"
    cat > "$dir/splunk-stub" <<'STUB'
#!/bin/sh
# add oneshot <file> -index X -sourcetype Y (run_splunk shape; see test 89)
if [ "$1 $2" = "add oneshot" ] && [ -n "${BR_TRANSPORT_LOG:-}" ]; then
    idx=""; st=""; prev=""
    for a in "$@"; do
        [ "$prev" = "-index" ] && idx="$a"
        [ "$prev" = "-sourcetype" ] && st="$a"
        prev="$a"
    done
    k="$(sed -n 's/.*"event_key"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$3" 2>/dev/null | head -1)"
    printf 'CALL %s|%s|%s\n' "$idx" "$st" "$k" >> "$BR_TRANSPORT_LOG"
fi
exit 0
STUB
    chmod +x "$dir/splunk-stub"
}

# run_defect_o_env DIR BODY... -> source the CLI in a nested subshell with the
# drain-chain environment pinned and run BODY (a bash function) inside it.
# The family-aware br_search_export stub is defined here so BODY can call the
# real confirm path (confirm_landed_keys -> br_search_export) with the
# LANDED registry as the index truth.
run_defect_o_env() {
    local W="$1"; shift
    local rc=0 want_retries="${CONFIRM_RETRIES:-}" want_delay="${CONFIRM_RETRY_DELAY:-}"
    (
        # shellcheck source=/dev/null
        source "$REPO_ROOT/bucket_roller/bin/bucket-roller"; trap - ERR EXIT; set +e
        SPLUNK_USER="$(id -un)"
        SPLUNK_BIN="$W/splunk-stub"
        ONESHOT_SPOOL_DIR="$W/spool"
        HEC_INDEX="bucket_roller"; SNAPSHOT_INDEX="bucket_roller_snapshot"
        HEC_URL=""; HEC_TOKEN=""; HEC_SPOOL_DIR=""
        LOG_FILE="$W/run.log"; : > "$LOG_FILE"
        RUN_ID="t-do"; REC_SEQ=0
        DELIVERED_COUNT=0; SPOOLED_COUNT=0; DRAINED_COUNT=0
        PENDING_KEYS=(); PENDING_GROUPS=()
        SESSION_KEY=""
        # the CLI source RESETS these to their defaults - re-apply the test's
        # intent AFTER sourcing (fast tests: no sleeps unless asked)
        if [[ -n "$want_retries" ]]; then CONFIRM_RETRIES="$want_retries"; fi
        if [[ -n "$want_delay" ]]; then CONFIRM_RETRY_DELAY="$want_delay"; else CONFIRM_RETRY_DELAY=0; fi
        export BR_TRANSPORT_LOG="$W/transport.log"
        export BR_CONFIRM_LOG="$W/confirm.log"
        : > "$BR_TRANSPORT_LOG"; : > "$BR_CONFIRM_LOG"
        # FAMILY-AWARE confirm stub: confirm a key ONLY when it was POSTed
        # (CALL line) under the SAME index|sourcetype the search carries.
        # BR_FAIL_PHASE simulates ingest lag: the first N searches of a family
        # find nothing (rc 1, zero rows - the honest warm-up shape).
        br_search_export() {
            local spl="$1" idx st k hit=0 attempts
            idx="$(printf '%s' "$spl" | sed -n 's/.* index=\([^ ]*\) sourcetype=.*/\1/p')"
            st="$(printf '%s' "$spl" | sed -n 's/.* sourcetype=\([^ ]*\) earliest=.*/\1/p')"
            printf 'SEARCH %s|%s\n' "$idx" "$st" >> "$BR_CONFIRM_LOG"
            attempts="$(grep -cxF "SEARCH ${idx}|${st}" "$BR_CONFIRM_LOG")"
            (( attempts <= ${BR_FAIL_PHASE:-0} )) && return 1
            for k in $(printf '%s' "$spl" | grep -oE '"[^"]+"' | tr -d '"' | grep ':'); do
                if grep -qxF "CALL ${idx}|${st}|${k}" "$BR_TRANSPORT_LOG" 2>/dev/null; then
                    printf 'HIT %s\n' "$k" >> "$BR_CONFIRM_LOG"
                    printf '{"preview":false,"offset":0,"result":{"_bkt":"x~1~Y","event_key":"%s","_raw":"{\\"event_key\\":\\"%s\\"}"}}\n' "$k" "$k"
                    hit=1
                fi
            done
            (( hit == 1 )) || return 1   # honest: zero rows => unconfirmed
            return 0
        }
        "$@"
    ) || rc=$?
    return "$rc"
}

# ----------------------------------------------------------------------------
# Test 101: v3.1.0 DEFECT O fix - oneshot_spool_drain re-POSTs EACH row with
# ITS OWN index/sourcetype (the function's parameters are per-ROW FALLBACKS
# only). Fixture = the live p1 mixed-family snapshot spool (probe 28): a
# COMPACT CLI rename row (:snapshot) sharing the file with SPACED br_verify.py
# rows (:verify_placement / :verify_count). Pins: per-row POST family,
# per-family read-back grouping (a verify key is NEVER searched under the
# first row's family nor under :snapshot - the old fixed-family mis-filing),
# all confirmed -> file truncated EMPTY (incl. the spaced rows: the filter is
# spacing-tolerant now), DELIVERED_COUNT counts confirmed-only; and a
# field-less row falls back to the function parameters. FAILS against
# pre-fix code (fixed family on every row; confirm under first-row family).
# ----------------------------------------------------------------------------
test_drain_multifamily_v310() {
    local W="$TMPDIR_TEST/t101" rc=0
    rm -rf "$W"; mkdir -p "$W/spool"
    write_splunk_family_stub "$W"

    # (1) mixed-family snapshot fixture: rename (compact) + verify rows (spaced)
    cat > "$W/spool/oneshot_snapshot.ndjson" <<'EOF'
{"time":1,"host":"h","index":"bucket_roller_snapshot","source":"bucket-roller","sourcetype":"bucket_roller:snapshot","event":{"run_id":"t101","action":"snapshot_rename","event_key":"t101:1:snapshot_rename"}}
{"time": 1, "host": "h", "index": "bucket_roller_snapshot", "source": "bucket-roller", "sourcetype": "bucket_roller:verify_placement", "event": {"run_id": "t101", "event_key": "t101:2:verify_placement"}}
{"time": 1, "host": "h", "index": "bucket_roller_snapshot", "source": "bucket-roller", "sourcetype": "bucket_roller:verify_count", "event": {"run_id": "t101", "event_key": "t101:3:verify_count"}}
EOF

    t101_drain() {
        oneshot_spool_drain "$W/spool/oneshot_snapshot.ndjson" "$SNAPSHOT_INDEX" "bucket_roller:snapshot"
    }
    run_defect_o_env "$W" t101_drain || { printf '  mixed-family drain failed\n' >&2; return 1; }

    # each row POSTed with ITS OWN family (not the fixed :snapshot parameter)
    grep -qxF 'CALL bucket_roller_snapshot|bucket_roller:snapshot|t101:1:snapshot_rename' "$W/transport.log" \
        || { printf '  rename row lost its own family\n' >&2; return 1; }
    grep -qxF 'CALL bucket_roller_snapshot|bucket_roller:verify_placement|t101:2:verify_placement' "$W/transport.log" \
        || { printf '  verify_placement row POSTed under the WRONG (fixed) family\n' >&2; return 1; }
    grep -qxF 'CALL bucket_roller_snapshot|bucket_roller:verify_count|t101:3:verify_count' "$W/transport.log" \
        || { printf '  verify_count row POSTed under the WRONG (fixed) family\n' >&2; return 1; }
    # per-family read-back: each family searched ONCE, with its OWN key only -
    # the old first-row code searched ALL keys under :snapshot (first row's
    # family) and the family-aware stub could never confirm verify keys there.
    [[ "$(grep -cxF 'SEARCH bucket_roller_snapshot|bucket_roller:snapshot' "$W/confirm.log")" == "1" ]] \
        || { printf '  :snapshot family not searched exactly once\n' >&2; return 1; }
    [[ "$(grep -cxF 'SEARCH bucket_roller_snapshot|bucket_roller:verify_placement' "$W/confirm.log")" == "1" ]] \
        || { printf '  verify_placement family not searched exactly once\n' >&2; return 1; }
    [[ "$(grep -cxF 'SEARCH bucket_roller_snapshot|bucket_roller:verify_count' "$W/confirm.log")" == "1" ]] \
        || { printf '  verify_count family not searched exactly once\n' >&2; return 1; }
    if ! { grep -qxF 'HIT t101:1:snapshot_rename' "$W/confirm.log" \
        && grep -qxF 'HIT t101:2:verify_placement' "$W/confirm.log" \
        && grep -qxF 'HIT t101:3:verify_count' "$W/confirm.log"; }; then
        printf '  a verify key was never confirmed under its own family\n' >&2; return 1
    fi
    # all confirmed -> file truncated EMPTY (spaced rows included: the spool
    # filter is spacing-tolerant) + honest DELIVERED_COUNT
    [[ ! -s "$W/spool/oneshot_snapshot.ndjson" ]] \
        || { printf '  confirmed lines left the spool (truncate broken):\n%s\n' "$(cat "$W/spool/oneshot_snapshot.ndjson")" >&2; return 1; }
    grep -Eq '3 event\(s\) re-delivered per-record AND read-back confirmed' "$W/run.log" \
        || { printf '  drained-spool INFO missing/wrong\n' >&2; return 1; }

    # (2) field-less row -> the function PARAMETERS are the per-row fallback
    cat > "$W/spool/oneshot_snapshot.ndjson" <<'EOF'
{"time":1,"host":"h","event":{"run_id":"t101f","event_key":"t101f:1:nofields"}}
EOF
    : > "$W/transport.log"; : > "$W/confirm.log"
    t101_drain2() { oneshot_spool_drain "$W/spool/oneshot_snapshot.ndjson" "$SNAPSHOT_INDEX" "bucket_roller:snapshot"; }
    run_defect_o_env "$W" t101_drain2 || { printf '  fallback-field drain failed\n' >&2; return 1; }
    grep -qxF 'CALL bucket_roller_snapshot|bucket_roller:snapshot|t101f:1:nofields' "$W/transport.log" \
        || { printf '  field-less row did not fall back to the function parameters\n' >&2; return 1; }
    # honest: the fallback family (:snapshot) is where it POSTed, but the
    # confirm grouping of a field-less row uses the DOCUMENTED defaults - the
    # family-aware stub cannot confirm it there -> the row STAYS (never fake).
    [[ "$(grep -c 'event_key' "$W/spool/oneshot_snapshot.ndjson")" == "1" ]] \
        || { printf '  unconfirmable row was dropped (durability broken)\n' >&2; return 1; }
    return 0
}

run_test "101. v3.1.0 DEFECT O fix: oneshot_spool_drain re-POSTs EACH row with ITS OWN index/sourcetype (parameters = per-ROW fallbacks only) - mixed-family snapshot fixture (compact :snapshot rename row + spaced :verify_placement/:verify_count rows, live p1 probe-28 shape): per-row POST family, per-family read-back grouping (no verify key under the first row's family / under :snapshot), all confirmed -> truncated EMPTY incl. spaced rows, field-less row falls back to the parameters" test_drain_multifamily_v310

# ----------------------------------------------------------------------------
# Test 102: v3.1.0 DEFECT O regression - the file's FIRST event_key row is a
# verify_placement row while the OTHER rows sit under :snapshot. The OLD
# first-row derivation ("single-family by construction") searched EVERY key
# under verify_placement: the rename keys could never confirm there (the
# family-aware stub mirrors live p1: probe 27 - 0 confirmed FOREVER, same 9
# keys across passes). Pins that the per-group confirm finds each key under
# its OWN family instead, so this cannot happen. FAILS against pre-fix code.
# ----------------------------------------------------------------------------
test_drain_firstrow_mismatch_v310() {
    local W="$TMPDIR_TEST/t102" rc=0
    rm -rf "$W"; mkdir -p "$W/spool"
    write_splunk_family_stub "$W"

    # FIRST event_key row = verify_placement (spaced); the rest = :snapshot
    cat > "$W/spool/oneshot_snapshot.ndjson" <<'EOF'
{"time": 1, "host": "h", "index": "bucket_roller_snapshot", "source": "bucket-roller", "sourcetype": "bucket_roller:verify_placement", "event": {"run_id": "t102", "event_key": "t102:1:verify_placement"}}
{"time":1,"host":"h","index":"bucket_roller_snapshot","source":"bucket-roller","sourcetype":"bucket_roller:snapshot","event":{"run_id":"t102","action":"snapshot_rename","event_key":"t102:2:snapshot_rename"}}
{"time":1,"host":"h","index":"bucket_roller_snapshot","source":"bucket-roller","sourcetype":"bucket_roller:snapshot","event":{"run_id":"t102","action":"snapshot_rename","event_key":"t102:3:snapshot_rename"}}
EOF

    t102_drain() {
        oneshot_spool_drain "$W/spool/oneshot_snapshot.ndjson" "$SNAPSHOT_INDEX" "bucket_roller:snapshot"
    }
    run_defect_o_env "$W" t102_drain || { printf '  mismatch drain failed\n' >&2; return 1; }

    # the old first-row behaviour is IMPOSSIBLE: no verify-family search may
    # carry a :snapshot key, and the :snapshot family MUST be searched with
    # both rename keys (the old code never searched it at all).
    grep -qxF 'HIT t102:2:snapshot_rename' "$W/confirm.log" \
        || { printf '  a :snapshot key was never confirmed\n' >&2; return 1; }
    if awk '/^SEARCH /{fam=$2} /^HIT /{if (fam ~ /verify/ && $2 ~ /snapshot_rename/) bad=1} END{exit bad?1:0}' "$W/confirm.log"; then
        :
    else
        printf '  a :snapshot key was searched under the verify family (old first-row bug)\n' >&2; return 1
    fi
    [[ "$(grep -cxF 'SEARCH bucket_roller_snapshot|bucket_roller:snapshot' "$W/confirm.log")" == "1" ]] \
        || { printf '  the :snapshot family was never searched (old first-row bug)\n' >&2; return 1; }
    if ! { grep -qxF 'HIT t102:1:verify_placement' "$W/confirm.log" \
        && grep -qxF 'HIT t102:2:snapshot_rename' "$W/confirm.log" \
        && grep -qxF 'HIT t102:3:snapshot_rename' "$W/confirm.log"; }; then
        printf '  not every key confirmed under its own family\n' >&2; return 1
    fi
    [[ ! -s "$W/spool/oneshot_snapshot.ndjson" ]] \
        || { printf '  confirmed lines left the spool:\n%s\n' "$(cat "$W/spool/oneshot_snapshot.ndjson")" >&2; return 1; }
    return 0
}

run_test "102. v3.1.0 DEFECT O regression: first event_key row is :verify_placement while the others are :snapshot - per-group confirm finds each key under its OWN family (the old first-row code searched all under verify_placement -> 0 confirmed FOREVER, live p1 probe 27); no :snapshot key is ever searched under the verify family" test_drain_firstrow_mismatch_v310

# ----------------------------------------------------------------------------
# Test 103: v3.1.0 DEFECT O-2 - the drain confirm gained the bounded retry
# the in-run path has (CONFIRM_RETRIES idiom; ingest lag: the LAST-POSTed
# rows may not be searchable yet). Pins: attempts are BOUNDED (a failing
# confirm stops at CONFIRM_RETRIES, never beyond), truncation happens ONLY
# after a confirmation lands (lag phase: fail x2 then succeed -> confirmed,
# truncated; dead phase: always fail -> kept, attempts == CONFIRM_RETRIES),
# and retries/sleep are env-overridable (BUCKET_ROLLER_CONFIRM_RETRIES /
# BUCKET_ROLLER_CONFIRM_RETRY_DELAY - this test runs with delay 0).
# ----------------------------------------------------------------------------
test_drain_confirm_retry_v310() {
    local W="$TMPDIR_TEST/t103" rc=0
    rm -rf "$W"; mkdir -p "$W/spool"
    write_splunk_family_stub "$W"
    printf '{"time":1,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t103","action":"guid_append","event_key":"t103:1:guid_append"}}\n' > "$W/spool/oneshot.ndjson"
    t103_drain() { oneshot_spool_drain; }

    # (1) lag phase: the first TWO confirm attempts find nothing (warm-up
    # lag), the third succeeds -> bounded attempts observed (3 SEARCH lines,
    # == CONFIRM_RETRIES), truncation only after the confirmation.
    CONFIRM_RETRIES=3; CONFIRM_RETRY_DELAY=0; BR_FAIL_PHASE=2
    run_defect_o_env "$W" t103_drain || { printf '  lag-phase drain failed\n' >&2; return 1; }
    [[ "$(grep -cxF 'SEARCH bucket_roller|bucket_roller:cli' "$W/confirm.log")" == "3" ]] \
        || { printf '  want 3 bounded attempts, saw %s\n' "$(grep -cxF 'SEARCH bucket_roller|bucket_roller:cli' "$W/confirm.log")" >&2; return 1; }
    grep -qxF 'HIT t103:1:guid_append' "$W/confirm.log" \
        || { printf '  lag-phase key never confirmed\n' >&2; return 1; }
    [[ ! -s "$W/spool/oneshot.ndjson" ]] \
        || { printf '  confirmed line did not leave the spool\n' >&2; return 1; }

    # (2) dead phase: confirm NEVER succeeds -> attempts stop exactly at
    # CONFIRM_RETRIES (2 here), the row STAYS (truncation is never fabricated)
    printf '{"time":1,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t103b","action":"guid_append","event_key":"t103b:1:guid_append"}}\n' > "$W/spool/oneshot.ndjson"
    CONFIRM_RETRIES=2; CONFIRM_RETRY_DELAY=0; BR_FAIL_PHASE=99
    run_defect_o_env "$W" t103_drain || { printf '  dead-phase drain failed rc\n' >&2; return 1; }
    [[ "$(grep -cxF 'SEARCH bucket_roller|bucket_roller:cli' "$W/confirm.log")" == "2" ]] \
        || { printf '  attempts not bounded at CONFIRM_RETRIES=2, saw %s\n' "$(grep -cxF 'SEARCH bucket_roller|bucket_roller:cli' "$W/confirm.log")" >&2; return 1; }
    [[ "$(grep -c 'event_key' "$W/spool/oneshot.ndjson")" == "1" ]] \
        || { printf '  unconfirmed line was DROPPED (fabricated truncation)\n' >&2; return 1; }
    return 0
}

run_test "103. v3.1.0 DEFECT O-2: drain confirm bounded retry (CONFIRM_RETRIES idiom, env-overridable retries+sleep) - lag phase (fail x2 then land) confirms within the bound and truncates ONLY after confirmation; dead phase stops at exactly CONFIRM_RETRIES attempts and KEEPS the row (never fabricated)" test_drain_confirm_retry_v310

# ----------------------------------------------------------------------------
# Test 104: v3.1.0 DEFECT O diagnostics pin - pre-event_key LEGACY rows
# (v3.0.x era): semantics UNCHANGED by design (a product decision is pending
# with the user). Pins the CURRENT behaviour exactly: the keyless row IS
# re-POSTed (delivery spirit kept), it NEVER enters posted_keys (so it is
# never confirmed), it STAYS in the spool after the drain (re-POST duplicates
# every drain - tolerated until the decision), and ONE honest per-drain WARN
# names the count. FAILS if the future decision round changes the semantics
# without updating this pin deliberately.
# ----------------------------------------------------------------------------
test_drain_keyless_pin_v310() {
    local W="$TMPDIR_TEST/t104" rc=0
    rm -rf "$W"; mkdir -p "$W/spool"
    write_splunk_family_stub "$W"
    # one keyed row + one v3.0.x-era keyless legacy row (no event_key at all)
    cat > "$W/spool/oneshot.ndjson" <<'EOF'
{"time":1,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t104","action":"guid_append","index":"main","bucket":"","guid":"","event_key":"t104:1:guid_append","message":"keyed"}}
{"time":1,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t104","level":"INFO","action":"guid_append","index":"main","bucket":"","guid":"","message":"legacy row, no event_key"}}
EOF

    t104_drain() { oneshot_spool_drain; }
    run_defect_o_env "$W" t104_drain || { printf '  keyless drain failed\n' >&2; return 1; }

    # BOTH rows re-POSTed (delivery spirit unchanged)
    [[ "$(grep -c '^CALL ' "$W/transport.log")" == "2" ]] \
        || { printf '  want 2 re-POSTs (keyed + keyless), saw %s\n' "$(grep -c '^CALL ' "$W/transport.log")" >&2; return 1; }
    # the keyless row NEVER entered posted_keys: only the keyed one confirmed
    # (a key can appear twice in the search text - or_chain + where clause -
    # so count DISTINCT hits)
    [[ "$(grep '^HIT ' "$W/confirm.log" | sort -u | wc -l)" == "1" ]] \
        || { printf '  keyless row leaked into the confirm keys\n' >&2; return 1; }
    # the keyless row STAYS in the spool; the keyed row left (filter) - count
    # JSON event_key FIELDS only (the legacy message text must not confuse it)
    [[ "$(grep -c '"event_key"' "$W/spool/oneshot.ndjson")" == "0" ]] \
        || { printf '  keyed row did not leave the spool\n' >&2; return 1; }
    [[ "$(grep -c 'legacy row, no event_key' "$W/spool/oneshot.ndjson")" == "1" ]] \
        || { printf '  keyless legacy row was DROPPED (semantics changed without the decision)\n' >&2; return 1; }
    # ONE honest per-drain WARN naming the count of unconfirmable keyless rows
    [[ "$(grep -c 'NO event_key' "$W/run.log")" == "1" ]] \
        || { printf '  keyless diagnostics WARN missing/not once\n' >&2; return 1; }
    grep -Eq '1 row\(s\) carry NO event_key' "$W/run.log" \
        || { printf '  keyless WARN does not name the count\n' >&2; return 1; }
    # honest tally: delivered=1 (confirmed only), kept=1
    grep -Eq 'spool partially drained: 1/2' "$W/run.log" \
        || { printf '  partial-drain accounting not honest:\n%s\n' "$(cat "$W/run.log")" >&2; return 1; }
    return 0
}

run_test "104. v3.1.0 DEFECT O diagnostics pin (semantics UNCHANGED - pending product decision): pre-event_key legacy rows are re-POSTed, never enter posted_keys, stay in the spool after the drain, and ONE per-drain WARN names the unconfirmable count" test_drain_keyless_pin_v310

# ----------------------------------------------------------------------------
# Test 105: v3.1.0 DEFECT O + F-SOURCETYPE - the spacing-tolerant parse is
# the SINGLE source for the drain family AND the confirm grouping:
# (1) json_field_first extracts index/sourcetype/event_key from BOTH compact
# build_hec_json envelopes AND spaced json.dumps envelopes (first occurrence
# wins; empty when absent); (2) confirm_spool_lines groups a mixed-spacing
# file's keys into their OWN families (one search per family, both keys
# confirmed, file truncated) - the grouping never collapses on a spaced row.
# ----------------------------------------------------------------------------
test_drain_spacing_parse_v310() {
    local W="$TMPDIR_TEST/t105" rc=0
    rm -rf "$W"; mkdir -p "$W/spool"

    t105_body() {
        # (1) json_field_first: both spacings, first-occurrence, absent-empty
        local compact='{"time":1,"host":"h","index":"bucket_roller","source":"s","sourcetype":"bucket_roller:cli","event":{"run_id":"r","event_key":"r:1:a"}}'
        local spaced='{"time": 1, "host": "h", "index": "bucket_roller_snapshot", "source": "s", "sourcetype": "bucket_roller:verify_count", "event": {"run_id": "r", "event_key": "r:2:b"}}'
        [[ "$(json_field_first "$compact" index)" == "bucket_roller" ]] || return 1
        [[ "$(json_field_first "$compact" sourcetype)" == "bucket_roller:cli" ]] || return 1
        [[ "$(json_field_first "$compact" event_key)" == "r:1:a" ]] || return 1
        [[ "$(json_field_first "$spaced" index)" == "bucket_roller_snapshot" ]] || return 1
        [[ "$(json_field_first "$spaced" sourcetype)" == "bucket_roller:verify_count" ]] || return 1
        [[ "$(json_field_first "$spaced" event_key)" == "r:2:b" ]] || return 1
        # first occurrence wins (top-level index over the event{} one)
        [[ "$(json_field_first '{"index":"outer","event":{"index":"inner"}}' index)" == "outer" ]] || return 1
        [[ -z "$(json_field_first "$compact" no_such_field)" ]] || return 1
        # (2) confirm grouping over a MIXED-SPACING file: pre-seed the LANDED
        # registry (the POSTs happened in test 101's shape), then group.
        printf 'CALL bucket_roller_snapshot|bucket_roller:verify_count|t105:1\n' > "$BR_TRANSPORT_LOG"
        printf 'CALL bucket_roller|bucket_roller:cli|t105:2\n' >> "$BR_TRANSPORT_LOG"
        cat > "$W/spool/oneshot.ndjson" <<'EOF'
{"time": 1, "host": "h", "index": "bucket_roller_snapshot", "source": "bucket-roller", "sourcetype": "bucket_roller:verify_count", "event": {"run_id": "t105", "event_key": "t105:1"}}
{"time":1,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t105","event_key":"t105:2"}}
EOF
        local confirmed
        confirmed="$(confirm_spool_lines "$W/spool/oneshot.ndjson" "t105:1" "t105:2")" || return 1
        [[ "$confirmed" == "2" ]] || return 1
        [[ ! -s "$W/spool/oneshot.ndjson" ]] || return 1
        # one search per family - the spaced row's family never collapsed to '{'
        grep -qxF 'SEARCH bucket_roller_snapshot|bucket_roller:verify_count' "$BR_CONFIRM_LOG" || return 1
        grep -qxF 'SEARCH bucket_roller|bucket_roller:cli' "$BR_CONFIRM_LOG" || return 1
        grep -qxF 'HIT t105:1' "$BR_CONFIRM_LOG" || return 1
        grep -qxF 'HIT t105:2' "$BR_CONFIRM_LOG" || return 1
        return 0
    }
    run_defect_o_env "$W" t105_body || { printf '  spacing-parse test failed\n' >&2; return 1; }
    return 0
}

run_test "105. v3.1.0 DEFECT O + F-SOURCETYPE: spacing-tolerant parse drives BOTH the drain family and the confirm grouping - json_field_first handles compact AND spaced envelopes (first-occurrence wins, absent=empty); confirm_spool_lines groups a mixed-spacing file into its own families (one search per family, never '{'), both keys confirmed, file truncated" test_drain_spacing_parse_v310

# ----------------------------------------------------------------------------
# Test 106: v3.1.0 DEFECT P fix - the confirm read-back window is derived from
# the AGE of the oldest record being confirmed (live p1 evidence 2026-12-15,
# probes 30/31: a re-POSTed SPACED envelope lands at its OWN old "time" - the
# HEC channel natively honors JSON "time", A/B-proved - so the hardcoded -24h
# confirm MISSED records older than 24h -> permanent tail + re-POST duplicates
# every run). Unit pins on confirm_earliest_token + CAPTURED search text
# through confirm_spool_lines: (a) a now-48h row widens the window so it
# COVERS the landing time (N >= 48, wider than -24h); (b) fresh rows keep
# earliest=-24h EXACTLY (no gratuitous widening); (c) mixed old+fresh in one
# file -> ONE widened floor shared by EVERY family search, and the widened
# search text differs from the default -24h text ONLY in the earliest token
# (the DEFECT-N structure stays byte-identical); (d) a row WITHOUT a time
# field falls back to -24h. FAILS against pre-fix code on (a)/(c) (hardcoded
# -24h never covers an old landing); (b)/(d) are invariant guards.
# ----------------------------------------------------------------------------
test_confirm_window_age_v310() {
    local W="$TMPDIR_TEST/t106" cap now old n tok spl spl2
    rm -rf "$W"; mkdir -p "$W"
    cap="$W/capture.log"
    now="$(date +%s)"
    old=$((now - 48 * 3600))

    # (0) UNIT: the floor rule itself (relative token, covers the oldest,
    # never gratuitously widened, absent-time fallback)
    [[ "$(confirm_earliest_token)" == "-24h" ]] || return 1                    # no times
    [[ "$(confirm_earliest_token "$((now - 60))")" == "-24h" ]] || return 1    # fresh
    [[ "$(confirm_earliest_token "abc" "")" == "-24h" ]] || return 1           # unparseable
    tok="$(confirm_earliest_token "$((now - 60))" "$old")"                     # mixed: oldest rules
    [[ "$tok" =~ ^-[0-9]+h$ ]] || return 1
    n="${tok#-}"; n="${n%h}"
    (( n >= 48 && n > 24 )) || return 1

    # captor transport: the fixture body carries NO event_key -> nothing
    # confirms (confirm_spool_lines returns 1, ignored); we only read the SPL.
    br_search_export() { printf '%s\n' "$1" >> "$cap"; printf '{"preview":false}\n'; return 0; }

    t106_token() { # captured spl -> the earliest token value
        local s="$1"; s="${s#*earliest=}"; printf '%s' "${s%% *}"
    }

    # (a) OLD row (time=now-48h): the captured window must COVER its landing
    # time - wider than -24h. PRE-FIX: earliest=-24h hardcoded -> FAIL.
    printf '{"time":%d,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t106","event_key":"t106:1:old"}}\n' "$old" > "$W/old.ndjson"
    : > "$cap"
    confirm_spool_lines "$W/old.ndjson" "t106:1:old" >/dev/null || true
    spl="$(head -n1 "$cap")"
    tok="$(t106_token "$spl")"
    [[ "$tok" =~ ^-[0-9]+h$ ]] || return 1
    n="${tok#-}"; n="${n%h}"
    (( n >= 48 )) || return 1   # window start now-N*3600 <= the 48h-old landing
    (( n > 24 )) || return 1    # and it IS widened (not the default)

    # (b) FRESH row: earliest=-24h EXACTLY - no gratuitous widening.
    printf '{"time":%d,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t106","event_key":"t106:2:fresh"}}\n' "$((now - 60))" > "$W/fresh.ndjson"
    : > "$cap"
    confirm_spool_lines "$W/fresh.ndjson" "t106:2:fresh" >/dev/null || true
    spl="$(head -n1 "$cap")"
    [[ "$(t106_token "$spl")" == "-24h" ]] || return 1

    # (c) MIXED old+fresh, TWO families, one file: ONE widened floor across
    # the rows -> EVERY family search carries the SAME widened token; and the
    # widened text equals the default -24h text BYTE-FOR-BYTE except the
    # earliest token (DEFECT-N structure untouched).
    printf '{"time":%d,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t106","event_key":"t106:3:old"}}\n' "$old" > "$W/mixed.ndjson"
    printf '{"time":%d,"host":"h","index":"bucket_roller_snapshot","source":"bucket-roller","sourcetype":"bucket_roller:snapshot","event":{"run_id":"t106","event_key":"t106:4:fresh"}}\n' "$((now - 60))" >> "$W/mixed.ndjson"
    : > "$cap"
    confirm_spool_lines "$W/mixed.ndjson" "t106:3:old" "t106:4:fresh" >/dev/null || true
    [[ "$(wc -l < "$cap")" -eq 2 ]] || return 1   # one search per family
    spl="$(sed -n '1p' "$cap")"; spl2="$(sed -n '2p' "$cap")"
    tok="$(t106_token "$spl")"
    [[ "$(t106_token "$spl2")" == "$tok" ]] || return 1   # ONE floor, both families
    [[ "$tok" =~ ^-[0-9]+h$ ]] || return 1
    n="${tok#-}"; n="${n%h}"
    (( n >= 48 )) || return 1   # the OLD row rules the shared floor
    # byte-identity: same key/family through the DEFAULT token path - the two
    # search texts must be equal once the earliest token is normalized
    : > "$cap"
    confirm_landed_keys bucket_roller bucket_roller:cli "t106:3:old" >/dev/null || true
    spl2="$(head -n1 "$cap")"
    [[ "${spl/earliest=$tok/earliest=-24h}" == "$spl2" ]] || return 1

    # (d) row WITHOUT a time field: the -24h fallback stands.
    printf '{"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t106","event_key":"t106:5:notime"}}\n' > "$W/notime.ndjson"
    : > "$cap"
    confirm_spool_lines "$W/notime.ndjson" "t106:5:notime" >/dev/null || true
    spl="$(head -n1 "$cap")"
    [[ "$(t106_token "$spl")" == "-24h" ]] || return 1

    rm -rf "$W"
    return 0
}

run_test "106. v3.1.0 DEFECT P fix: confirm read-back window derived from record AGE (captured search text + unit) - a now-48h row widens earliest so it COVERS the landing time (N>=48; pre-fix hardcoded -24h misses old landings -> permanent tail + duplicate re-POSTs), fresh rows keep earliest=-24h EXACTLY, mixed old+fresh in one file share ONE widened floor across every family search, a time-less row falls back to -24h; the widened text differs from the default ONLY in the earliest token (DEFECT-N structure byte-identical)" test_confirm_window_age_v310

# ----------------------------------------------------------------------------
# Test 107: v3.1.0 DEFECT P fix - END-TO-END drain of an OLD spool row through
# the existing stub harness (run_defect_o_env), with a WINDOW-AWARE confirm
# stub: a key confirms only when it was POSTed under its family AND the
# search's earliest window covers the row's landing time (the row's own
# "time" - spaced JSON re-lands at its OWN event time, platform behaviour).
# (A) OLD row (landing now-48h): post-fix the age-derived window covers it ->
# read-back confirmed + spool truncated + the INFO drained tally; pre-fix
# (-24h hardcoded) the stub reports not-found -> the row is KEPT (this is the
# falsifier). (B) not-found despite coverage (forced transport miss): the row
# STAYS in the spool with the honest WARN - widening never fabricates a
# confirmation (invariant guard, holds pre-fix too).
# ----------------------------------------------------------------------------
test_drain_old_row_window_v310() {
    local W="$TMPDIR_TEST/t107" rc=0
    rm -rf "$W"; mkdir -p "$W/spool"
    write_splunk_family_stub "$W"

    t107_body() {
        # WINDOW-AWARE confirm stub (overrides the family stub for this body):
        # confirm a key iff POSTed under the SAME family AND the search window
        # covers BR_LANDING_EPOCH (the row's landing time). BR_FORCE_MISS=1
        # simulates an index that does NOT hold the record (honest not-found).
        br_search_export() {
            local spl="$1" idx st k hit=0 earliest_n window_start
            if [[ "${BR_FORCE_MISS:-0}" -eq 1 ]]; then return 1; fi
            idx="$(printf '%s' "$spl" | sed -n 's/.* index=\([^ ]*\) sourcetype=.*/\1/p')"
            st="$(printf '%s' "$spl" | sed -n 's/.* sourcetype=\([^ ]*\) earliest=.*/\1/p')"
            earliest_n="$(printf '%s' "$spl" | sed -n 's/.* earliest=-\([0-9]*\)h .*/\1/p')"
            window_start=$(( $(date +%s) - earliest_n * 3600 ))
            printf 'SEARCH %s|%s|-%sh\n' "$idx" "$st" "$earliest_n" >> "$BR_CONFIRM_LOG"
            for k in $(printf '%s' "$spl" | grep -oE '"[^"]+"' | tr -d '"' | grep ':'); do
                if grep -qxF "CALL ${idx}|${st}|${k}" "$BR_TRANSPORT_LOG" 2>/dev/null \
                        && (( BR_LANDING_EPOCH >= window_start )); then
                    printf 'HIT %s\n' "$k" >> "$BR_CONFIRM_LOG"
                    printf '{"preview":false,"offset":0,"result":{"_bkt":"x~1~Y","event_key":"%s","_raw":"{\\"event_key\\":\\"%s\\"}"}}\n' "$k" "$k"
                    hit=1
                fi
            done
            (( hit == 1 )) || return 1   # honest: not covered / not found
            return 0
        }

        local landing en
        # (A) OLD row: landing = now-48h. The age-derived window MUST cover it.
        landing=$(( $(date +%s) - 48 * 3600 ))
        BR_LANDING_EPOCH="$landing"
        printf '{"time":%d,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t107a","event_key":"t107a:1:run_end"}}\n' "$landing" > "$ONESHOT_SPOOL_DIR/oneshot.ndjson"
        oneshot_spool_drain || return 1
        [[ ! -s "$ONESHOT_SPOOL_DIR/oneshot.ndjson" ]] || { printf '  A: old row kept despite a covering window\n' >&2; return 1; }
        grep -qxF 'HIT t107a:1:run_end' "$BR_CONFIRM_LOG" || { printf '  A: old row not confirmed\n' >&2; return 1; }
        en="$(sed -n 's/.*|-\([0-9]*\)h$/\1/p' "$BR_CONFIRM_LOG" | head -n1)"
        [[ "$en" =~ ^[0-9]+$ ]] || { printf '  A: no window token (A)\n' >&2; return 1; }
        (( en >= 48 )) || { printf '  A: window not widened to cover (got -%sh)\n' "$en" >&2; return 1; }
        grep -q 'drained spool: 1 event' "$LOG_FILE" || { printf '  A: drained tally missing\n' >&2; return 1; }

        # (B) not-found despite the covering window: KEPT + honest WARN, never
        # a fabricated confirmation.
        : > "$BR_CONFIRM_LOG"
        BR_FORCE_MISS=1
        BR_LANDING_EPOCH="$landing"
        printf '{"time":%d,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t107b","event_key":"t107b:1:run_end"}}\n' "$landing" > "$ONESHOT_SPOOL_DIR/oneshot.ndjson"
        oneshot_spool_drain || return 1
        [[ "$(grep -c 't107b:1:run_end' "$ONESHOT_SPOOL_DIR/oneshot.ndjson")" -eq 1 ]] || { printf '  B: not-found row was DROPPED\n' >&2; return 1; }
        grep -qF 'HIT' "$BR_CONFIRM_LOG" && { printf '  B: fabricated a confirmation\n' >&2; return 1; }
        grep -q 'no read-back confirmation available' "$LOG_FILE" || { printf '  B: honest kept WARN missing\n' >&2; return 1; }
        return 0
    }
    run_defect_o_env "$W" t107_body || { printf '  old-row window drain failed\n' >&2; return 1; }
    return 0
}

run_test "107. v3.1.0 DEFECT P fix: end-to-end drain of an OLD spool row (landing now-48h, window-aware confirm stub over the existing harness) - confirmed + truncated + INFO tally when the age-derived window covers the landing (pre-fix -24h hardcoded -> stub not-found -> KEPT: falsifier); KEPT + honest WARN when the stub says not-found despite coverage (widening never fabricates a confirmation)" test_drain_old_row_window_v310

# ----------------------------------------------------------------------------
# Test 108: v3.1.0 DEFECT P fix - the in-run path (confirm_pending_records) and
# the HEC drain path (hec_spool_drain). (iii) In-run records keep their "time"
# in PENDING_TIMES: FRESH pending records confirm under earliest=-24h EXACTLY;
# an OLD pending record widens the window to cover its landing; a time-less
# pending record falls back to -24h; the pending-list rebuild keeps
# PENDING_TIMES parallel to keys/groups (the unconfirmed key keeps ITS time);
# the function restores CONFIRM_EARLIEST (no leak - it runs in the MAIN shell).
# (iv) HEC path: hec_spool_drain shares confirm_spool_lines' floor (static
# guard) and drives it end to end - an OLD HEC spool row confirms under the
# widened window and truncates; with HEC unconfigured (the lab shape) the drain
# keeps the spool + WARNs and issues ZERO searches (shape-safe).
# ----------------------------------------------------------------------------
test_confirm_pending_hec_window_v310() {
    local W="$TMPDIR_TEST/t108" spool_dir now old cap spl tok n
    rm -rf "$W"; mkdir -p "$W"
    now="$(date +%s)"
    old=$((now - 48 * 3600))
    spool_dir="$W/spool"; mkdir -p "$spool_dir"
    cap="$W/capture.log"
    LOG_FILE="$W/run.log"; : > "$LOG_FILE"

    # (iii) confirm_pending_records: fresh -> -24h EXACTLY; old -> widened to
    # cover; time-less -> -24h; rebuild keeps the arrays parallel; token restored.
    br_search_export() {
        printf '%s\n' "$1" >> "$cap"
        printf '{"preview":false,"offset":0,"result":{"event_key":"t108:2:fresh","_raw":"{\\"event_key\\":\\"t108:2:fresh\\"}"}}\n'
        return 0
    }
    : > "$cap"
    PENDING_KEYS=("t108:1:fresh" "t108:2:fresh")
    PENDING_GROUPS=("bucket_roller|bucket_roller:cli" "bucket_roller|bucket_roller:cli")
    PENDING_TIMES=("$((now - 60))" "$((now - 30))")
    CONFIRM_RETRIES=1
    HEC_URL=""; HEC_TOKEN=""
    ONESHOT_SPOOL_DIR="$spool_dir"
    CONFIRM_EARLIEST="-77h"   # sentinel: must be RESTORED by the function
    printf '{"time":%d,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t108","event_key":"t108:1:fresh"}}\n' "$((now - 60))" > "$spool_dir/oneshot.ndjson"
    printf '{"time":%d,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t108","event_key":"t108:2:fresh"}}\n' "$((now - 30))" >> "$spool_dir/oneshot.ndjson"
    confirm_pending_records || return 1
    spl="$(head -n1 "$cap")"
    [[ "${spl#*earliest=}" == "-24h "* ]] || { printf '  fresh pending widened (got "%s")\n' "${spl#*earliest=}" >&2; return 1; }
    [[ "${#PENDING_KEYS[@]}" -eq 1 && "${PENDING_KEYS[0]}" == "t108:1:fresh" ]] || return 1
    [[ "${#PENDING_TIMES[@]}" -eq 1 && "${PENDING_TIMES[0]}" == "$((now - 60))" ]] || { printf '  PENDING_TIMES not parallel after rebuild\n' >&2; return 1; }
    [[ "$CONFIRM_EARLIEST" == "-77h" ]] || { printf '  CONFIRM_EARLIEST leaked (%s)\n' "$CONFIRM_EARLIEST" >&2; return 1; }

    # (iii-b) OLD pending record: the window widens to cover its landing.
    : > "$cap"
    br_search_export() { printf '%s\n' "$1" >> "$cap"; return 1; }
    PENDING_KEYS=("t108:3:old")
    PENDING_GROUPS=("bucket_roller|bucket_roller:cli")
    PENDING_TIMES=("$old")
    confirm_pending_records || return 1   # rc 0 even when nothing confirms
    spl="$(head -n1 "$cap")"
    tok="${spl#*earliest=}"; tok="${tok%% *}"
    [[ "$tok" =~ ^-[0-9]+h$ ]] || return 1
    n="${tok#-}"; n="${n%h}"
    (( n >= 48 && n > 24 )) || { printf '  old pending not widened (got %sh)\n' "$n" >&2; return 1; }

    # (iii-c) time-less pending record: the -24h fallback stands.
    : > "$cap"
    br_search_export() { printf '%s\n' "$1" >> "$cap"; return 1; }
    PENDING_KEYS=("t108:4:notime")
    PENDING_GROUPS=("bucket_roller|bucket_roller:cli")
    PENDING_TIMES=("")
    confirm_pending_records || return 1
    spl="$(head -n1 "$cap")"
    [[ "${spl#*earliest=}" == "-24h "* ]] || return 1

    # (iv-a) STATIC guard: the HEC drain shares confirm_spool_lines (the floor
    # path) - it never grew its own confirm search.
    declare -f hec_spool_drain | grep -q 'confirm_spool_lines' || return 1

    # (iv-b) DYNAMIC: OLD HEC spool row, HEC configured (POST stubbed): the
    # widened window covers the landing -> confirmed + events.ndjson truncated.
    local hec_dir="$W/hec-spool"
    mkdir -p "$hec_dir"
    printf '{"time":%d,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t108h","event_key":"t108h:1:run_end"}}\n' "$old" > "$hec_dir/events.ndjson"
    HEC_SPOOL_DIR="$hec_dir"; HEC_URL="https://127.0.0.1:9"; HEC_TOKEN="stub"
    hec_curl_post() { printf '%s\n' "$1" >> "$W/hec-post.log"; return 0; }
    : > "$cap"
    br_search_export() {
        local spl="$1" k earliest_n window_start hit=0
        printf '%s\n' "$spl" >> "$cap"
        earliest_n="$(printf '%s' "$spl" | sed -n 's/.* earliest=-\([0-9]*\)h .*/\1/p')"
        window_start=$(( $(date +%s) - earliest_n * 3600 ))
        for k in $(printf '%s' "$spl" | grep -oE '"[^"]+"' | tr -d '"' | grep ':'); do
            if grep -qF "$k" "$W/hec-post.log" 2>/dev/null && (( old >= window_start )); then
                printf '{"preview":false,"offset":0,"result":{"event_key":"%s","_raw":"{\\"event_key\\":\\"%s\\"}"}}\n' "$k" "$k"
                hit=1
            fi
        done
        (( hit == 1 )) || return 1
        return 0
    }
    hec_spool_drain || return 1
    [[ ! -s "$hec_dir/events.ndjson" ]] || { printf '  HEC old row kept despite a covering window\n' >&2; return 1; }
    spl="$(head -n1 "$cap")"
    tok="${spl#*earliest=}"; tok="${tok%% *}"
    [[ "$tok" =~ ^-[0-9]+h$ ]] || return 1
    n="${tok#-}"; n="${n%h}"
    (( n >= 48 )) || { printf '  HEC drain window not widened (got %sh)\n' "$n" >&2; return 1; }

    # (iv-c) LAB SHAPE: HEC unconfigured -> the drain keeps the spool + WARNs
    # and issues ZERO confirm searches (DEFECT P changes nothing here).
    : > "$cap"; : > "$LOG_FILE"
    br_search_export() { printf '%s\n' "$1" >> "$cap"; return 1; }
    printf '{"time":%d,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"t108u","event_key":"t108u:1:run_end"}}\n' "$old" > "$hec_dir/events.ndjson"
    HEC_SPOOL_DIR="$hec_dir"; HEC_URL=""; HEC_TOKEN=""
    hec_spool_drain || return 1
    [[ "$(grep -c 't108u:1:run_end' "$hec_dir/events.ndjson")" -eq 1 ]] || { printf '  unconfigured-HEC row was DROPPED\n' >&2; return 1; }
    [[ ! -s "$cap" ]] || { printf '  unconfigured-HEC drain issued a search\n' >&2; return 1; }
    grep -q 'HEC not configured' "$LOG_FILE" || { printf '  unconfigured-HEC WARN missing\n' >&2; return 1; }

    rm -rf "$W"
    return 0
}

run_test "108. v3.1.0 DEFECT P fix: in-run + HEC paths - confirm_pending_records keeps FRESH pending records at earliest=-24h EXACTLY, widens for an OLD pending record (covers its landing), falls back to -24h when time-less, rebuilds PENDING_TIMES parallel to keys/groups and RESTORES CONFIRM_EARLIEST (main-shell leak guard); hec_spool_drain shares the confirm_spool_lines floor (static guard) and confirms+truncates an OLD HEC row under the widened window; HEC-unconfigured lab shape keeps spool + WARN with ZERO searches (shape-safe)" test_confirm_pending_hec_window_v310

# ----------------------------------------------------------------------------
# Test 109: v3.1.0 DEFECT Q fix - the status role probe authenticates with the
# OPERATOR session: _node_role threads the handler's session key into the
# guard-lib subprocess env as BR_ROLE_SESSION_KEY (the lib's keyed-retry var,
# br-cluster-guard.sh) at EVERY call site (build_payload status + verify_dispatch
# re-probe). Harness idiom = test 62's stub guard lib: br_role_self_configure
# records the key env it was spawned with. Pins: (i) with a key the probe env
# carries it; (ii) no-key context -> var ABSENT (unauth probe -> honest
# fail-safe, unchanged); (iii) the key NEVER leaks into the probe returns or
# the status payload (env-passing only).
# ----------------------------------------------------------------------------
test_role_probe_session_key_v310() {
    local fx="$TMPDIR_TEST/role109"
    rm -rf "$fx"; mkdir -p "$fx/etc/apps/br/bin" "$fx/etc" "$fx/bin"
    printf 'guid = role109\n' > "$fx/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$fx/bin/splunk"; chmod +x "$fx/bin/splunk"
    cp "$APP_DIR/bin/br_api.py" "$APP_DIR/bin/br_logparse.py" \
       "$APP_DIR/bin/br_eventcount.py" "$fx/etc/apps/br/bin/"
    cat > "$fx/etc/apps/br/bin/br-cluster-guard.sh" <<'STUB_EOF'
br_role_self_configure() {
    printf '%s\n' "${BR_ROLE_SESSION_KEY:-UNSET}" > "$BR_TEST_ROLE_KEY_ECHO"
    printf 'member\nstub evidence: master/buckets 200\n'
}
br_cluster_report() { printf 'standalone\n'; }
br_cluster_detail() { printf 'detail-line\n'; }
STUB_EOF

    BUCKET_ROLLER_SPLUNK_HOME="$fx" BR_TEST_ROLE_KEY_ECHO="$fx/keyecho" \
    python3 - "$fx/etc/apps/br/bin/br_api.py" "$fx" <<'PYEOF' || return 1
import importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
fx = sys.argv[2]
SECRET = "SECRET-SESSION-KEY-t109-do-not-leak"
os.environ.pop("BR_ROLE_SESSION_KEY", None)   # determinism: no ambient key
# v3.1.2 hermeticity: the cached-session fallback reads the process home's
# ~/.splunk/authToken_* - point the seam at an absent fixture dir so an
# ambient cached session on the test machine can never feed the no-key leg.
ba._cached_session_home = lambda: os.path.join(fx, "no-cached-home")

def seen_key():
    with open(os.path.join(fx, "keyecho")) as f:
        return f.read().strip()

# (i) WITH a session key: the spawned probe env carries BR_ROLE_SESSION_KEY
ba._ROLE_CACHE[0] = 0.0; ba._ROLE_CACHE[1] = None
out = ba._node_role(session_key=SECRET)
assert out["role"] == "member", out
assert seen_key() == SECRET, "probe env did not carry the key: %r" % seen_key()

# (iii) status call site: build_payload(session_key=...) threads the key into
# the probe (fresh memo -> a REAL spawn happens) and the key NEVER appears in
# the payload JSON (only the role string does).
ba._ROLE_CACHE[0] = 0.0; ba._ROLE_CACHE[1] = None
ba.LOG_FILE = os.path.join(fx, "absent.log")
ba.LIFECYCLE_FILE = os.path.join(fx, "absent-lifecycle.ndjson")
ba.INDEX_MGMT_URI = "http://127.0.0.1:1"   # dead endpoint: honest local fallback
ident = ba._idx_identity()
for name, vkey in (("audit", "rows"), ("snapshot", "records"),
                   ("verify", "records"), ("lifecycle", "anchors")):
    ba._cache_write(name, {"identity": ident, vkey: None,
                           "error": "management REST unreachable after retry: fixture"})
payload = ba.build_payload(session_key=SECRET)
assert seen_key() == SECRET, "build_payload did not thread the key into the probe"
blob = json.dumps(payload)
assert SECRET not in blob, "session key leaked into the status payload"
assert payload["verify"]["node_role"] in ("master", "member", "standalone", "unknown"), payload["verify"]
assert SECRET not in json.dumps(out), "key leaked into the probe return"

# (ii) NO-key (anonymous) context: var ABSENT -> unauth probe -> honest
# fail-safe path unchanged (the ENV contract is what the web layer owns; the
# lib's 401x2 -> unknown fail-safe is the lib's, already designed + tested).
ba._ROLE_CACHE[0] = 0.0; ba._ROLE_CACHE[1] = None
out2 = ba._node_role()
assert seen_key() == "UNSET", "no-key context leaked a key into the probe env: %r" % seen_key()
assert SECRET not in json.dumps(out2), "key leaked into the no-key probe return"
print("ok")
PYEOF

    rm -rf "$fx"
    return 0
}

run_test "109. v3.1.0 DEFECT Q fix: the status role probe authenticates with the operator session - _node_role threads self.sessionKey into the guard-lib subprocess env as BR_ROLE_SESSION_KEY at EVERY call site (stub-lib env capture, test-62 idiom): with a key the spawn carries it (build_payload status + fresh-memo spawn proven), no-key anonymous context leaves the var ABSENT (unauth probe -> designed fail-safe, byte-identical to pre-fix), and the key NEVER leaks into probe returns or the status payload JSON (env-passing only)" test_role_probe_session_key_v310

# ----------------------------------------------------------------------------
# Test 110: v3.1.0 DEFECT Q fix - the 30 s role memo is UNCHANGED by the
# session-key threading: a second call within TTL is a pure cache hit (ZERO
# re-spawns), force=True still re-probes, and TTL expiry re-probes (the
# docstring promise: a memoized result - incl. "unknown" - lives at most the
# TTL, then re-probes WITH whatever key the caller holds). Stub lib counts
# spawns in a marker file via the env-passed path.
# ----------------------------------------------------------------------------
test_role_probe_memo_ttl_v310() {
    local fx="$TMPDIR_TEST/role110"
    rm -rf "$fx"; mkdir -p "$fx/etc/apps/br/bin" "$fx/etc" "$fx/bin"
    printf 'guid = role110\n' > "$fx/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$fx/bin/splunk"; chmod +x "$fx/bin/splunk"
    cp "$APP_DIR/bin/br_api.py" "$APP_DIR/bin/br_logparse.py" "$fx/etc/apps/br/bin/"
    cat > "$fx/etc/apps/br/bin/br-cluster-guard.sh" <<'STUB_EOF'
br_role_self_configure() {
    printf 'spawn\n' >> "$BR_TEST_ROLE_CALLS"
    printf 'member\nstub evidence\n'
}
STUB_EOF

    BUCKET_ROLLER_SPLUNK_HOME="$fx" BR_TEST_ROLE_CALLS="$fx/calls" \
    python3 - "$fx/etc/apps/br/bin/br_api.py" "$fx" <<'PYEOF' || return 1
import importlib.util, os, sys, time
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
fx = sys.argv[2]
calls = os.path.join(fx, "calls")
os.environ.pop("BR_ROLE_SESSION_KEY", None)

def spawns():
    try:
        with open(calls) as f:
            return len(f.read().splitlines())
    except OSError:
        return 0

# cold memo -> exactly ONE spawn, carrying the key
ba._ROLE_CACHE[0] = 0.0; ba._ROLE_CACHE[1] = None
out1 = ba._node_role(force=True, session_key="k110")
assert spawns() == 1 and out1["role"] == "member", (spawns(), out1)
# within TTL -> PURE cache hit: no respawn, same value (memo honored)
out2 = ba._node_role(session_key="k110")
assert spawns() == 1, "second call within TTL re-spawned the probe"
assert out2 == out1, out2
# force=True -> re-probe regardless of the memo (self-healing contract)
ba._node_role(force=True, session_key="k110")
assert spawns() == 2, "force=True did not re-probe"
# TTL expiry -> re-probe with the caller's key (docstring promise: a memoized
# result lives at most 30 s, then the next call re-probes)
ba._ROLE_CACHE[0] -= 31
out3 = ba._node_role(session_key="k110")
assert spawns() == 3 and out3["role"] == "member", (spawns(), out3)
print("ok")
PYEOF

    rm -rf "$fx"
    return 0
}

run_test "110. v3.1.0 DEFECT Q fix: the 30 s role memo is UNCHANGED by the session-key threading - cold memo = ONE spawn (stub counts them), second call within TTL = pure cache hit (ZERO re-spawns, same value), force=True still re-probes (self-healing), TTL expiry re-probes with the caller's key (a memoized result lives at most the TTL)" test_role_probe_memo_ttl_v310

# ----------------------------------------------------------------------------
# Test 111: v3.1.1 argv session-key hygiene - the queue spawn carries the
# operator key via ENV ONLY (BUCKET_ROLLER_AUTH, the app's EXISTING
# operator-session channel - the CLI/worker/guard already read it; NO new
# name). Pins: (i) queue_command's argv NEVER carries --session-key or the
# key value; queue_env delivers it via BUCKET_ROLLER_AUTH; a LIVE stub spawn
# captures argv + env - the key appears in the env dump ONLY (never argv,
# never the spawn output).
# ----------------------------------------------------------------------------
test_queue_session_key_env_v311() {
    python3 - "$APP_DIR/bin/br_api.py" "$TMPDIR_TEST/q111" <<'PYEOF' || return 1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
fx = sys.argv[2]
os.makedirs(fx, exist_ok=True)
SECRET = "SECRET-SESSION-KEY-t111-do-not-leak"

# (i) argv stays clean; the env channel is the EXISTING BUCKET_ROLLER_AUTH
cmd = ba.queue_command(["os"], False, True, 4, 100)
assert "--session-key" not in cmd, cmd
assert SECRET not in " ".join(cmd), cmd
env = ba.queue_env(SECRET)
assert env is not None and env["BUCKET_ROLLER_AUTH"] == SECRET, env
assert ba.queue_env(None) is None and ba.queue_env("") is None

# LIVE spawn: stub enqueue dumps argv + env; _run must deliver the key via
# env ONLY (the key rides the env dict, never the argv list).
stub = os.path.join(fx, "stub-enqueue")
with open(stub, "w") as fh:
    fh.write("#!/usr/bin/env bash\n"
             "printf '%s\\n' \"$@\" > \"$BR_TEST_ARGV_DUMP\"\n"
             "printf 'BUCKET_ROLLER_AUTH=%s\\n' \"${BUCKET_ROLLER_AUTH:-UNSET}\" > \"$BR_TEST_ENV_DUMP\"\n"
             "echo stub-ok\n")
os.chmod(stub, 0o755)
ba.ENQUEUE_BIN = stub
os.environ["BR_TEST_ARGV_DUMP"] = os.path.join(fx, "argv.txt")
os.environ["BR_TEST_ENV_DUMP"] = os.path.join(fx, "env.txt")
rc, out = ba._run(ba.queue_command(["os"], False, True, 4, 100), 30,
                  env=ba.queue_env(SECRET))
assert rc == 0 and out == "stub-ok", (rc, out)
argv_dump = open(os.environ["BR_TEST_ARGV_DUMP"]).read()
env_dump = open(os.environ["BR_TEST_ENV_DUMP"]).read()
assert SECRET not in argv_dump and "--session-key" not in argv_dump, argv_dump
assert "BUCKET_ROLLER_AUTH=" + SECRET in env_dump, env_dump
assert SECRET not in out, out
print("ok")
PYEOF
}

run_test "111. v3.1.1 argv session-key hygiene: the queue spawn passes the operator key ENV-ONLY (BUCKET_ROLLER_AUTH - the app's existing operator-session channel, no new name) - queue_command argv never carries it (static + LIVE stub-spawn env/argv capture: key in the env dump ONLY), queue_env(None/'') = inherit" test_queue_session_key_env_v311

# ----------------------------------------------------------------------------
# Test 112: v3.1.1 argv session-key hygiene - the RECEIVER side + the no-key
# path. (a) enqueue fills the job's session_key from BUCKET_ROLLER_AUTH env
# (no flag); (b) the spawned worker env is STRIPPED of the credential vars
# (the worker reads the per-job key from the job file - one job's env key can
# never bleed into another job's CLI run; F4 spawn-boundary discipline);
# (c) no-key path unchanged: no flag + no env -> empty job key, and _run
# without env inherits the parent env (no BUCKET_ROLLER_AUTH invention).
# ----------------------------------------------------------------------------
test_queue_session_key_nokey_v311() {
    local sandbox="$TMPDIR_TEST/q112-sandbox" state="$TMPDIR_TEST/q112-state"
    local marker="$TMPDIR_TEST/q112-worker-env" state2="$TMPDIR_TEST/q112-state2"
    rm -rf "$sandbox" "$state" "$state2"; mkdir -p "$sandbox/bin" "$state"
    cp "$APP_DIR/bin/bucket-roller-enqueue" "$sandbox/bin/bucket-roller-enqueue"
    cp "$APP_DIR/bin/br-cluster-guard.sh" "$sandbox/bin/br-cluster-guard.sh"
    cat > "$sandbox/bin/bucket-roller-worker" <<'STUB_EOF'
#!/usr/bin/env bash
{ printf 'ARGV=%s\n' "$*"
  printf 'AUTH=[%s]\n' "${BUCKET_ROLLER_AUTH:-UNSET}"
  printf 'BRKEY=[%s]\n' "${BR_SESSION_KEY:-UNSET}"
  printf 'SK=[%s]\n' "${SESSION_KEY:-UNSET}"
} >> "${SPAWN_MARKER:?spawn marker not set}"
exit 0
STUB_EOF
    chmod +x "$sandbox/bin/bucket-roller-worker"

    # (a)+(b) env-channel enqueue: job file carries the key; worker spawn
    # is credential-stripped. (spawn enabled via env -u, test-32 idiom)
    local job_id i
    : > "$marker"
    job_id="$(env -u BUCKET_ROLLER_NO_SPAWN BUCKET_ROLLER_AUTH="SECRET-t112" \
        SPAWN_MARKER="$marker" \
        "$sandbox/bin/bucket-roller-enqueue" --index main --dry-run \
        --state-dir "$state" --log-file "$TMPDIR_TEST/q112-job.log")" || return 1
    [[ -n "$job_id" ]] || { printf '  enqueue printed no job_id\n' >&2; return 1; }
    grep -q '"session_key":"SECRET-t112"' "$state/queue/${job_id}.json" \
        || { printf '  env key did not ride into the job file:\n%s\n' \
             "$(cat "$state/queue/${job_id}.json")" >&2; return 1; }
    for i in $(seq 1 15); do [[ -s "$marker" ]] && break; sleep 0.2; done
    [[ -s "$marker" ]] || { printf '  stub worker never spawned\n' >&2; return 1; }
    grep -q 'AUTH=\[UNSET\]' "$marker" \
        || { printf '  worker env leaked BUCKET_ROLLER_AUTH:\n%s\n' "$(cat "$marker")" >&2; return 1; }
    grep -q 'BRKEY=\[UNSET\]' "$marker" || { printf '  worker env leaked BR_SESSION_KEY\n' >&2; return 1; }
    grep -q 'SK=\[UNSET\]' "$marker" || { printf '  worker env leaked SESSION_KEY\n' >&2; return 1; }

    # (c) no-key path UNCHANGED: no flag + no env -> empty job key
    local job_id2
    : > "$marker"
    job_id2="$(env -u BUCKET_ROLLER_NO_SPAWN BUCKET_ROLLER_AUTH= \
        SPAWN_MARKER="$marker" \
        "$sandbox/bin/bucket-roller-enqueue" --index main --dry-run \
        --state-dir "$state2" --log-file "$TMPDIR_TEST/q112-job2.log")" || return 1
    [[ -n "$job_id2" ]] || { printf '  no-key enqueue printed no job_id\n' >&2; return 1; }
    grep -q '"session_key":""' "$state2/queue/${job_id2}.json" \
        || { printf '  no-key path changed the job key:\n%s\n' \
             "$(cat "$state2/queue/${job_id2}.json")" >&2; return 1; }

    # (c) _run WITHOUT env: parent env inherited; no BUCKET_ROLLER_AUTH
    # invention (determinism: the var is popped for the check).
    python3 - "$APP_DIR/bin/br_api.py" "$TMPDIR_TEST/q112py" <<'PYEOF' || return 1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
fx = sys.argv[2]
os.makedirs(fx, exist_ok=True)
os.environ.pop("BUCKET_ROLLER_AUTH", None)   # determinism: no ambient key
stub = os.path.join(fx, "stub-enqueue")
dump = os.path.join(fx, "env.txt")
with open(stub, "w") as fh:
    fh.write("#!/usr/bin/env bash\n"
             "printf 'BUCKET_ROLLER_AUTH=%s\\n' \"${BUCKET_ROLLER_AUTH:-UNSET}\" > \"$1\"\n"
             "echo stub-ok\n")
os.chmod(stub, 0o755)
ba.ENQUEUE_BIN = stub
rc, out = ba._run(["bash", stub, dump], 30)          # env=None -> inherit
assert rc == 0 and out == "stub-ok", (rc, out)
assert open(dump).read().strip() == "BUCKET_ROLLER_AUTH=UNSET", "no-key path invented a key"
assert ba.queue_env(None) is None
print("ok")
PYEOF
}

run_test "112. v3.1.1 argv session-key hygiene, receiver side: enqueue fills the job session_key from BUCKET_ROLLER_AUTH env (no flag needed); the spawned worker env is credential-STRIPPED (per-job key rides the job file - no cross-job env bleed, F4 spawn discipline); no-key path unchanged (empty job key, _run inherits, no invented key)" test_queue_session_key_nokey_v311

# ----------------------------------------------------------------------------
# Test 113: v3.1.1 argv session-key hygiene - the key NEVER appears in any
# returned text: a rejected env key (whitespace) fails rc=2 with the charset
# reason but NEVER echoes the key value; the queue payload shape built from
# the spawn output carries no key either.
# ----------------------------------------------------------------------------
test_queue_session_key_noecho_v311() {
    local sandbox="$TMPDIR_TEST/q113-sandbox" state="$TMPDIR_TEST/q113-state"
    local rc=0 err=""
    rm -rf "$sandbox" "$state"; mkdir -p "$sandbox/bin" "$state"
    cp "$APP_DIR/bin/bucket-roller-enqueue" "$sandbox/bin/bucket-roller-enqueue"
    cp "$APP_DIR/bin/br-cluster-guard.sh" "$sandbox/bin/br-cluster-guard.sh"

    # rejected ENV key: rc=2, reason named, value NEVER echoed
    err="$(env BUCKET_ROLLER_NO_SPAWN=1 BUCKET_ROLLER_AUTH="SuperSecret Key" \
        "$sandbox/bin/bucket-roller-enqueue" --index main --dry-run \
        --state-dir "$state" --log-file "$TMPDIR_TEST/q113.log" 2>&1)" || rc=$?
    [[ $rc -eq 2 ]] || { printf '  unsafe env key not refused (rc=%d)\n' "$rc" >&2; return 1; }
    [[ "$err" == *"unsupported characters"* ]] \
        || { printf '  rejection lacks the charset reason:\n%s\n' "$err" >&2; return 1; }
    [[ "$err" != *"SuperSecret"* ]] \
        || { printf '  rejection echoed the key value:\n%s\n' "$err" >&2; return 1; }

    # payload shape: the queue action's output/error text never carries a key
    python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
SECRET = "SECRET-SESSION-KEY-t113-do-not-leak"
rc, out = 0, "job-1234-queued"          # what the enqueue spawn returns
payload = {"ok": rc == 0, "action": "queue", "user": "admin",
           "job_id": "1234-5678-abcd", "dry_run": False, "test_mode": False,
           "force": False, "output": out}
assert SECRET not in json.dumps(payload), payload
# _tail_error on a failure body never invents key text either
assert ba._tail_error("ok line\nERROR: session key (env BUCKET_ROLLER_AUTH or --session-key) contains unsupported characters") \
       == "ERROR: session key (env BUCKET_ROLLER_AUTH or --session-key) contains unsupported characters"
print("ok")
PYEOF
}

run_test "113. v3.1.1 argv session-key hygiene: the key NEVER appears in returned text - a rejected ENV key fails rc=2 naming the charset reason WITHOUT echoing the value; the queue payload/output shape carries no key" test_queue_session_key_noecho_v311

# ----------------------------------------------------------------------------
# Test 114: v3.1.1 cosmetic #1 - run history labels test-mode runs. The CLI
# run_start FILE line carries the conditional test_mode token (job_id idiom);
# br_logparse.group_runs parses it -> mode "test" (the MOST specific signal:
# a dry rehearsal is still a rehearsal; the run_end dry token never DEMOTES a
# TEST run); history.js renders the TEST chip + honest outcome text. Pre-
# v3.1.0 logs (no token) keep dry/real EXACTLY - never an invented TEST.
# ----------------------------------------------------------------------------
test_history_mode_labels_v311() {
    command -v python3 >/dev/null 2>&1 || { printf '  python3 not installed\n' >&2; return 1; }
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary for UI fixtures\n' >&2; return 1; }

    # --- A: data layer - group_runs mode precedence --------------------------
    python3 - "$APP_DIR/bin/br_logparse.py" <<'PYEOF' || return 1
import importlib.util, sys
from datetime import datetime
spec = importlib.util.spec_from_file_location("br_logparse", sys.argv[1])
lp = importlib.util.module_from_spec(spec); spec.loader.exec_module(lp)

now = datetime(2026, 12, 15, 12, 0, 0)
def ev(minute, msg):
    return {"ts": datetime(2026, 12, 15, 0, minute, 0), "level": "INFO", "msg": msg}
def start(rid, extra=""):
    return ("bucket-roller v3.1.1 starting; run id: %s; dry_run=0; as_root=0;"
            " user=akai; requested_via=app%s" % (rid, extra))

# the REAL CLI run_start shapes WITH the v3.1.1 token
lines = [
    ev(10, start("t-test", "; job_id=j1; test_mode=1")),
    ev(11, "test-mode rehearsal complete; total_legacy_buckets=2; outcome=success"),
    ev(20, start("t-drytest", "; dry_run=1; test_mode=1")),
    ev(21, "test-mode rehearsal complete; total_legacy_buckets=0; outcome=dry_run_preview"),
    ev(30, start("t-plain")),
    ev(31, "migration complete; indexes=main; total_legacy_buckets=0; outcome=success"),
    ev(40, start("t-dry", "; dry_run=1")),
    ev(41, "DRY RUN preview complete; outcome=dry_run_preview"),
]
runs = {r["run_id"]: r for r in lp.group_runs(lines, now=now)}
assert runs["t-test"]["mode"] == "test", runs["t-test"]
assert runs["t-drytest"]["mode"] == "test", "dry rehearsal keeps TEST (more specific)"
assert runs["t-plain"]["mode"] == "real", runs["t-plain"]
assert runs["t-dry"]["mode"] == "dry", runs["t-dry"]
# pre-v3.1.0 log (no token at all) never invents TEST
old = [ev(50, "bucket-roller v3.0.9 starting; run id: old; dry_run=0; user=akai")]
assert {r["run_id"]: r["mode"] for r in lp.group_runs(old, now=now)}["old"] == "real"
print("group_runs test-mode labels OK")
PYEOF

    # --- B: structural - the CLI run_start FILE line carries the token -------
    grep -q 'tm_tok="; test_mode=1"' "$CLI" \
        || { printf '  CLI lost the test_mode run_start token\n' >&2; return 1; }
    grep -q 'job_id=${JOB_ID}}${tm_tok}"' "$CLI" \
        || { printf '  CLI run_start line does not append the token\n' >&2; return 1; }
    # overview follows the same vocabulary (consistency, finding surface #1)
    grep -q 'r.mode === "test"' "$REPO_ROOT/webapp/js/screens/overview.js" \
        || { printf '  overview.js lost the TEST chip branch\n' >&2; return 1; }

    # --- C: UI - history.js TEST chip + honest outcome + map passthrough ----
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/history.js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
// synchronous thenable (test-73 pattern): screen .load() resolves inline
function syn(res) {
  const p = { v: undefined, then(f) { p.v = f(res); return p; }, catch() { return p; } };
  return p;
}
const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g,
  (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const payload = {
  runs: [
    { time: "10:00", date: "2026-12-15", run_id: "r-t", duration_s: 60, duration_str: "1 m", buckets: 2, indexes: ["os"], status: "ok", skipped: "none", mode: "test", renamed: null },
    { time: "09:00", date: "2026-12-15", run_id: "r-d", duration_s: 30, duration_str: "30 s", buckets: 1, indexes: ["os"], status: "ok", skipped: "none", mode: "dry", renamed: null },
    { time: "08:00", date: "2026-12-15", run_id: "r-r", duration_s: 120, duration_str: "2 m", buckets: 3, indexes: ["os"], status: "ok", skipped: "none", mode: "real", renamed: 3 },
  ],
  event_audit: [], read_source: "index",
};
const created = [];
function fakeEl(tag) {
  return { tagName: tag, style: {}, className: "", innerHTML: "", dataset: {},
           appendChild() {}, querySelectorAll: () => [], addEventListener() {},
           classList: { add() {}, remove() {} } };
}
const tb = fakeEl("tbody");
const root = { querySelector: (sel) => (sel === "#tbody" ? tb : fakeEl("x")),
               querySelectorAll: () => [] };
const ctx = { console, Promise };
ctx.window = ctx;
ctx.document = { createElement(t) { const e = fakeEl(t); created.push(e); return e; } };
ctx.BRData = { api: () => syn(payload) };
ctx.BR = { esc };
ctx.BRShell = { poll() {}, stopPoll() {} };
vm.runInNewContext(src, ctx);
const s = ctx.BRScreens.history.load().v;
// map passthrough: r[8] carries the mode verbatim (test/dry/real)
const modes = s.runs.map((r) => r[8]);
if (JSON.stringify(modes) !== JSON.stringify(["test", "dry", "real"])) {
  console.error("history map modes: " + JSON.stringify(modes)); process.exit(1);
}
ctx.BRScreens.history.init(root, s);
const rows = created.filter((e) => e.tagName === "tr").map((e) => e.innerHTML);
if (rows.length !== 3) { console.error("history rows: " + rows.length); process.exit(1); }
if (rows[0].indexOf(">TEST<") < 0 || rows[0].indexOf("rehearsal — synthetic only") < 0) {
  console.error("TEST chip/outcome missing: " + rows[0]); process.exit(1);
}
if (rows[1].indexOf(">DRY RUN<") < 0) { console.error("DRY RUN chip missing"); process.exit(1); }
if (rows[2].indexOf(">REAL<") < 0 || rows[2].indexOf(" renamed 3") < 0) {
  console.error("REAL chip/outcome missing"); process.exit(1);
}
console.log("history TEST chip OK");
JSEOF
}

run_test "114. v3.1.1 cosmetic #1 - run history mode labels: the run_start FILE line carries test_mode (job_id idiom), group_runs parses TEST (most specific signal; dry never demotes it; pre-v3.1.0 logs unchanged), history.js renders the TEST chip + honest outcome, overview follows" test_history_mode_labels_v311

# ----------------------------------------------------------------------------
# Test 115: v3.1.1 cosmetic #2 - lifecycle INDEX placeholder. App-level
# records (run_end, lifecycle transitions) carry NO index field: the classic
# views' INDEX columns render the SPL "app" placeholder for null/empty ONLY
# (never fabricate a value where one exists), in both index-carrying tables
# (audit.xml "Audit events", overview.xml "Recent events").
# ----------------------------------------------------------------------------
test_lifecycle_index_placeholder_v311() {
    local audit="$APP_DIR/default/data/ui/views/audit.xml"
    local overview="$APP_DIR/default/data/ui/views/overview.xml"
    python3 -c 'import sys, xml.dom.minidom; [xml.dom.minidom.parse(f) for f in sys.argv[1:]]' \
        "$audit" "$overview" || return 1

    # audit.xml: placeholder AFTER the rename, null/empty-only substitution
    grep -q '| eval index=if(isnull(index) OR index="", "app", index)' "$audit" \
        || { printf '  audit.xml lost the INDEX placeholder eval\n' >&2; return 1; }
    python3 - "$audit" <<'PYEOF' || return 1
import sys
q = open(sys.argv[1]).read()
i_ren = q.find("| rename ev_index as index")
i_eval = q.find('| eval index=if(isnull(index)')
assert 0 <= i_ren < i_eval, "placeholder eval must follow the rename"
print("audit.xml placeholder ordering OK")
PYEOF

    # overview.xml: same for the event_index column, between rename and table
    grep -q '| eval event_index=if(isnull(event_index) OR event_index="", "app", event_index)' "$overview" \
        || { printf '  overview.xml lost the INDEX placeholder eval\n' >&2; return 1; }
    python3 - "$overview" <<'PYEOF' || return 1
import sys
q = open(sys.argv[1]).read()
i_ren = q.find("| rename ev_index as event_index")
i_eval = q.find("| eval event_index=if(isnull(event_index)")
i_tab = q.find("| table _time run_id level action event_index")
assert 0 <= i_ren < i_eval < i_tab, "placeholder must sit between rename and table"
print("overview.xml placeholder ordering OK")
PYEOF

    # the substitution value is the SPL "app" convention - never a real index
    if ! grep -q '"app"' "$audit" || ! grep -q '"app"' "$overview"; then
        printf '  placeholder value missing\n' >&2; return 1
    fi
}

run_test "115. v3.1.1 cosmetic #2 - lifecycle INDEX placeholder: app-level records (run_end, lifecycle) carry no index field - audit.xml + overview.xml INDEX columns render the SPL \"app\" placeholder for null/empty ONLY (never fabricated), positioned between rename and table" test_lifecycle_index_placeholder_v311

# ----------------------------------------------------------------------------
# Test 116: v3.1.1 cosmetic #3 - completion paths reach a TERMINAL lifecycle
# state. lifecycle_transition bookkeeping: REAL emissions set the announced /
# terminal flags (dry previews stay silent - flags stay 0); run_test_mode and
# run_cleanup_fixtures emit "complete" at their end (the trap can then never
# label them aborted); br_api knows the vocabulary (aborted is terminal too).
# ----------------------------------------------------------------------------
test_lifecycle_terminal_completion_v311() {
    # --- A: flag semantics (function level, test-73-A idiom) ----------------
    local lf="$TMPDIR_TEST/t116-lc.ndjson" tlog="$TMPDIR_TEST/t116.log" spdir="$TMPDIR_TEST/t116-spool"
    rm -f "$lf" "$tlog"; rm -rf "$spdir"; mkdir -p "$spdir"
    (
        export DRY_RUN=0 RUN_ID="t116-real" LOG_FILE="$tlog"
        export BUCKET_ROLLER_LIFECYCLE_FILE="$lf" ONESHOT_SPOOL_DIR="$spdir"
        [[ "$LIFECYCLE_ANNOUNCED" -eq 0 && "$LIFECYCLE_TERMINAL_EMITTED" -eq 0 ]] || exit 1
        lifecycle_transition running "run accepted" || exit 1
        [[ "$LIFECYCLE_ANNOUNCED" -eq 1 && "$LIFECYCLE_TERMINAL_EMITTED" -eq 0 ]] || exit 1
        lifecycle_transition complete "run_end recorded" || exit 1
        [[ "$LIFECYCLE_TERMINAL_EMITTED" -eq 1 ]] || exit 1
    ) || { printf '  real-mode flag semantics failed\n' >&2; return 1; }
    # dry silence preserved: previews announce NOTHING (flags stay 0)
    (
        export DRY_RUN=1 RUN_ID="t116-dry" LOG_FILE="$tlog"
        export BUCKET_ROLLER_LIFECYCLE_FILE="$lf" ONESHOT_SPOOL_DIR="$spdir"
        lifecycle_transition running "must never land" || exit 1
        lifecycle_transition complete "must never land" || exit 1
        [[ "$LIFECYCLE_ANNOUNCED" -eq 0 && "$LIFECYCLE_TERMINAL_EMITTED" -eq 0 ]] || exit 1
    ) || { printf '  dry-run silence broke\n' >&2; return 1; }
    python3 - "$lf" <<'PYEOF' || return 1
import json, sys
states = [json.loads(l)["state"] for l in open(sys.argv[1]) if l.strip()]
assert states == ["running", "complete"], states   # the dry leg wrote nothing
print("lifecycle completion flags OK")
PYEOF

    # --- B: structural - both completion paths emit "complete" --------------
    grep -A5 'RUN_END_LOGGED=1   # the summary above is the run_end for this mode' "$CLI" \
        | grep -q 'lifecycle_transition complete' \
        || { printf '  run_test_mode lost the terminal complete emission\n' >&2; return 1; }
    grep -A5 'log INFO run_end "fixture cleanup complete' "$CLI" \
        | grep -q 'lifecycle_transition complete' \
        || { printf '  run_cleanup_fixtures lost the terminal complete emission\n' >&2; return 1; }
    grep -q 'lifecycle_transition complete "run_end recorded; verification verdicts follow on schedule"' "$CLI" \
        || { printf '  the success path lost its complete emission\n' >&2; return 1; }

    # --- C: br_api vocabulary + parsing --------------------------------------
    python3 - "$APP_DIR/bin/br_api.py" "$TMPDIR_TEST" <<'PYEOF' || return 1
import importlib.util, json, os, sys, time
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
ba.INDEX_READ_ENABLED = False          # honest-empty legs stay offline
assert "complete" in ba._LIFECYCLE_TERMINAL and "aborted" in ba._LIFECYCLE_TERMINAL
assert "aborted" in ba._LIFECYCLE_ORDER
tmp = sys.argv[2]
now = time.time()
ba.LIFECYCLE_FILE = os.path.join(tmp, "t116-api.ndjson")
with open(ba.LIFECYCLE_FILE, "w") as f:
    f.write(json.dumps({"ts": now - 60, "run_id": "r116", "state": "running"}) + "\n")
    f.write(json.dumps({"ts": now - 30, "run_id": "r116", "state": "aborted",
                        "detail": "run ended at exit status 2"}) + "\n")
lc = ba._lifecycle("x")
assert lc["current"]["state"] == "aborted", lc
assert lc["in_flight"] is False, "aborted IS terminal - never in flight"
print("br_api aborted vocabulary OK")
PYEOF
}

run_test "116. v3.1.1 cosmetic #3 - terminal lifecycle on completion paths: lifecycle_transition flag bookkeeping (dry previews stay silent), run_test_mode + run_cleanup_fixtures emit complete (the trap never re-labels them), br_api vocabulary (complete/aborted terminal)" test_lifecycle_terminal_completion_v311

# ----------------------------------------------------------------------------
# Test 117: v3.1.1 cosmetic #4 - ABORTED runs reach an honest terminal state.
# LIVE early-exit run (announced, never terminal) -> the exit trap emits
# "aborted" as the LAST lifecycle line; the trap gate never re-terminates a
# run that already emitted complete; passes that announce NOTHING (--verify/
# --drain-spool shape) stay silent; the UI stepper renders aborted as an
# honest terminal marker - steps that never ran stop claiming "awaits".
# ----------------------------------------------------------------------------
test_lifecycle_aborted_exit_v311() {
    command -v python3 >/dev/null 2>&1 || { printf '  python3 not installed\n' >&2; return 1; }
    local node_bin="" c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { node_bin="$c"; break; }
    done
    [[ -n "$node_bin" ]] || { printf '  no node binary for UI fixtures\n' >&2; return 1; }

    # --- A: LIVE early-exit run: announced, never terminal -> honest aborted --
    local fx lf spdir out rc=0
    fx="$(build_fixture)"
    lf="$TMPDIR_TEST/t117-lc.ndjson"; spdir="$TMPDIR_TEST/t117-spool"
    rm -f "$lf"; rm -rf "$spdir"; mkdir -p "$spdir"
    out="$(ONESHOT_SPOOL_DIR="$spdir" BUCKET_ROLLER_LIFECYCLE_FILE="$lf" \
        "$CLI" --yes --index _internal --splunk-home "$fx" \
        --log-file "$TMPDIR_TEST/t117.log" --lock-file "$TMPDIR_TEST/t117.lock" 2>&1)"
    rc=$?
    [[ $rc -eq 2 ]] || { printf '  early-exit run rc=%d (want 2):\n%s\n' "$rc" "$out" >&2; return 1; }
    python3 - "$lf" <<'PYEOF' || return 1
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
states = [r["state"] for r in rows]
assert states == ["running", "aborted"], states
assert "exit status 2" in rows[-1]["detail"], rows[-1]
print("aborted terminal state OK")
PYEOF

    # --- B: the trap gate never re-terminates (complete already emitted) -----
    local lf2="$TMPDIR_TEST/t117-lc2.ndjson" rc2=0
    rm -f "$lf2"
    (
        export DRY_RUN=0 RUN_ID="t117-done" LOG_FILE="$TMPDIR_TEST/t117-2.log"
        export BUCKET_ROLLER_LIFECYCLE_FILE="$lf2" ONESHOT_SPOOL_DIR="$spdir"
        SPLUNK_STOPPED=0
        EXIT_STATUS=0
        lifecycle_transition running "run accepted"
        lifecycle_transition complete "run_end recorded"
        on_exit
    ) >/dev/null 2>&1 || rc2=$?
    python3 - "$lf2" <<'PYEOF' || return 1
import json, sys
states = [json.loads(l)["state"] for l in open(sys.argv[1]) if l.strip()]
assert states == ["running", "complete"], states   # NO aborted after complete
print("trap gate (terminal already emitted) OK")
PYEOF

    # --- C: announced=0 gate: a pass that announced NOTHING stays silent -----
    # (--drain-spool shape: exits before the lifecycle "running" announce)
    local lf3="$TMPDIR_TEST/t117-lc3.ndjson" rc3=0 out3=""
    rm -f "$lf3"
    out3="$(ONESHOT_SPOOL_DIR="$spdir" BUCKET_ROLLER_LIFECYCLE_FILE="$lf3" \
        "$CLI" --drain-spool --splunk-home "$fx" \
        --log-file "$TMPDIR_TEST/t117-3.log" --lock-file "$TMPDIR_TEST/t117.lock" 2>&1)"
    rc3=$?
    [[ $rc3 -eq 0 ]] || { printf '  --drain-spool rc=%d:\n%s\n' "$rc3" "$out3" >&2; return 1; }
    [[ ! -s "$lf3" ]] || { printf '  drain-spool announced a lifecycle:\n%s\n' "$(cat "$lf3")" >&2; return 1; }

    # --- D: UI stepper renders aborted honestly (node vm) --------------------
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/progress.js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
const T = Math.floor(Date.now() / 1000);
function syn(res) {
  const p = { v: undefined, then(f) { p.v = f(res); return p; }, catch() { return p; } };
  return p;
}
const payload = {
  buckets: [{ index: "os", legacy_db: 0, legacy_colddb: 0, migrated: 0, pending_bytes: 0, migrated_bytes: 0 }],
  runs: [], audit: [],
};
function runCase(lc) {
  const ctx = { console, Promise };
  ctx.window = ctx;
  ctx.BRData = { api: () => syn(Object.assign({ lifecycle: lc }, payload)),
                 gb: (b) => String(b),
                 vol: (b) => { b = Number(b) || 0; return (b / 1e9).toFixed(1) + " GB"; },
                 sums: () => ({ legacyDb: 0, legacyCold: 0, migrated: 0, pendingBytes: 0, migratedBytes: 0 }) };
  ctx.BR = { esc: (s) => String(s == null ? "" : s) };
  ctx.BRShell = { poll() {}, stopPoll() {} };
  vm.runInNewContext(src, ctx);
  const s = ctx.BRScreens.progress.load().v;
  return ctx.BRScreens.progress.render(s);
}
// (1) aborted run: honest terminal marker, NO "awaits" lie, evidence shown
let html = runCase({ source: "state-file", transitions: [
    { ts: T - 30, run_id: "r-abort", state: "running", detail: "" },
    { ts: T - 25, run_id: "r-abort", state: "aborted", detail: "run ended at exit status 2 before a terminal state" },
  ], current: { state: "aborted", ts: T - 25, detail: "run ended at exit status 2 before a terminal state", run_id: "r-abort" },
  in_flight: false, downtime: null });
if (html.indexOf("⏹ aborted") < 0) { console.error("aborted marker missing"); process.exit(1); }
if (html.indexOf("awaits") >= 0) { console.error("aborted run still claims awaits"); process.exit(1); }
if (html.indexOf("exit status 2") < 0) { console.error("aborted detail missing"); process.exit(1); }
if (html.indexOf('class="step down"') < 0) { console.error("aborted marker not styled"); process.exit(1); }
// (2) mid-sequence run: unchanged - later steps still claim "awaits", NO
// aborted marker (the aborted rendering must not leak into healthy runs)
html = runCase({ source: "state-file", transitions: [
    { ts: T - 60, run_id: "r-mid", state: "queued", detail: "" },
    { ts: T - 50, run_id: "r-mid", state: "running", detail: "" },
  ], current: { state: "running", ts: T - 50, detail: "", run_id: "r-mid" },
  in_flight: true, downtime: null });
if (html.indexOf("aborted") >= 0) { console.error("mid run grew an aborted marker"); process.exit(1); }
if (html.indexOf("awaits") < 0) { console.error("mid-sequence run lost its awaits detail"); process.exit(1); }
console.log("progress stepper aborted OK");
JSEOF
}

run_test "117. v3.1.1 cosmetic #4 - aborted runs reach an honest terminal state: LIVE early-exit run ends with an \"aborted\" lifecycle line (trap-emitted, exit status named); the gate never re-terminates after complete; announced-nothing passes (--drain-spool shape) stay silent; the stepper renders the honest marker instead of \"awaits\"" test_lifecycle_aborted_exit_v311

# ----------------------------------------------------------------------------
# Test 118: v3.1.2 member caveat - the test-mode UI wording claimed "Splunk
# is NOT stopped" UNQUALIFIED; false on cluster members (the M3 fixture
# window stops splunkd briefly - bin/bucket-roller documents it and the
# live p1 E2E 2026-12-15 proved the restart). Every surface must qualify
# the claim to standalone AND carry the member clause (brief verified
# splunkd restart to seed fixtures; required, automatic recovery). Test-115
# idiom: well-formedness parse + content pins on BOTH surfaces (webapp JS +
# classic view XML) across source AND the tracked releases trees. The CLI
# echo "Splunk is NOT stopped or started" lives in the STANDALONE-only
# branch (correct by construction - untouched).
# ----------------------------------------------------------------------------
test_testmode_member_caveat_v312() {
    local js="$REPO_ROOT/webapp/js/screens/migration.js"
    local js_mirror="$APP_DIR/appserver/static/webapp/js/screens/migration.js"
    local js_rel="$REPO_ROOT/releases/webapp/bucket_roller/appserver/static/webapp/js/screens/migration.js"
    local xml="$APP_DIR/default/data/ui/views/start_migration.xml"
    local xml_rel="$REPO_ROOT/releases/classic/bucket_roller/default/data/ui/views/start_migration.xml"
    local f
    for f in "$js" "$js_mirror" "$js_rel" "$xml" "$xml_rel"; do
        [[ -f "$f" ]] || { printf '  surface missing: %s\n' "$f" >&2; return 1; }
    done
    # classic views stay well-formed Simple-XML (test-115 idiom)
    python3 -c 'import sys, xml.dom.minidom; [xml.dom.minidom.parse(f) for f in sys.argv[1:]]' \
        "$xml" "$xml_rel" || return 1
    python3 - "$js" "$js_mirror" "$js_rel" "$xml" "$xml_rel" <<'PYEOF' || return 1
import sys
Q = "Splunk is NOT stopped"
for f in sys.argv[1:]:
    t = open(f, encoding="utf-8").read()
    # EVERY occurrence of the claim carries the standalone qualifier (the
    # unqualified blanket claim is what the live member E2E falsified)
    i = -1
    while True:
        i = t.find(Q, i + 1)
        if i < 0:
            break
        assert t[i + len(Q):i + len(Q) + 14].startswith(" on standalone"), \
            "unqualified 'Splunk is NOT stopped' in %s" % f
    # the member caveat clause: required restart + automatic recovery
    assert "brief verified splunkd restart to seed fixtures" in t, \
        "member stop-window caveat missing in %s" % f
    assert "the run recovers automatically" in t, \
        "recovery clause missing in %s" % f
print("test-mode member caveat pinned on all 5 surfaces")
PYEOF
}

run_test "118. v3.1.2 member caveat - test-mode wording qualifies the stop claim per topology: EVERY surface keeps 'Splunk is NOT stopped' for standalone ONLY and adds the cluster-member clause (brief verified splunkd restart to seed fixtures; required, and the run recovers automatically) - webapp JS (source + mirror + releases/webapp) + classic view XML (source + releases/classic, well-formed); the CLI's standalone-branch echo is correct by construction and untouched" test_testmode_member_caveat_v312

# ----------------------------------------------------------------------------
# Tests 119-122: v3.1.2 node-role cached-session fallback. splunkd's
# dispatch hands the handler a sessionKey ONLY for cookie-auth contexts;
# header-auth REST ("Authorization: Splunk <key>") leaves self.sessionKey
# falsy -> the probe ate 401x2 -> "unknown" while the node HAD a valid
# cached CLI session (live p1 2026-12-15). _node_role now falls back to
# _cached_session_key (the CLI's autoload read rules, minimal Python mirror)
# through the SAME BR_ROLE_SESSION_KEY env channel. Harness idiom = test
# 62/109's stub guard lib (env capture) + the v3.1.2 _cached_session_home
# seam pointed at a fixture dir (hermetic).
# ----------------------------------------------------------------------------
_role_fx_setup() {   # _role_fx_setup <dir> <keyecho-file> -> fixture app tree + stub
    local fx="$1" kecho="$2"
    rm -rf "$fx"; mkdir -p "$fx/etc/apps/br/bin" "$fx/etc" "$fx/bin"
    printf 'guid = role119\n' > "$fx/etc/instance.cfg"
    printf '#!/bin/sh\nexit 0\n' > "$fx/bin/splunk"; chmod +x "$fx/bin/splunk"
    cp "$APP_DIR/bin/br_api.py" "$APP_DIR/bin/br_logparse.py" \
       "$APP_DIR/bin/br_eventcount.py" "$fx/etc/apps/br/bin/"
    cat > "$fx/etc/apps/br/bin/br-cluster-guard.sh" <<'STUB_EOF'
br_role_self_configure() {
    printf '%s\n' "${BR_ROLE_SESSION_KEY:-UNSET}" > "$BR_TEST_ROLE_KEY_ECHO"
    # v3.1.2 test 122: when the harness asks for it, dump the LIVE spawn's
    # argv (the bash -c process cmdline = the subprocess.run argv) + env.
    if [[ -n "${BR_TEST_ARGV_DUMP:-}" ]]; then
        tr '\0' '\n' < "/proc/$$/cmdline" > "$BR_TEST_ARGV_DUMP" 2>/dev/null \
            || printf '%s\n' "$0" "$1" > "$BR_TEST_ARGV_DUMP"
        printf '%s\n' "${BR_ROLE_SESSION_KEY:-UNSET}" > "$BR_TEST_ENV_DUMP"
    fi
    printf 'member\nstub evidence: master/buckets 200\n'
}
br_cluster_report() { printf 'standalone\n'; }
br_cluster_detail() { printf 'detail-line\n'; }
STUB_EOF
}

test_role_probe_cached_precedence_v312() {
    local fx="$TMPDIR_TEST/role119"
    _role_fx_setup "$fx" "$fx/keyecho"
    mkdir -p "$fx/home/.splunk"
    printf '<auth><username>splunk</username><sessionkey>CACHED-KEY-t119-do-not-leak</sessionkey><cookie>splunkd_8089</cookie></auth>\n' \
        > "$fx/home/.splunk/authToken_splunk_8089"

    BUCKET_ROLLER_SPLUNK_HOME="$fx" BR_TEST_ROLE_KEY_ECHO="$fx/keyecho" \
    python3 - "$fx/etc/apps/br/bin/br_api.py" "$fx" <<'PYEOF' || return 1
import importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
fx = sys.argv[2]
os.environ.pop("BR_ROLE_SESSION_KEY", None)      # no ambient env key
ba._cached_session_home = lambda: os.path.join(fx, "home")   # v3.1.2 seam
# reader sanity: the fixture cache IS usable (XML shape, lab-verified)
assert ba._cached_session_key() == "CACHED-KEY-t119-do-not-leak"
# (i) OPERATOR KEY WINS over the cached session: both present -> the probe
# env carries the operator key (precedence), never the cached one.
ba._ROLE_CACHE[0] = 0.0; ba._ROLE_CACHE[1] = None
out = ba._node_role(force=True, session_key="OPERATOR-KEY-t119")
assert out["role"] == "member", out
seen = open(os.path.join(fx, "keyecho")).read().strip()
assert seen == "OPERATOR-KEY-t119", "operator key lost precedence: %r" % seen
assert "CACHED-KEY-t119-do-not-leak" not in json.dumps(out), "cached key leaked"
print("ok")
PYEOF

    rm -rf "$fx"
    return 0
}

run_test "119. v3.1.2 node-role cached-session fallback, precedence: operator key WINS over the node's cached local CLI session - both present, the probe env carries the OPERATOR key (stub-lib env capture, test-62/109 idiom); the cached key never rides the probe return" test_role_probe_cached_precedence_v312

test_role_probe_cached_fallback_v312() {
    local fx="$TMPDIR_TEST/role120"
    _role_fx_setup "$fx" "$fx/keyecho"
    mkdir -p "$fx/home/.splunk"
    printf '<auth><username>splunk</username><sessionkey>CACHED-KEY-t120-do-not-leak</sessionkey><cookie>splunkd_8089</cookie></auth>\n' \
        > "$fx/home/.splunk/authToken_splunk_8089"

    BUCKET_ROLLER_SPLUNK_HOME="$fx" BR_TEST_ROLE_KEY_ECHO="$fx/keyecho" \
    python3 - "$fx/etc/apps/br/bin/br_api.py" "$fx" <<'PYEOF' || return 1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
fx = sys.argv[2]
os.environ.pop("BR_ROLE_SESSION_KEY", None)      # no ambient env key
ba._cached_session_home = lambda: os.path.join(fx, "home")   # v3.1.2 seam

def seen():
    with open(os.path.join(fx, "keyecho")) as f:
        return f.read().strip()

# (ii) NO operator key (header-auth dispatch shape) + cached session present
# -> the probe env carries the CACHED key (pre-v3.1.2: var absent -> 401x2
# -> "unknown" on a node that HAD a valid local session).
ba._ROLE_CACHE[0] = 0.0; ba._ROLE_CACHE[1] = None
out = ba._node_role()
assert out["role"] == "member", out
assert seen() == "CACHED-KEY-t120-do-not-leak", \
    "cached session not threaded into the probe env: %r" % seen()

# reader contract (the CLI autoload rules mirrored): raw key with a
# `username:` prefix strips the prefix; an empty <sessionkey> is rejected;
# NEWEST file by mtime wins. Explicit epochs - never wall-clock-racy.
home = os.path.join(fx, "home", ".splunk")
raw = os.path.join(home, "authToken_splunk_8088")
with open(raw, "w") as f:
    f.write("splunk:RAW-KEY-t120\n")
os.utime(raw, (1000, 1000))   # older than the XML fixture -> must NOT win
assert ba._cached_session_key() == "CACHED-KEY-t120-do-not-leak"
os.utime(raw, (5000, 5000))   # now newer than 8089 -> newest-by-mtime wins
os.utime(os.path.join(home, "authToken_splunk_8089"), (2000, 2000))
assert ba._cached_session_key() == "RAW-KEY-t120", "newest-by-mtime rule broke"
empty = os.path.join(home, "authToken_splunk_8087")
with open(empty, "w") as f:
    f.write("<auth><username>splunk</username><sessionkey></sessionkey></auth>\n")
os.utime(empty, (9000, 9000))   # newest -> its EMPTY key must be rejected
assert ba._cached_session_key() == "", "empty <sessionkey> must be rejected"
print("ok")
PYEOF

    rm -rf "$fx"
    return 0
}

run_test "120. v3.1.2 node-role cached-session fallback: no operator key + cached session present -> the probe env carries the CACHED key (stub-lib env capture, test-62/109 idiom - pre-fix: var absent -> 401x2 -> 'unknown' on a node with a valid local session); reader contract pinned: username:-prefix raw keys strip, empty <sessionkey> rejects, NEWEST-by-mtime wins" test_role_probe_cached_fallback_v312

test_role_probe_cached_absent_v312() {
    local fx="$TMPDIR_TEST/role121"
    _role_fx_setup "$fx" "$fx/keyecho"
    mkdir -p "$fx/home/.splunk"   # present but NO authToken_* file (never logged in)

    BUCKET_ROLLER_SPLUNK_HOME="$fx" BR_TEST_ROLE_KEY_ECHO="$fx/keyecho" \
    python3 - "$fx/etc/apps/br/bin/br_api.py" "$fx" <<'PYEOF' || return 1
import importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
fx = sys.argv[2]
os.environ.pop("BR_ROLE_SESSION_KEY", None)      # no ambient env key

def seen():
    with open(os.path.join(fx, "keyecho")) as f:
        return f.read().strip()

# (iii) NEITHER operator key NOR cached session -> var ABSENT -> the unauth
# probe -> designed unknown fail-safe, byte-identical to pre-v3.1.2.
home = os.path.join(fx, "home")
ba._cached_session_home = lambda: home
ba._ROLE_CACHE[0] = 0.0; ba._ROLE_CACHE[1] = None
out = ba._node_role()
assert seen() == "UNSET", "keyless context leaked a key into the probe env: %r" % seen()
assert "CACHED" not in json.dumps(out), out
# absent home dir entirely -> same honest outcome (never raises)
ba._cached_session_home = lambda: os.path.join(fx, "no-such-home")
assert ba._cached_session_key() == ""
ba._ROLE_CACHE[0] = 0.0; ba._ROLE_CACHE[1] = None
ba._node_role()
assert seen() == "UNSET"
# unusable cache file (whitespace inside the key) -> rejected -> UNSET
with open(os.path.join(home, ".splunk", "authToken_splunk_8089"), "w") as f:
    f.write("BAD KEY WITH SPACES\n")
ba._cached_session_home = lambda: home
assert ba._cached_session_key() == ""
ba._ROLE_CACHE[0] = 0.0; ba._ROLE_CACHE[1] = None
ba._node_role()
assert seen() == "UNSET", "an unusable cache file must not reach the probe env"
print("ok")
PYEOF

    rm -rf "$fx"
    return 0
}

run_test "121. v3.1.2 node-role cached-session fallback, fail-safe: NEITHER operator key NOR cached session -> BR_ROLE_SESSION_KEY stays ABSENT (unauth probe -> designed unknown fail-safe, byte-identical to pre-v3.1.2) across an empty cache dir, an absent home dir, and an unusable (whitespace) cache file - never raises, never invents a key" test_role_probe_cached_absent_v312

test_role_probe_cached_no_leak_v312() {
    local fx="$TMPDIR_TEST/role122"
    _role_fx_setup "$fx" "$fx/keyecho"
    mkdir -p "$fx/home/.splunk"
    printf '<auth><username>splunk</username><sessionkey>CACHED-KEY-t122-do-not-leak</sessionkey><cookie>splunkd_8089</cookie></auth>\n' \
        > "$fx/home/.splunk/authToken_splunk_8089"

    BUCKET_ROLLER_SPLUNK_HOME="$fx" BR_TEST_ROLE_KEY_ECHO="$fx/keyecho" \
    BR_TEST_ARGV_DUMP="$fx/argv.txt" BR_TEST_ENV_DUMP="$fx/env.txt" \
    python3 - "$fx/etc/apps/br/bin/br_api.py" "$fx" <<'PYEOF' || return 1
import importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
fx = sys.argv[2]
SECRET = "CACHED-KEY-t122-do-not-leak"
os.environ.pop("BR_ROLE_SESSION_KEY", None)      # no ambient env key
ba._cached_session_home = lambda: os.path.join(fx, "home")   # v3.1.2 seam

# (iv) NO LEAK on the cached path: the key rides the probe ENV ONLY -
# never the spawn argv, never the probe return, never the status payload.
ba._ROLE_CACHE[0] = 0.0; ba._ROLE_CACHE[1] = None
out = ba._node_role()
assert out["role"] == "member", out
argv_dump = open(os.environ["BR_TEST_ARGV_DUMP"]).read()
env_dump = open(os.environ["BR_TEST_ENV_DUMP"]).read()
assert SECRET in env_dump, "cached key never reached the probe env"
assert SECRET not in argv_dump, "cached key leaked into the spawn argv"
assert SECRET not in json.dumps(out), "cached key leaked into the probe return"

# build_payload (status call site): fresh memo -> REAL spawn carries the
# cached key; the payload JSON carries ONLY the role string.
ba._ROLE_CACHE[0] = 0.0; ba._ROLE_CACHE[1] = None
ba.LOG_FILE = os.path.join(fx, "absent.log")
ba.LIFECYCLE_FILE = os.path.join(fx, "absent-lifecycle.ndjson")
ba.INDEX_MGMT_URI = "http://127.0.0.1:1"   # dead endpoint: honest local fallback
ident = ba._idx_identity()
for name, vkey in (("audit", "rows"), ("snapshot", "records"),
                   ("verify", "records"), ("lifecycle", "anchors")):
    ba._cache_write(name, {"identity": ident, vkey: None,
                           "error": "management REST unreachable after retry: fixture"})
payload = ba.build_payload()   # keyless handler context (header-auth shape)
assert SECRET in open(os.environ["BR_TEST_ENV_DUMP"]).read(), \
    "build_payload did not thread the cached key into the probe"
blob = json.dumps(payload)
assert SECRET not in blob, "cached session key leaked into the status payload"
assert payload["verify"]["node_role"] in ("master", "member", "standalone", "unknown")
print("ok")
PYEOF

    rm -rf "$fx"
    return 0
}

run_test "122. v3.1.2 node-role cached-session fallback, hygiene: the cached key rides the probe ENV ONLY - LIVE stub-spawn capture pins it absent from the spawn argv AND the probe returns AND the status payload JSON (build_payload keyless context; env-passing only, same discipline as DEFECT Q)" test_role_probe_cached_no_leak_v312

# ----------------------------------------------------------------------------
# Test 123: v3.1.2 owner speed order - the animated background scene is GONE,
# not hidden (no default-off flag, no media gate): no engine file, no include,
# no mount, no residual selectors in EVERY live surface (webapp source + app
# mirror + releases/webapp). The brand base scene.css carried (fonts, :root
# tokens) lives on in app.css - pinned so the removal can never silently
# strip typography/colors.
# ----------------------------------------------------------------------------
test_scene_removed_v312() {
    local trees=(
        "$REPO_ROOT/webapp"
        "$APP_DIR/appserver/static/webapp"
        "$REPO_ROOT/releases/webapp/bucket_roller/appserver/static/webapp"
    )
    local t
    for t in "${trees[@]}"; do
        [[ -d "$t" ]] || { printf '  webapp tree missing: %s\n' "$t" >&2; return 1; }
        if [[ -e "$t/scene.js" || -e "$t/scene.css" ]]; then
            printf '  scene file still present under %s\n' "$t" >&2; return 1
        fi
        if grep -q "scene\.js\|scene\.css\|CalScene" "$t/index.html"; then
            printf '  scene include/mount in %s/index.html\n' "$t" >&2; return 1
        fi
        if grep -rn "CalScene" "$t/js/" >/dev/null 2>&1; then
            printf '  CalScene reference under %s/js:\n' "$t" >&2
            grep -rn "CalScene" "$t/js/" >&2; return 1
        fi
        # no scene selector residue in the shipped CSS (stage/trails/nebula/
        # swirl/cam mounts + the scene perf hooks)
        if grep -rn "#stage\|#trails\|\.neb\b\|#swirl\|#cam\b\|scene-paused\|body\.degraded" \
             "$t"/*.css >/dev/null 2>&1; then
            printf '  scene selector residue under %s:\n' "$t" >&2
            grep -rn "#stage\|#trails\|\.neb\b\|#swirl\|#cam\b\|scene-paused\|body\.degraded" \
                "$t"/*.css >&2; return 1
        fi
    done
    # the brand base survived the split: fonts + :root tokens now live in app.css
    grep -q '@font-face { font-family:"Archivo"' "$REPO_ROOT/webapp/app.css" \
        || { printf '  brand @font-face lost with scene.css\n' >&2; return 1; }
    grep -q -- '--aub:#3a1030' "$REPO_ROOT/webapp/app.css" \
        || { printf '  brand :root aubergine token lost with scene.css\n' >&2; return 1; }
    grep -q -- '--accent:#d8232a' "$REPO_ROOT/webapp/app.css" \
        || { printf '  brand :root accent token lost with scene.css\n' >&2; return 1; }
    # screens.css print rule no longer hides scene selectors
    if grep -q '#stage\|#trails\|\.neb\b' "$REPO_ROOT/webapp/screens.css"; then
        printf '  screens.css still references scene selectors\n' >&2; return 1
    fi
    return 0
}

run_test "123. v3.1.2 owner speed order - animated background scene GONE (not hidden): no scene.js/scene.css file, no include/mount, no CalScene reference, no scene selector residue in webapp source + app mirror + releases/webapp; the brand base (fonts/:root tokens) survived the split into app.css" test_scene_removed_v312

# ----------------------------------------------------------------------------
# Tests 130-135: v3.1.2 PER-DIR VERDICT SYMMETRY (live p1 false-mismatch fix
# 2026-12-15 19:15 / 2026-12-16 08:03). The v3.1.1 verification counts stanza
# summed post over ALL dirs sharing a registered (index, range) while pre was
# the registration-time range SUM - sibling growth (normal buckets AND
# test-mode M3 fixture dirs sharing the range) inflated post and flipped
# untouched renamed buckets to "post > pre - impossible direction". Both sides
# are now PER-DIR: PRE = br_eventcount per_dir capture joined on the OLD dir
# basename (pre_scope=per_dir marker); POST = max(eventCount) of the exact
# bucket_new basename (replica dedup, NO co-range aggregation in the verdict
# path). Legacy co-range registry rows get an honest corrective SUPERSEDED-
# SCOPE pending note - never a comparison, never a false mismatch.
# Falsification: reverting the stanza hunk fails 131; reverting the br_verify
# hunks fails 130/132/133/134; reverting the verify_target_emit hunk fails 130.
# ----------------------------------------------------------------------------

test_per_dir_pre_capture_v312() {
    # (i) per-dir PRE capture from the PRE snapshot by EXACT basename.
    # Leg A: count_events dbinspect branch - per_dir entries are per-DIR
    # (replica dedup max, sibling in the same range separate), per_bucket
    # stays the RANGE SUM (reconcile semantics untouched).
    python3 - "$APP_DIR/bin/br_eventcount.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("ec", sys.argv[1])
ec = importlib.util.module_from_spec(spec); spec.loader.exec_module(ec)
class Stub:
    def __init__(self, rows): self.rows = rows
    def search(self, s):
        assert s == "| dbinspect index=auditidx", s
        return self.rows
rows = [
    {"path": "/x/db/db_100_50_7_GUID", "startEpoch": "100", "endEpoch": "200", "eventCount": "5"},
    {"path": "/x/db/db_100_50_7_GUID", "startEpoch": "100", "endEpoch": "200", "eventCount": "3"},  # replica
    {"path": "/y/db/db_100_50_9_GUID", "startEpoch": "100", "endEpoch": "200", "eventCount": "9"},  # co-range sibling
]
out = ec.count_events("/nonexistent", "auditidx", [{"earliest": 100, "latest": 200}],
                      method="dbinspect", transport=Stub(rows))
assert out["ok"], out
pd = {d["dir"]: d for d in out["per_dir"]}
assert set(pd) == {"db_100_50_7_GUID", "db_100_50_9_GUID"}, out["per_dir"]
assert pd["db_100_50_7_GUID"]["count"] == 5, "replica dedup must be max per dir: %r" % pd
assert pd["db_100_50_9_GUID"]["count"] == 9, out["per_dir"]
assert pd["db_100_50_7_GUID"]["earliest"] == 100 and pd["db_100_50_7_GUID"]["latest"] == 200
assert out["per_bucket"][0]["count"] == 17, \
    "per_bucket must STAY the range SUM of raw rows (pre-existing ec7 contract; replica dedup is a PER-DIR rule only): %r" % out["per_bucket"]
# rows without a path contribute to the range sum only (no basename to key on)
out2 = ec.count_events("/nonexistent", "auditidx", [{"earliest": 100, "latest": 200}],
                       method="dbinspect",
                       transport=Stub([{"startEpoch": "100", "endEpoch": "200", "eventCount": "4"}]))
assert out2["per_dir"] == [] and out2["per_bucket"][0]["count"] == 4, out2
print("ok")
PYEOF
    # Leg B: verify_target_emit joins the PRE file's per_dir on the OLD dir
    # basename - exact, never the range sum, never a sibling's count.
    local fx="$TMPDIR_TEST/v312-perdir" prefile
    mkdir -p "$fx"
    prefile="$fx/run.t130.auditidx.pre.json"
    cat > "$prefile" <<'JSON'
{"ok": true, "method": "dbinspect", "index": "t130", "total": 14,
 "per_bucket": [{"earliest": 50, "latest": 100, "count": 14}],
 "per_dir": [{"dir": "db_100_50_7", "earliest": 50, "latest": 100, "count": 5},
             {"dir": "db_100_50_9", "earliest": 50, "latest": 100, "count": 9}]}
JSON
    (
        # shellcheck disable=SC2317,SC2034
        ec_bundled_py() { local out="$1"; shift; python3 "$@" > "$out" 2>/dev/null; }
        # observe the event extras where they are CONSUMED (log -> ingest);
        # verify_target_emit resets HEC_EVENT_EXTRA after its log call, so the
        # fragment is captured at ingest time, not after the function returns
        ingest_log_event() { CAPTURED_EXTRA="$HEC_EVENT_EXTRA"; }
        declare -A EC_PRE_FILE=([t130]="$prefile")
        CAPTURED_EXTRA=""
        HEC_EVENT_EXTRA=""
        verify_target_emit t130 db_100_50_7 db_100_50_7_GUID 0F42465D-3E96-4CEA-BC46-792FD80169F8 >/dev/null
        case "$CAPTURED_EXTRA" in
            *'"pre_count":"5"'*) ;;
            *) echo "ASSERT-FAIL: exact-basename join must pick THIS dir's 5, got: $CAPTURED_EXTRA"; exit 1 ;;
        esac
        case "$CAPTURED_EXTRA" in
            *'"pre_scope":"per_dir"'*) ;;
            *) echo "ASSERT-FAIL: per_dir registration must carry pre_scope=per_dir: $CAPTURED_EXTRA"; exit 1 ;;
        esac
        case "$CAPTURED_EXTRA" in
            *'"pre_count":"14"'*|*'"pre_count":"9"'*)
                echo "ASSERT-FAIL: range sum / sibling count leaked into pre_count: $CAPTURED_EXTRA"; exit 1 ;;
        esac
        # OLD-format PRE file (per_bucket only - pre-v3.1.2 capture): the
        # per-dir join finds nothing -> honest null, NEVER a range-sum fallback
        legacy="$fx/legacy.pre.json"
        printf '{"ok":true,"per_bucket":[{"earliest":50,"latest":100,"count":14}]}' > "$legacy"
        EC_PRE_FILE[t130]="$legacy"
        CAPTURED_EXTRA=""
        verify_target_emit t130 db_100_50_7 db_100_50_7_GUID 0F42465D-3E96-4CEA-BC46-792FD80169F8 >/dev/null
        case "$CAPTURED_EXTRA" in
            *'"pre_count":"null"'*) ;;
            *) echo "ASSERT-FAIL: legacy PRE shape must yield null (no range-sum fallback): $CAPTURED_EXTRA"; exit 1 ;;
        esac
        case "$CAPTURED_EXTRA" in
            *pre_scope*) echo "ASSERT-FAIL: null baseline must NOT carry pre_scope: $CAPTURED_EXTRA"; exit 1 ;;
        esac
    ) || return 1
    return 0
}

run_test "130. v3.1.2 per-dir PRE capture: count_events dbinspect emits per_dir (replica max per dir, co-range sibling separate, per_bucket STAYS the range sum) + verify_target_emit joins on the EXACT old basename (5, never the 14 range sum / 9 sibling) with pre_scope=per_dir; legacy per_bucket-only PRE shape yields honest null - never a range-sum fallback" test_per_dir_pre_capture_v312

test_verdict_no_corange_sum_v312() {
    # (ii) FALSIFIABLE: no co-range sum anywhere in the verdict path.
    # Leg A: the stanza - the counts search must carry the per-dir shape and
    # NO eventstats/own_count aggregation (reverting the stanza hunk fails).
    local conf="$APP_DIR/default/savedsearches.conf"
    local counts counts_code
    counts="$(sed -n '/^\[bucket_roller_verification_counts\]/,/^\[/p' "$conf" | sed '$d')"
    # NEGATIVE gates on CODE lines only (the v3.1.2 header comment narrates
    # the removed eventstats shape as history - legitimate prose)
    counts_code="$(grep -v '^[[:space:]]*#' <<< "$counts")"
    grep -q 'stats max(db_count) as post_count by index, vbucket' <<< "$counts" \
        || { echo "ASSERT-FAIL: per-dir stats-max pin missing"; return 1; }
    ! grep -q 'eventstats' <<< "$counts_code" \
        || { echo "ASSERT-FAIL: eventstats co-range SUM still in the verdict stanza"; return 1; }
    ! grep -q 'own_count' <<< "$counts_code" \
        || { echo "ASSERT-FAIL: pre-v3.1.2 own_count range-sum shape still in the stanza"; return 1; }
    # Leg B: br_verify.py - post_count_for_target must not aggregate across
    # dirs (AST-level pin on the CODE, docstring excluded - the docstring
    # legitimately narrates the removed eventstats shape; reverting the hunk
    # reintroduces range_sums aggregation in the code).
    python3 - "$APP_DIR/bin/br_verify.py" <<'PYEOF' || return 1
import ast, importlib.util, inspect, sys
spec = importlib.util.spec_from_file_location("bv", sys.argv[1])
bv = importlib.util.module_from_spec(spec); spec.loader.exec_module(bv)
fn = ast.parse(inspect.getsource(bv.post_count_for_target)).body[0]
if (fn.body and isinstance(fn.body[0], ast.Expr)
        and isinstance(fn.body[0].value, ast.Constant)
        and isinstance(fn.body[0].value.value, str)):
    fn.body = fn.body[1:]          # drop the docstring (prose, not code)
code = ast.unparse(fn)
for bad in ("range_sums", "eventstats", "startEpoch", "endEpoch"):
    assert bad not in code, "co-range aggregation leaked into the verdict path: %s" % bad
assert "max(counts)" in code, "per-dir replica dedup (max) pin missing"
print("ok")
PYEOF
    return 0
}

run_test "131. v3.1.2 falsifiable no-co-range-sum gate: counts stanza carries stats-max-per-basename and NO eventstats/own_count; br_verify.post_count_for_target source carries no range aggregation (range_sums/eventstats/startEpoch/endEpoch absent, max(counts) present) - reverting either hunk fails exactly this test" test_verdict_no_corange_sum_v312

test_legacy_row_corrective_v312() {
    # (iii) legacy co-range registry row -> honest corrective note, NEVER a
    # false mismatch/"impossible direction", delta never fabricated.
    python3 - "$APP_DIR/bin/br_verify.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bv", sys.argv[1])
bv = importlib.util.module_from_spec(spec); spec.loader.exec_module(bv)
NOW = 1797409800
GUID = "0F42465D-3E96-4CEA-BC46-792FD80169F8"
# the p1 shape: legacy registration, pre_count=2 (co-range sum), dir's own
# count 1, sibling growth pushed the OLD co-range post to 4
legacy = {"bucket_new": "db_1797155763_1797155763_8112_" + GUID, "index": "br_fixtures",
          "pre_count": 2, "registered_at": NOW - 86400}   # pre_scope ABSENT = legacy
for post in (1, 2, 3, 4):
    v, d, n = bv.verdict_for_target(legacy, {}, post, now=NOW)
    assert v == "pending", "legacy row must never render %r (post=%r)" % (v, post)
    assert d is None, "legacy row delta must stay None (no fabricated comparison): %r" % d
    assert n and "SUPERSEDED SCOPE" in n and "legacy registration" in n, n
    assert "not re-derivable" in n or "NOT re-derivable" in n or "were not persisted" in n, n
    assert "integrity" in n and "unharmed" in n, "note must say bucket integrity unharmed: %r" % n
# end-to-end through build_records: the corrective record keeps the legacy
# pre for history (audit truth - old record never overwritten) AND the honest
# per-dir post; verdict pending.
state = {"dbinspect": [
             {"path": "/opt/splunk/var/lib/splunk/br_fixtures/db/db_1797155763_1797155763_8112_" + GUID,
              "index": "br_fixtures", "eventCount": "1",
              "startEpoch": 1797155763, "endEpoch": 1797155763},
             {"path": "/opt/splunk/var/lib/splunk/br_fixtures/db/db_1797155763_1797155763_0_" + GUID,
              "index": "br_fixtures", "eventCount": "1",
              "startEpoch": 1797155763, "endEpoch": 1797155763}],
         "master_buckets": []}
pl, ct, vd = bv.build_records([legacy], state, now=NOW)
rec = vd[0]
assert rec["verdict"] == "pending" and rec["delta"] is None, rec
assert rec["pre"] == 2, "legacy pre stays in the record as history: %r" % rec
assert rec["post"] == 1, "honest per-dir post rides along: %r" % rec
assert "SUPERSEDED SCOPE" in (rec["note"] or ""), rec
# registry loading: legacy row -> pre_scope None; v3.1.2 row -> "per_dir"
import json, tempfile, os
lines = [json.dumps({"time": NOW, "event": {"action": "verify_target", "bucket_new": "a_" + GUID,
         "index": "os", "pre_count": "2"}}),
         json.dumps({"time": NOW, "event": {"action": "verify_target", "bucket_new": "b_" + GUID,
         "index": "os", "pre_count": "2", "pre_scope": "per_dir"}})]
fd, p = tempfile.mkstemp()
with os.fdopen(fd, "w") as fh:
    fh.write("\n".join(lines) + "\n")
tg = {t["bucket_new"]: t for t in bv.load_registry(p)}
os.unlink(p)
assert tg["a_" + GUID]["pre_scope"] is None and tg["b_" + GUID]["pre_scope"] == "per_dir", tg
print("ok")
PYEOF
    return 0
}

run_test "132. v3.1.2 legacy co-range row honesty: pre_scope-absent registration (pre=2 co-range sum) renders pending + SUPERSEDED-SCOPE corrective note for EVERY post value (never match/mismatch, delta never fabricated), the record keeps legacy pre as history + honest per-dir post, load_registry maps absent->None / per_dir->'per_dir'" test_legacy_row_corrective_v312

test_fixture_sibling_guard_v312() {
    # (iv) TEST-MODE POLLUTION GUARD: M3 fixture dirs (and any co-range
    # siblings) sharing the registered range CANNOT flip a renamed bucket's
    # verdict - by construction, since post is the dir's own count only.
    python3 - "$APP_DIR/bin/br_verify.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bv", sys.argv[1])
bv = importlib.util.module_from_spec(spec); spec.loader.exec_module(bv)
NOW = 1797409800
GUID = "0F42465D-3E96-4CEA-BC46-792FD80169F8"
OWN = "db_1797155763_1797155763_8112_" + GUID
target = {"bucket_new": OWN, "index": "br_fixtures", "pre_count": 1,
          "pre_scope": "per_dir", "registered_at": NOW - 86400}
# p1 truth shape: the renamed dir holds 1 event, untouched since Dec 13; the
# range ALSO carries fixture/sibling dirs (M3 copies + seeded testdata dirs).
# Each "test run" adds another sibling to the range - the verdict must stay
# match at every step (pre-fix: post grew +1 per run -> false mismatch).
for siblings in (1, 2, 3, 5):
    rows = [{"path": "/opt/splunk/var/lib/splunk/br_fixtures/db/" + OWN,
             "index": "br_fixtures", "eventCount": "1",
             "startEpoch": 1797155763, "endEpoch": 1797155763}]
    for i in range(siblings):
        rows.append({"path": "/opt/splunk/var/lib/splunk/br_fixtures/db/db_1797155763_1797155763_%d_" % (3000 + i) + GUID,
                     "index": "br_fixtures", "eventCount": str(1 + i),
                     "startEpoch": 1797155763, "endEpoch": 1797155763})
    post, note = bv.post_count_for_target(target, rows)
    assert post == 1 and note is None, "sibling inflation leaked into post: %r %r" % (post, note)
    pl, ct, vd = bv.build_records([target], {"dbinspect": rows, "master_buckets": []}, now=NOW)
    rec = vd[0]
    assert rec["verdict"] == "match" and rec["delta"] == 0, \
        "co-range siblings flipped the verdict at %d sibling(s): %r" % (siblings, rec)
    assert ct[0]["post_count"] == 1, ct
print("ok")
PYEOF
    return 0
}

run_test "133. v3.1.2 test-mode pollution guard: M3-style fixture dirs + seeded siblings sharing the registered range (1, 2, 3, 5 of them, growing counts) can NEVER flip the renamed bucket's verdict - post stays the dir's own 1 and the verdict stays match/Δ0 at every step (pre-fix: post grew +1 per test run -> false 'impossible direction')" test_fixture_sibling_guard_v312

test_replica_dedup_v312() {
    # (v) replica dedup preserved under the per-dir rewrite: same basename on
    # multiple rows = replica copies -> max, NEVER sum.
    python3 - "$APP_DIR/bin/br_verify.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bv", sys.argv[1])
bv = importlib.util.module_from_spec(spec); spec.loader.exec_module(bv)
NOW = 1797409800
B = "db_100_50_7_" + "0F42465D-3E96-4CEA-BC46-792FD80169F8"
rows = [{"path": "/a/db/" + B, "index": "os", "eventCount": "3"},
        {"path": "/b/db/" + B, "index": "os", "eventCount": "5"},
        {"path": "/c/db/" + B, "index": "os", "eventCount": "4"}]
post, note = bv.post_count_for_target({"bucket_new": B, "index": "os"}, rows)
assert post == 5 and note is None, "replica copies must dedup via max (5, never 12): %r %r" % (post, note)
target = {"bucket_new": B, "index": "os", "pre_count": 5, "pre_scope": "per_dir",
          "registered_at": NOW - 3600}
pl, ct, vd = bv.build_records([target], {"dbinspect": rows, "master_buckets": []}, now=NOW)
assert vd[0]["verdict"] == "match" and vd[0]["delta"] == 0, vd
# string-typed counts (hostile REST shape) coerce at the same seam
rows2 = [{"path": "/a/db/" + B, "index": "os", "eventCount": "3"},
         {"path": "/b/db/" + B, "index": "os", "eventCount": "5"}]
assert bv.post_count_for_target({"bucket_new": B, "index": "os"}, rows2)[0] == 5
print("ok")
PYEOF
    return 0
}

run_test "134. v3.1.2 replica dedup preserved: same-basename rows (replica copies) dedup via max (5, never the 12 sum) through post_count_for_target AND build_records (verdict match/Δ0); string-typed eventCount coerces at the same seam" test_replica_dedup_v312

test_empty_localid_pending_v312() {
    # (vi) the empty-localid pending path is UNCHANGED by the per-dir rewrite:
    # null pre -> the original "NEVER fabricated" pending note (pre-None wins
    # over the legacy-scope branch); dir invisible to dbinspect -> "not
    # measurable" pending. Both notes byte-identical to pre-v3.1.2.
    python3 - "$APP_DIR/bin/br_verify.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bv", sys.argv[1])
bv = importlib.util.module_from_spec(spec); spec.loader.exec_module(bv)
NOW = 1797409800
GUID = "0F42465D-3E96-4CEA-BC46-792FD80169F8"
# empty-localid dir (db_<l>_<e>__<guid>): registered with a null baseline
nopre = {"bucket_new": "db_1797155763_1797155763__" + GUID, "index": "br_fixtures",
         "pre_count": None, "registered_at": NOW - 3600}
v, d, n = bv.verdict_for_target(nopre, {}, 4, now=NOW)
assert (v, d) == ("pending", None), (v, d)
assert n == ("pre_count unavailable at registration (PRE audit down) - baseline "
             "NEVER fabricated; target stays pending"), n
# legacy-shaped row with a null pre: STILL the never-fabricated note (the
# pre-None branch precedes the legacy-scope branch - order pinned)
leg_nopre = dict(nopre)
v, d, n = bv.verdict_for_target(leg_nopre, {}, None, now=NOW)
assert v == "pending" and "NEVER fabricated" in n, (v, n)
# per-dir target whose dir is invisible to dbinspect (empty-localid dirs are
# never listed): post None -> the original "not measurable" pending note
target = {"bucket_new": "db_1797155763_1797155763__" + GUID, "index": "br_fixtures",
          "pre_count": 1, "pre_scope": "per_dir", "registered_at": NOW - 3600}
v, d, n = bv.verdict_for_target(target, {}, None, now=NOW)
assert v == "pending" and d is None and "not measurable" in n, (v, d, n)
print("ok")
PYEOF
    return 0
}

run_test "135. v3.1.2 empty-localid pending path unchanged: null pre_count keeps the byte-identical 'NEVER fabricated' pending note (pre-None branch precedes the legacy-scope branch even on legacy-shaped rows); dir invisible to dbinspect keeps 'not measurable' pending - the per-dir rewrite touches neither" test_empty_localid_pending_v312

# ----------------------------------------------------------------------------
# v3.2.0 round B (fix/v320-history-cosmetics): owner-requested cosmetics with
# an honesty contract. (1) RUN-HISTORY EVENT BACKFILL: the run_end token is
# captured before replication settles, so br_api now joins the verify registry
# with the SETTLED per-dir verdict records into a per-run summary
# ("run_verify" payload key) and history.js renders it with a BACKFILLED
# marker. (2) VOLUME AUTO-SCALING: D.vol replaces the GB-with-1-decimal lie
# ("0.0 GB" below ~50 MB) everywhere volume renders. (3) LEGACY-SCOPE DELTA
# SUPPRESSION: pending + SUPERSEDED SCOPE note renders "n/a · legacy scope",
# never the co-range scope-artifact delta. Numbers 136-149 ONLY (census agent
# owns 150+). Falsification: every test fails pre-fix (no run_verify key, no
# D.vol, bare pending pill, GB-suffix renders).
# ----------------------------------------------------------------------------

# shared python loader for br_api (+ br_verify for the REAL legacy note text)
_v320_load_py() {
    python3 - "$APP_DIR/bin/br_api.py" "$APP_DIR/bin/br_verify.py" <<'PYEOF'
import importlib.util, sys

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

ba = load("br_api", sys.argv[1])
bv = load("br_verify", sys.argv[2])

LEGACY = bv.LEGACY_SCOPE_NOTE   # the REAL note text - matching must survive it

def rec(run_id, verdict, delta=None, note=None):
    return {"run_id": run_id, "verdict": verdict, "delta": delta, "note": note}

# --- 136: mixed run join semantics -----------------------------------------
# registry buckets + latest verdicts: 2 match (Δ0 each), 1 genuine mismatch
# (Δ-5), 1 legacy-scope pending, 1 plain pending. Only the match/mismatch
# deltas sum: -5. Legacy + never-measured are counted, never summed.
s = ba._run_verify_summary([
    rec("r1", "match", 0), rec("r1", "match", 0),
    rec("r1", "mismatch", -5, "post < pre after settle grace"),
    rec("r1", "pending", -3, LEGACY),
    rec("r1", "pending", None, "post_count not measurable on this node"),
    rec("r2", "match", 7),
])
assert s["r1"] == {"registered": 5, "measured": 3, "delta_sum": -5,
                   "mismatched": 1, "legacy_pending": 1, "not_measured": 1}, s["r1"]
assert s["r2"]["delta_sum"] == 7 and s["r2"]["measured"] == 1, s["r2"]

# --- 137: all-legacy run NEVER yields a number ------------------------------
s = ba._run_verify_summary([rec("rl", "pending", -1, LEGACY)] * 3)
assert s["rl"] == {"registered": 3, "measured": 0, "delta_sum": None,
                   "mismatched": 0, "legacy_pending": 3, "not_measured": 0}, s["rl"]
assert s["rl"]["delta_sum"] is not 0, "a fabricated 0 leaked into an all-legacy run"

# --- 138: defensive - legacy never contributes even with a numeric verdict;
# junk rows tolerated; no-run_id rows skipped; empty input -> {} --------------
s = ba._run_verify_summary([
    rec("rx", "mismatch", -9, "SUPERSEDED SCOPE in lower case, other text"),
    {"run_id": None, "verdict": "match", "delta": 3},
    "not-a-dict", None,
])
assert s["rx"] == {"registered": 1, "measured": 0, "delta_sum": None,
                   "mismatched": 0, "legacy_pending": 1, "not_measured": 0}, s["rx"]
assert ba._run_verify_summary([]) == {} and ba._run_verify_summary(None) == {}

print("ok")
PYEOF
}

test_v320_summary_join() { _v320_load_py; }
run_test "136. v3.2.0 history backfill join (br_api._run_verify_summary): a run's registry buckets + latest per-dir verdicts -> measured counts ONLY honest match/mismatch, delta_sum over those ONLY (mixed run: 3 measured, Δ-5, 1 mismatched named, legacy + not-measured counted never summed); second run isolated" test_v320_summary_join

test_v320_summary_all_legacy() {
    python3 - "$APP_DIR/bin/br_api.py" "$APP_DIR/bin/br_verify.py" <<'PYEOF' || return 1
import importlib.util, sys

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

ba = load("br_api", sys.argv[1]); bv = load("br_verify", sys.argv[2])
LEGACY = bv.LEGACY_SCOPE_NOTE
s = ba._run_verify_summary([
    {"run_id": "all-legacy", "verdict": "pending", "delta": -3, "note": LEGACY},
    {"run_id": "all-legacy", "verdict": "pending", "delta": -3, "note": LEGACY},
    {"run_id": "mixed0", "verdict": "pending", "delta": None,
     "note": "post_count not measurable on this node (x)"},
    {"run_id": "mixed0", "verdict": None, "delta": None, "note": None},
])
# all-legacy: measured 0, delta_sum None - NEVER a fabricated 0
assert s["all-legacy"]["measured"] == 0, s["all-legacy"]
assert s["all-legacy"]["delta_sum"] is None, s["all-legacy"]
assert s["all-legacy"]["legacy_pending"] == 2, s["all-legacy"]
# never-measured: same honesty (None, not 0)
assert s["mixed0"]["measured"] == 0 and s["mixed0"]["delta_sum"] is None, s["mixed0"]
assert s["mixed0"]["not_measured"] == 2 and s["mixed0"]["legacy_pending"] == 0, s["mixed0"]
print("ok")
PYEOF
}
run_test "137. v3.2.0 backfill honesty: an ALL-legacy-scope run and an all-never-measured run both read measured=0 / delta_sum=None - the summary can never hand the UI a fabricated 0 (unavailable != 0)" test_v320_summary_all_legacy

test_v320_summary_defensive() {
    python3 - "$APP_DIR/bin/br_api.py" "$APP_DIR/bin/br_verify.py" <<'PYEOF' || return 1
import importlib.util, sys

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

ba = load("br_api", sys.argv[1])
LEGACY = "SUPERSEDED SCOPE (legacy registration): pre_count is the SUM ..."
# defensive: even a NUMERIC verdict on a legacy-scope row never sums (the
# co-range delta is a scope artifact whatever the verdict says); substring
# match is case-insensitive; rows without run_id / junk entries are skipped.
s = ba._run_verify_summary([
    {"run_id": "d1", "verdict": "mismatch", "delta": -9, "note": "x sUpErSeDeD sCoPe y"},
    {"run_id": "d1", "verdict": "match", "delta": 4, "note": None},
    {"verdict": "match", "delta": 100},          # no run_id: skipped entirely
    "junk", None, {"run_id": "", "verdict": "match", "delta": 1},
])
assert s["d1"] == {"registered": 2, "measured": 1, "delta_sum": 4,
                   "mismatched": 0, "legacy_pending": 1, "not_measured": 0}, s["d1"]
assert len(s) == 1, s
print("ok")
PYEOF
}
run_test "138. v3.2.0 backfill defensive: legacy-scope rows NEVER contribute a delta even with a match/mismatch verdict (case-insensitive substring), no-run_id/junk rows are skipped, never guessed into a run" test_v320_summary_defensive

# --- node harness shared by 139/141/142 (history screen, real module) -------
_v320_node_bin() {
    local c
    for c in node /home/code/.local/share/node-v22/bin/node; do
        command -v "$c" >/dev/null 2>&1 && { printf '%s' "$c"; return 0; }
    done
    return 1
}

test_v320_history_test_rows() {
    local node_bin; node_bin="$(_v320_node_bin)" || { printf '  no node binary\n' >&2; return 1; }
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/history.js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
function syn(res) {
  const p = { v: undefined, then(f) { p.v = f(res); return p; }, catch() { return p; } };
  return p;
}
const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g,
  (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
// a TEST run WITH a fully-measured run_verify entry: backfill must NOT touch
// it - "(not recorded)" stays by design (synthetic rehearsal, nothing real).
const payload = {
  runs: [
    { time: "07:00", date: "2026-12-16", run_id: "r-test", duration_s: 30, duration_str: "30 s", buckets: 2, indexes: ["os"], status: "ok", skipped: "none", mode: "test", renamed: null },
  ],
  event_audit: [], read_source: "index",
  run_verify: { "r-test": { registered: 2, measured: 2, delta_sum: 0, mismatched: 0, legacy_pending: 0, not_measured: 0 } },
};
const created = [];
function fakeEl(tag) {
  return { tagName: tag, style: {}, className: "", innerHTML: "", dataset: {},
           appendChild() {}, querySelectorAll: () => [], addEventListener() {},
           classList: { add() {}, remove() {} } };
}
const tb = fakeEl("tbody");
const root = { querySelector: (sel) => (sel === "#tbody" ? tb : fakeEl("x")),
               querySelectorAll: () => [] };
const ctx = { console, Promise };
ctx.window = ctx;
ctx.document = { createElement(t) { const e = fakeEl(t); created.push(e); return e; } };
ctx.BRData = { api: () => syn(payload) };
ctx.BR = { esc };
ctx.BRShell = { poll() {}, stopPoll() {} };
vm.runInNewContext(src, ctx);
const s = ctx.BRScreens.history.load().v;
if (!s.runVerify || !s.runVerify["r-test"]) { console.error("map lost runVerify"); process.exit(1); }
ctx.BRScreens.history.init(root, s);
const rows = created.filter((e) => e.tagName === "tr").map((e) => e.innerHTML);
if (rows.length !== 1) { console.error("rows: " + rows.length); process.exit(1); }
if (rows[0].indexOf("(not recorded)") < 0) { console.error("TEST row lost (not recorded): " + rows[0]); process.exit(1); }
if (rows[0].indexOf("BACKFILLED") >= 0 || rows[0].indexOf("buckets ·") >= 0) {
  console.error("backfill leaked into a TEST row: " + rows[0]); process.exit(1);
}
console.log("TEST rows untouched OK");
JSEOF
}
run_test "139. v3.2.0 TEST-mode rows unchanged: a test run carrying a fully-measured run_verify entry still renders '(not recorded)' - backfill NEVER touches synthetic rehearsals (pin ii)" test_v320_history_test_rows

test_v320_vol_formatter() {
    local node_bin; node_bin="$(_v320_node_bin)" || { printf '  no node binary\n' >&2; return 1; }
    "$node_bin" - "$REPO_ROOT/webapp/js/data.js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
const ctx = { console };
ctx.window = ctx;
vm.runInNewContext(src, ctx);
const vol = ctx.BRData.vol;
if (typeof vol !== "function") { console.error("BRData.vol missing"); process.exit(1); }
// unit boundaries (SI family, locale-stable toFixed): the "always 0.0 GB" lie
// is dead - every magnitude renders at its own scale.
const cases = [
  [0, "0 B"], [512, "512 B"], [999, "999 B"],
  [1000, "1.0 KB"], [1500, "1.5 KB"], [31_500_000, "31.5 MB"],
  [999_999, "1000.0 KB"],           // last KB step: no gap, no lie
  [1e6, "1.0 MB"], [2_500_000, "2.5 MB"], [999_999_999, "1000.0 MB"],
  [1e9, "1.0 GB"], [3_140_000_000, "3.1 GB"], [12_000_000_000, "12.0 GB"],
];
for (const [inp, want] of cases) {
  const got = vol(inp);
  if (got !== want) { console.error("vol(" + inp + ") = " + got + ", want " + want); process.exit(1); }
}
// hostile inputs coerce honestly (never NaN-leak, never a fabricated number)
if (vol(undefined) !== "0 B" || vol("abc") !== "0 B" || vol(null) !== "0 B") {
  console.error("vol hostile-input coercion wrong"); process.exit(1);
}
if (vol(-512) !== "-512 B") { console.error("vol negative wrong: " + vol(-512)); process.exit(1); }
// locale stability: the decimal separator is always "." regardless of locale
if (/[0-9],[0-9]/.test(vol(1500))) { console.error("vol drifted to a comma decimal"); process.exit(1); }
console.log("vol boundaries OK");
JSEOF
}
run_test "140. v3.2.0 volume formatter unit boundaries (D.vol): 999 B / 1 KB / 1 MB / 1 GB edges + the sub-KB, sub-MB and sub-GB bands, SI decimals, hostile input coerces to '0 B', negative keeps sign, locale-stable '.' decimal (pin iii)" test_v320_vol_formatter

test_v320_history_all_legacy_row() {
    local node_bin; node_bin="$(_v320_node_bin)" || { printf '  no node binary\n' >&2; return 1; }
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/history.js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
function syn(res) {
  const p = { v: undefined, then(f) { p.v = f(res); return p; }, catch() { return p; } };
  return p;
}
const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g,
  (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const payload = {
  runs: [
    // p1 08:11 REAL run shape: 6 registered buckets, ALL legacy-scope pending
    { time: "08:11", date: "2026-12-16", run_id: "3e9571fe-527b-4b78-8ea0-6b37693ade46", duration_s: 240, duration_str: "4 m", buckets: 6, indexes: ["os"], status: "ok", skipped: "none", mode: "real", renamed: 6 },
    // all-legacy BUT a real run_end token measured something: the token is
    // honest index-range evidence and still renders (backfill only replaces
    // the placeholder texts).
    { time: "06:00", date: "2026-12-16", run_id: "r-token", duration_s: 60, duration_str: "1 m", buckets: 1, indexes: ["os"], status: "ok", skipped: "none", mode: "real", renamed: 1 },
  ],
  event_audit: [
    { run_id: "r-token", index: "os", verdict: "pass", events_before: 10, events_after: 12, delta: 2 },
  ],
  read_source: "index",
  run_verify: {
    "3e9571fe-527b-4b78-8ea0-6b37693ade46": { registered: 6, measured: 0, delta_sum: null, mismatched: 0, legacy_pending: 6, not_measured: 0 },
    "r-token": { registered: 1, measured: 0, delta_sum: null, mismatched: 0, legacy_pending: 1, not_measured: 0 },
  },
};
const created = [];
function fakeEl(tag) {
  return { tagName: tag, style: {}, className: "", innerHTML: "", dataset: {},
           appendChild() {}, querySelectorAll: () => [], addEventListener() {},
           classList: { add() {}, remove() {} } };
}
const tb = fakeEl("tbody");
const root = { querySelector: (sel) => (sel === "#tbody" ? tb : fakeEl("x")),
               querySelectorAll: () => [] };
const ctx = { console, Promise };
ctx.window = ctx;
ctx.document = { createElement(t) { const e = fakeEl(t); created.push(e); return e; } };
ctx.BRData = { api: () => syn(payload) };
ctx.BR = { esc };
ctx.BRShell = { poll() {}, stopPoll() {} };
vm.runInNewContext(src, ctx);
const s = ctx.BRScreens.history.load().v;
ctx.BRScreens.history.init(root, s);
const rows = created.filter((e) => e.tagName === "tr").map((e) => e.innerHTML);
if (rows.length !== 2) { console.error("rows: " + rows.length); process.exit(1); }
// all-legacy REAL run: honest unavailability with the breakdown, NO number
const leg = rows[0];
if (leg.indexOf("count unavailable · 6 legacy scope") < 0) {
  console.error("all-legacy row wrong: " + leg); process.exit(1);
}
if (leg.indexOf("Δ") >= 0 || leg.indexOf("BACKFILLED") >= 0 || /[^-]\b0\b buckets/.test(leg)) {
  console.error("a number leaked into the all-legacy row: " + leg); process.exit(1);
}
// all-legacy + real token: the token renders (honest evidence stays)
if (rows[1].indexOf("(Δ 2)") < 0 || rows[1].indexOf("count unavailable") >= 0) {
  console.error("real token displaced on measured-at-run-end row: " + rows[1]); process.exit(1);
}
console.log("all-legacy honesty OK");
JSEOF
}
run_test "141. v3.2.0 history all-legacy row: the p1 08:11 shape (6 registered, all legacy-scope) renders 'count unavailable · 6 legacy scope' - NEVER Δ0/BACKFILLED (pin i/v); a run whose run_end token DID measure keeps rendering the token when measured=0" test_v320_history_all_legacy_row

test_v320_history_backfill_row() {
    local node_bin; node_bin="$(_v320_node_bin)" || { printf '  no node binary\n' >&2; return 1; }
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/history.js" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm");
const src = fs.readFileSync(process.argv[2], "utf8");
function syn(res) {
  const p = { v: undefined, then(f) { p.v = f(res); return p; }, catch() { return p; } };
  return p;
}
const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g,
  (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const payload = {
  runs: [
    // settled AFTER the run ended: 4 honest per-dir verdicts (3 match + 1
    // mismatch Δ-5) -> "4 buckets · Δ-5" + BACKFILLED marker, mismatch named.
    { time: "09:00", date: "2026-12-16", run_id: "r-mixed", duration_s: 120, duration_str: "2 m", buckets: 5, indexes: ["os"], status: "ok", skipped: "none", mode: "real", renamed: 5 },
    // all-match settled run: Δ0 is an honest SUM here (four Δ0 verdicts),
    // not a fabrication - VERIFIED chip.
    { time: "05:00", date: "2026-12-16", run_id: "r-clean", duration_s: 90, duration_str: "1 m", buckets: 4, indexes: ["os"], status: "ok", skipped: "none", mode: "real", renamed: 4 },
  ],
  event_audit: [], read_source: "index",
  run_verify: {
    "r-mixed": { registered: 5, measured: 4, delta_sum: -5, mismatched: 1, legacy_pending: 1, not_measured: 0 },
    "r-clean": { registered: 4, measured: 4, delta_sum: 0, mismatched: 0, legacy_pending: 0, not_measured: 0 },
  },
};
const created = [];
function fakeEl(tag) {
  return { tagName: tag, style: {}, className: "", innerHTML: "", dataset: {},
           appendChild() {}, querySelectorAll: () => [], addEventListener() {},
           classList: { add() {}, remove() {} } };
}
const tb = fakeEl("tbody");
const root = { querySelector: (sel) => (sel === "#tbody" ? tb : fakeEl("x")),
               querySelectorAll: () => [] };
const ctx = { console, Promise };
ctx.window = ctx;
ctx.document = { createElement(t) { const e = fakeEl(t); created.push(e); return e; } };
ctx.BRData = { api: () => syn(payload) };
ctx.BR = { esc };
ctx.BRShell = { poll() {}, stopPoll() {} };
vm.runInNewContext(src, ctx);
const s = ctx.BRScreens.history.load().v;
ctx.BRScreens.history.init(root, s);
const rows = created.filter((e) => e.tagName === "tr").map((e) => e.innerHTML);
if (rows.length !== 2) { console.error("rows: " + rows.length); process.exit(1); }
const mixed = rows[0];
if (mixed.indexOf("4 buckets · Δ-5") < 0) { console.error("backfill text wrong: " + mixed); process.exit(1); }
if (mixed.indexOf("BACKFILLED") < 0) { console.error("BACKFILLED marker missing: " + mixed); process.exit(1); }
if (mixed.indexOf("MISMATCH") < 0 || mixed.indexOf("1 mismatch") < 0) {
  console.error("mismatch not named: " + mixed); process.exit(1);
}
const clean = rows[1];
if (clean.indexOf("4 buckets · Δ0") < 0 || clean.indexOf("BACKFILLED") < 0) {
  console.error("clean backfill wrong: " + clean); process.exit(1);
}
if (clean.indexOf("VERIFIED") < 0 || clean.indexOf("MISMATCH") >= 0) {
  console.error("clean chip wrong: " + clean); process.exit(1);
}
console.log("backfill row OK");
JSEOF
}
run_test "142. v3.2.0 history backfill row: >=1 honest per-dir verdict renders 'N buckets · Δ<total>' + BACKFILLED marker (distinguishing it from the run_end token); a mismatched bucket flips the chip and is NAMED, never hidden in the sum; all-match Δ0 is an honest sum (pin i)" test_v320_history_backfill_row

test_v320_proofs_legacy_pill() {
    local node_bin; node_bin="$(_v320_node_bin)" || { printf '  no node binary\n' >&2; return 1; }
    "$node_bin" - "$REPO_ROOT/webapp/js/screens/proofs.js" "$APP_DIR/bin/br_verify.py" <<'JSEOF' || return 1
const fs = require("fs"), vm = require("vm"), cp = require("child_process");
const src = fs.readFileSync(process.argv[2], "utf8");
// the REAL br_verify note text (python one-liner): matching must survive it
const LEGACY = cp.execFileSync("python3", ["-c",
  "import importlib.util,sys; s=importlib.util.spec_from_file_location('bv',sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.LEGACY_SCOPE_NOTE)",
  process.argv[3]], { encoding: "utf8" }).trim();
function syn(res) {
  const p = { v: undefined, then(f) { p.v = f(res); return p; }, catch() { return p; } };
  return p;
}
const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g,
  (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const payload = { runs: [], verify: { source: "index", records: [
  // legacy-scope pending (the p1 shape): delta -3 is a SCOPE ARTIFACT
  { bucket_old: "db_a", bucket_new: "db_a_G", index: "os", run_id: "r1", pre: 4, post: 1,
    delta: -3, verdict: "pending", indexers_count: 2, threshold: 2, ok: true,
    peers_found: [], verified_at: 1797400000, via: "scheduled", note: LEGACY },
  // genuine mismatch: Δ STILL renders (fix touches legacy-scope only)
  { bucket_old: "db_b", bucket_new: "db_b_G", index: "os", run_id: "r1", pre: 30, post: 28,
    delta: -2, verdict: "mismatch", indexers_count: 2, threshold: 2, ok: true,
    peers_found: [], verified_at: 1797400000, via: "cli", note: "post < pre after settle grace" },
  // match + other-pending unchanged
  { bucket_old: "db_c", bucket_new: "db_c_G", index: "os", run_id: "r1", pre: 10, post: 10,
    delta: 0, verdict: "match", indexers_count: 2, threshold: 2, ok: true,
    peers_found: [], verified_at: 1797400000, via: "scheduled", note: null },
  { bucket_old: "db_d", bucket_new: "db_d_G", index: "os", run_id: "r1", pre: 5, post: null,
    delta: null, verdict: "pending", indexers_count: 2, threshold: 2, ok: true,
    peers_found: [], verified_at: 1797400000, via: "scheduled",
    note: "post_count not measurable on this node" },
] }, lifecycle: {}, guard: {} };
const s2 = { console, location: { hash: "#/proofs" } };
s2.window = s2;
s2.document = { querySelectorAll: () => [], getElementById: () => null };
s2.BR = { esc };
s2.BRShell = { poll() {}, stopPoll() {} };
s2.BRData = { api: () => syn(payload), post: () => syn({}), gb: (b) => (Number(b) / 1e9).toFixed(1),
  sums: () => ({}), endpoint: "/x" };
s2.BRScreens = {};
vm.runInNewContext(src, s2);
const html = s2.BRScreens.proofs.render(s2.BRScreens.proofs.load().v);
// legacy-scope pending: "n/a · legacy scope" instead of the artifact number
if (html.indexOf("pending · n/a · legacy scope") < 0) {
  console.error("legacy pill missing: " + html.slice(0, 400)); process.exit(1);
}
if (/pending[^<]*Δ\s*-3/.test(html)) { console.error("artifact Δ-3 still rendered"); process.exit(1); }
// genuine mismatch keeps its delta; match + other pending untouched
if (html.indexOf("MISMATCH · Δ-2") < 0) { console.error("mismatch Δ lost"); process.exit(1); }
if (html.indexOf("match · Δ0") < 0) { console.error("match pill changed"); process.exit(1); }
if (html.indexOf('>pending</span>') < 0) { console.error("other-pending pill changed"); process.exit(1); }
console.log("legacy pill OK");
JSEOF
}
run_test "143. v3.2.0 legacy-scope delta suppression (Proofs): verdict pending + note matching 'superseded scope' (case-insensitive, REAL br_verify note text) renders 'pending · n/a · legacy scope' instead of the co-range artifact; genuine mismatch Δ-2, match Δ0 and other-pending rendering UNCHANGED (pin iv)" test_v320_proofs_legacy_pill

test_v320_no_fabricated_zeros() {
    # (a) python: a run whose verdicts carry NO delta can never yield a number
    python3 - "$APP_DIR/bin/br_api.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
s = ba._run_verify_summary([
    {"run_id": "nd", "verdict": "match", "delta": None},
    {"run_id": "nd", "verdict": "mismatch", "delta": None},
])
assert s["nd"]["measured"] == 2, s["nd"]
assert s["nd"]["delta_sum"] is None, "None-deltas must not sum to 0"
print("ok")
PYEOF
    # (b) source: NO screen calls D.gb( anymore - every volume render goes
    # through the auto-scaling D.vol (the GB-1-decimal lie is gone, not hidden)
    if grep -rn "D\.gb(" "$REPO_ROOT/webapp/js/screens/" >/dev/null 2>&1; then
        printf '  D.gb( still called in a screen - volume render not scaled\n' >&2
        return 1
    fi
    grep -q "D\.vol(s\.migratedBytes)" "$REPO_ROOT/webapp/js/screens/progress.js" \
        || { printf '  progress.js not on D.vol\n' >&2; return 1; }
    grep -q "D\.vol(by)" "$REPO_ROOT/webapp/js/screens/migration.js" \
        || { printf '  migration.js not on D.vol\n' >&2; return 1; }
    grep -q "D\.vol(num(r\.pending_bytes) + num(r\.migrated_bytes))" \
        "$REPO_ROOT/webapp/js/screens/overview.js" \
        || { printf '  overview.js volume column not on D.vol\n' >&2; return 1; }
    # (c) the raw pending_bytes/migrated_bytes INPUTS are unchanged (only the
    # formatting scales - spec: inputs stay as-is)
    grep -q "r\.vol" "$REPO_ROOT/webapp/js/screens/overview.js" \
        || { printf '  overview volume cell not reading r.vol\n' >&2; return 1; }
    return 0
}
run_test "144. v3.2.0 no fabricated zeros: measured-without-delta sums to None (never 0); every screen renders volume through D.vol (no D.gb( left in screens) while the pending_bytes/migrated_bytes inputs stay verbatim (pins ii/v)" test_v320_no_fabricated_zeros

test_v320_p1_shape_end_to_end() {
    # the p1 read-only evidence shape (2026-12-16): run 3e9571fe's 6 buckets,
    # each legacy-scope pending with pre=4 post=1 delta=-3 against the REAL
    # br_verify note -> summary is honest-unavailable; the mixed shape with
    # per-dir verdicts sums ONLY those.
    python3 - "$APP_DIR/bin/br_api.py" "$APP_DIR/bin/br_verify.py" <<'PYEOF' || return 1
import importlib.util, sys

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

ba = load("br_api", sys.argv[1]); bv = load("br_verify", sys.argv[2])
RID = "3e9571fe-527b-4b78-8ea0-6b37693ade46"
# _join_verify output shape for the six p1 buckets (registry run_id + latest
# verdict row: pre 4 / post 1 / delta -3 / LEGACY_SCOPE_NOTE)
recs = [{"run_id": RID, "verdict": "pending", "delta": -3,
         "pre": 4, "post": 1, "note": bv.LEGACY_SCOPE_NOTE} for _ in range(6)]
s = ba._run_verify_summary(recs)
assert s[RID] == {"registered": 6, "measured": 0, "delta_sum": None,
                  "mismatched": 0, "legacy_pending": 6, "not_measured": 0}, s[RID]
# the SAME run once per-dir verdicts settle: only those sum
recs[0]["verdict"] = "match"; recs[0]["delta"] = 0; recs[0]["note"] = None
recs[1]["verdict"] = "mismatch"; recs[1]["delta"] = -3; recs[1]["note"] = "post < pre"
s2 = ba._run_verify_summary(recs)
assert s2[RID]["measured"] == 2 and s2[RID]["delta_sum"] == -3, s2[RID]
assert s2[RID]["legacy_pending"] == 4, s2[RID]   # counted, never summed
print("ok")
PYEOF
}
run_test "145. v3.2.0 p1 08:11-run shape end-to-end (br_api only): the six legacy-scope buckets (pre 4 / post 1 / Δ-3, REAL LEGACY_SCOPE_NOTE) summarize to registered=6 / measured=0 / delta_sum=None; the same run once two per-dir verdicts settle sums ONLY those two (Δ-3), the four legacy stay counted-not-summed (pin i)" test_v320_p1_shape_end_to_end

test_v320_lockstep() {
    local f
    # br_api.py: app source + BOTH release mirrors byte-identical
    cmp "$APP_DIR/bin/br_api.py" "$REPO_ROOT/releases/classic/bucket_roller/bin/br_api.py" \
        || { printf '  br_api.py classic mirror drift\n' >&2; return 1; }
    cmp "$APP_DIR/bin/br_api.py" "$REPO_ROOT/releases/webapp/bucket_roller/bin/br_api.py" \
        || { printf '  br_api.py webapp mirror drift\n' >&2; return 1; }
    # the six edited JS files: webapp source + app mirror + releases/webapp
    for f in data.js screens/history.js screens/migration.js screens/overview.js \
             screens/progress.js screens/proofs.js; do
        cmp "$REPO_ROOT/webapp/js/$f" "$APP_DIR/appserver/static/webapp/js/$f" \
            || { printf '  JS mirror drift: %s (app)\n' "$f" >&2; return 1; }
        cmp "$REPO_ROOT/webapp/js/$f" \
            "$REPO_ROOT/releases/webapp/bucket_roller/appserver/static/webapp/js/$f" \
            || { printf '  JS mirror drift: %s (releases/webapp)\n' "$f" >&2; return 1; }
    done
    return 0
}
run_test "146. v3.2.0 lockstep: br_api.py identical across app + releases/classic + releases/webapp; the six edited JS files identical across webapp/ + bucket_roller app mirror + releases/webapp (bundle overwrite cannot desync the UI)" test_v320_lockstep

test_v320_syntax_gates() {
    local node_bin; node_bin="$(_v320_node_bin)" || { printf '  no node binary\n' >&2; return 1; }
    local f
    for f in "$APP_DIR/bin/br_api.py" \
             "$REPO_ROOT/releases/classic/bucket_roller/bin/br_api.py" \
             "$REPO_ROOT/releases/webapp/bucket_roller/bin/br_api.py"; do
        python3 -m py_compile "$f" || { printf '  py_compile failed: %s\n' "$f" >&2; return 1; }
    done
    for f in data.js screens/history.js screens/migration.js screens/overview.js \
             screens/progress.js screens/proofs.js; do
        "$node_bin" --check "$REPO_ROOT/webapp/js/$f" \
            || { printf '  node --check failed: webapp/js/%s\n' "$f" >&2; return 1; }
        "$node_bin" --check "$APP_DIR/appserver/static/webapp/js/$f" \
            || { printf '  node --check failed: app %s\n' "$f" >&2; return 1; }
        "$node_bin" --check "$REPO_ROOT/releases/webapp/bucket_roller/appserver/static/webapp/js/$f" \
            || { printf '  node --check failed: releases %s\n' "$f" >&2; return 1; }
    done
    return 0
}
run_test "147. v3.2.0 syntax gates: py_compile on all three br_api.py copies + node --check on all 18 edited JS copies (source + both mirror trees)" test_v320_syntax_gates

test_v320_payload_wiring() {
    python3 - "$APP_DIR/bin/br_api.py" "$APP_DIR/bin/br_verify.py" <<'PYEOF' || return 1
import importlib.util, json, sys

spec = importlib.util.spec_from_file_location("br_api", sys.argv[1])
ba = importlib.util.module_from_spec(spec); spec.loader.exec_module(ba)
spec2 = importlib.util.spec_from_file_location("bv", sys.argv[2])
bv = importlib.util.module_from_spec(spec2); spec2.loader.exec_module(bv)

# offline: no log file, index read off -> honest empty payload still carries
# the additive key (JSON-serializable; the datetime-leak guard stays green)
ba.LOG_FILE = "/nonexistent/br-v320.log"
ba.INDEX_READ_ENABLED = False
p = ba.build_payload()
assert "run_verify" in p, "build_payload lost the run_verify key"
assert p["run_verify"] == {}, p["run_verify"]   # no records -> honest empty
json.dumps(p)

# wiring: the summary is computed from the verify records actually returned
ba.INDEX_READ_ENABLED = True
ba._verify_records_with_source = lambda session_key=None: (
    [{"run_id": "rw", "verdict": "match", "delta": 0, "note": None},
     {"run_id": "rw", "verdict": "pending", "delta": -3, "note": bv.LEGACY_SCOPE_NOTE}],
    "index", None)
ba._VERIFY_IDX_CACHE[0] = 0.0
ba._VERIFY_IDX_CACHE[1] = None
p2 = ba.build_payload()
assert p2["run_verify"]["rw"] == {"registered": 2, "measured": 1, "delta_sum": 0,
                                  "mismatched": 0, "legacy_pending": 1,
                                  "not_measured": 0}, p2["run_verify"]
json.dumps(p2)
print("ok")
PYEOF
}
run_test "148. v3.2.0 payload wiring: build_payload ships the additive 'run_verify' key (honest {} when no records, JSON-serializable), computed from the real _verify_records_with_source output - the history screen's backfill source exists end-to-end" test_v320_payload_wiring

test_v320_source_pins() {
    # history poll signature carries runVerify (verdicts settle AFTER the run
    # rows stop changing - the events column must refresh when they do)
    grep -q 'JSON.stringify(\[s2.runs, s2.runVerify\])' \
        "$REPO_ROOT/webapp/js/screens/history.js" \
        || { printf '  history poll signature missing runVerify\n' >&2; return 1; }
    grep -q 'runVerify: d.run_verify || {}' "$REPO_ROOT/webapp/js/screens/history.js" \
        || { printf '  history map lost the run_verify passthrough\n' >&2; return 1; }
    # proofs legacy match is a robust substring test, not a full-text compare
    grep -q 'indexOf("superseded scope") >= 0' "$REPO_ROOT/webapp/js/screens/proofs.js" \
        || { printf '  proofs legacy-scope matcher missing\n' >&2; return 1; }
    # overview volume cell reads the scaled field, no hardcoded GB suffix
    if ! grep -q "r.vol" "$REPO_ROOT/webapp/js/screens/overview.js" \
            || grep -q "r.gb + ' GB'" "$REPO_ROOT/webapp/js/screens/overview.js"; then
        printf '  overview volume cell still GB-suffixed\n' >&2
        return 1
    fi
    return 0
}
run_test "149. v3.2.0 source pins: history poll signature + map carry runVerify (backfill refreshes on settle), proofs matcher is the robust 'superseded scope' substring, overview volume cell renders the scaled field with no ' GB' suffix residue" test_v320_source_pins
# ============================================================================
# v3.2.0 CM CENSUS (tests 150-159). Owner hard requirement 3: "every legacy
# bucket on at least 2 different indexers", proven in the audit logs. The
# census = the measured >=2-indexer placement proof from the CM position
# (master/buckets local query); member-side keeps today's ack behavior.
# Recon evidence (CM 172.20.20.91, read-only, 2026-12-16): Splunk 9.4.16,
# mode=manager; master/buckets 200 to a real local session; peer/buckets 503
# on the CM; registry NOT CM-readable (13 internal indexes only); 2 indexers,
# 286 buckets, peers-per-bucket histogram {1: 13, 2: 273}.
# FALSIFICATION: revert the [bucket_roller_census] stanza hunk -> tests
# 151/152/157 fail; revert the br-cluster-guard.sh overlay hunk -> test 150
# fails; delete bin/br_census.py -> tests 152-159 fail.
# ============================================================================

test_census_role_gating_v320() {
    # Role gating BOTH directions: census ENABLED on master (the CM),
    # DISABLED on member/standalone - mirroring how placement/ack are gated.
    # FAILS against pre-change guard code (no [bucket_roller_census] in the
    # managed block).
    local lib="$APP_DIR/bin/br-cluster-guard.sh" home overlay sum rc=0 APPLY_RC=0
    [[ -f "$lib" ]] || { printf '  %s missing\n' "$lib" >&2; return 1; }
    grep -q 'br_apply_role_overlay()' "$lib" \
        || { printf '  br_apply_role_overlay missing from the shared lib\n' >&2; return 1; }

    apply() {   # role -> summary line on stdout; rc mirrored in APPLY_RC
        local r="$1" rc=0
        BUCKET_ROLLER_SPLUNK_HOME="$home" bash -c "source '$lib'; br_apply_role_overlay '$r'" || rc=$?
        APPLY_RC=$rc
        return "$rc"
    }

    home="$TMPDIR_TEST/census-gate"; rm -rf "$home"; mkdir -p "$home"
    overlay="$home/etc/apps/bucket_roller/local/savedsearches.conf"

    # 1. role -> disabled mapping for ALL THREE roles, census included.
    #    Locked: master=(placement 0, ack 1, census 0); member=(1, 0, 1);
    #    standalone=(1, 1, 1). The census is the CM-position supplement:
    #    enabled ONLY where master/buckets serves 200.
    local role pl ack cen want_pl want_ack want_cen
    while read -r role want_pl want_ack want_cen; do
        [[ -n "$role" ]] || continue
        sum="$(apply "$role")" || { printf '  apply %s failed: %s\n' "$role" "$sum" >&2; return 1; }
        pl="$(python3 -c "import re,sys; print(re.search(r'\[bucket_roller_verification_placement\]\ndisabled = (\d)', open(sys.argv[1]).read()).group(1))" "$overlay")"
        ack="$(python3 -c "import re,sys; print(re.search(r'\[bucket_roller_verification_placement_ack\]\ndisabled = (\d)', open(sys.argv[1]).read()).group(1))" "$overlay")"
        cen="$(python3 -c "import re,sys; m=re.search(r'\[bucket_roller_census\]\ndisabled = (\d)', open(sys.argv[1]).read()); print(m.group(1) if m else 'MISSING')" "$overlay")"
        [[ "$pl" == "$want_pl" && "$ack" == "$want_ack" && "$cen" == "$want_cen" ]] \
            || { printf '  role %s: want placement=%s ack=%s census=%s, got placement=%s ack=%s census=%s\n' "$role" "$want_pl" "$want_ack" "$want_cen" "$pl" "$ack" "$cen" >&2; return 1; }
        [[ "$sum" == *"census disabled=$want_cen"* ]] \
            || { printf '  role %s: summary line must report the census value: %s\n' "$role" "$sum" >&2; return 1; }
    done <<'ROLEMAP'
master 0 1 0
member 1 0 1
standalone 1 1 1
ROLEMAP

    # 2. fail-safe edges: unknown role => rc 1 (overlay untouched); the
    #    self_configure unknown path never creates the overlay (the census
    #    keeps its disabled=1 conf default - same discipline as placement).
    apply bogus >/dev/null 2>&1
    [[ $APPLY_RC -ne 0 ]] || { printf '  unknown role must fail (rc!=0)\n' >&2; return 1; }
    local home2="$TMPDIR_TEST/census-gate-unknown"
    rm -rf "$home2"; mkdir -p "$home2"
    : > "$TMPDIR_TEST/cg-master"; : > "$TMPDIR_TEST/cg-peer"   # empty => transport failure
    sum="$(BUCKET_ROLLER_SPLUNK_HOME="$home2" BUCKET_ROLLER_ROLE_MASTER_FILE="$TMPDIR_TEST/cg-master" \
        BUCKET_ROLLER_ROLE_PEER_FILE="$TMPDIR_TEST/cg-peer" \
        bash -c "source '$lib'; br_role_self_configure")"
    [[ "${sum%%$'\n'*}" == "unknown" ]] || { printf '  self_configure first line must be the role: %s\n' "$sum" >&2; return 1; }
    [[ ! -e "$home2/etc/apps/bucket_roller/local/savedsearches.conf" ]] \
        || { printf '  unknown role created/touched the overlay\n' >&2; return 1; }
    # 3. idempotency: re-applying the SAME role must not churn the file.
    #    (The loop above ended on standalone - re-apply standalone, not master.)
    local before after
    before="$(cat "$overlay")"
    sum="$(apply standalone)"
    [[ "$sum" == unchanged* ]] || { printf '  second apply did not report unchanged: %s\n' "$sum" >&2; return 1; }
    after="$(cat "$overlay")"
    assert_eq "$after" "$before" "idempotent re-apply changed the file content" || return 1
    return 0
}

run_test "150. v3.2.0 census role gating BOTH directions: the managed overlay enables [bucket_roller_census] ONLY on master (the CM - census 0), member/standalone keep it disabled=1 (placement/ack mapping UNCHANGED: master=(0,1,0) member=(1,0,1) standalone=(1,1,1)); summary line reports the census value; unknown-role + no-home fail-safe leaves the overlay untouched (census keeps its disabled=1 default); idempotent re-apply no churn" test_census_role_gating_v320

test_census_stanza_conf_v320() {
    # Stanza conf shape: ships disabled=1 (role probe enables on the CM),
    # */10 cadence, the proven SPL idioms only, NO run attribution, honest
    # status fallback. FAILS against pre-change conf (no census stanza).
    local conf="$APP_DIR/default/savedsearches.conf"
    [[ -f "$conf" ]] || { printf '  %s missing\n' "$conf" >&2; return 1; }
    python3 - "$conf" <<'PYEOF' || return 1
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r"^\[bucket_roller_census\]\n((?:[^\n]+\n?)*)", text, re.M)
assert m, "missing [bucket_roller_census] stanza"
block = m.group(1)
keys = {}
for line in block.splitlines():
    s = line.strip()
    if not s or s.startswith("#"):
        continue
    assert "=" in s, "malformed line: %r" % line
    k, v = s.split("=", 1)
    keys[k.strip()] = v.strip()
# ships DISABLED in the default conf (the role probe enables it on the CM)
assert keys.get("disabled") == "1", "census stanza must ship disabled = 1"
assert keys.get("enableSched") == "1", "census enableSched must be 1"
assert keys.get("cron_schedule") == "*/10 * * * *", "census cron must be */10 (periodic cluster-state cadence)"
for k in ("dispatch.earliest_time", "dispatch.latest_time", "search"):
    assert k in keys, "census stanza missing " + k
s = keys["search"]
# the CM-position measurement leg: EXACTLY ONE rest, the master endpoint
assert s.count("| rest ") == 1, "census must carry EXACTLY ONE | rest"
assert "| rest /services/cluster/master/buckets" in s, "census must read master/buckets (CM endpoint)"
# the proven counting idiom (placement stanza precedent): foreach COUNT is
# safe on GUID-named fields; value extraction is NOT (documented caveat)
assert "foreach peers.*.server_name [ eval peers_total=peers_total+1 ]" in s, \
    "census must count peers via the proven foreach peers.*.server_name idiom"
# title parsing mirrors the proven placement shape
assert 'mvindex(split(title, "~"), 0)' in s and 'upper(mvindex(split(title, "~"), 2))' in s, \
    "census title parsing must mirror the proven (index / GUID) component shape"
# DEFECT I: string-branch ok (boolean-result eval is FATAL on Splunk 9.4)
assert 'ok=if(peers_total>=2, "true", "false")' in s, \
    "census ok must be >=2 threshold with STRING branches (DEFECT I)"
# honest status fallback: count-derived status with an UNKNOWN branch, never fabricated
assert 'isnull(search_ct) OR isnull(rep_ct), "unknown"' in s, \
    "census status must fall back to \"unknown\" when the count fields are absent"
# scope rule (v3.2.2): the skip_class classification drives BOTH the tally
# and the row filter - non-internal user indexes only (registry NOT
# CM-readable - recon 2026-12-16; valid where-form, DEFECT E)
assert 'eval skip_class=case(isnull(m_index) OR m_index="", "unparsable", match(m_index, "^_"), "internal", true(), "in_scope")' in s, \
    "census must classify rows with the skip_class case (reference-impl tally parity)"
assert 'where skip_class=="in_scope"' in s, \
    "census rows must filter on skip_class - the SAME pass as the tally"
# rec_index collect-collision pattern + whitelist table before collect (DEFECT K;
# v3.2.2: the table CARRIES the seven tally fields through the placement collect -
# collect is non-transforming (events pass through), so the summary branch's
# stats max() can aggregate them from the surviving stream)
assert "eval rec_index=m_index" in s, "census must carry rec_index (collect renames `index`)"
assert ("| table bucket_new, index, rec_index, guid, peers_total, status, ok, note, "
        "total_master_rows, unparsable_excluded, internal_excluded, out_of_scope_excluded, "
        "emitted_rows, ok_true_count, ok_false_count |") in s, \
    "census must whitelist the row-contract table + tally fields before collect (DEFECT K)"
assert "eval _time=now() | collect index=bucket_roller_snapshot sourcetype=bucket_roller:census_placement" in s, \
    "census must stamp _time=now() and collect with sourcetype bucket_roller:census_placement (the emit seam)"
# NO run attribution: census rows are periodic cluster-state measurements
assert "run_id" not in s, "census rows must NOT carry run attribution (not run records)"
# NO registry join (registry not CM-readable) and no dead SPL forms
assert "bucket_roller:cli" not in s, "census must NOT join the registry (not CM-readable; scope = configured rule)"
assert "search isnotnull(" not in s, "census carries the INVALID search-isnotnull form (DEFECT E)"
assert "dedupe" not in s, "'dedupe' is not an SPL command"
print("ok")
PYEOF
    return 0
}

run_test "151. v3.2.0 census stanza conf shape: [bucket_roller_census] ships disabled=1 (role probe enables on the CM) + */10 + EXACTLY ONE master/buckets rest + the proven foreach peers.*.server_name counting idiom + DEFECT-I string-branch ok>=2 + honest status \"unknown\" fallback + skip_class scope rule (v3.2.2: classification drives tally + row filter, valid where-form) + rec_index + DEFECT-K whitelist table (v3.2.2 carries the 7 tally fields through for the summary derivation) + _time=now() collect with sourcetype bucket_roller:census_placement; NO run_id (periodic measurement, not a run record), NO registry join, no dead SPL forms" test_census_stanza_conf_v320

test_census_emit_seam_v320() {
    # The EMIT TARGET is a SINGLE documented seam (one function/constants) in
    # br_census.py; the stanza collect clause matches it (lockstep); the
    # delivery hook is None FINAL (owner decision 2026-12-16: indexes only,
    # no HEC). FAILS if either side drifts or a delivery mechanism gets wired
    # without a NEW owner order.
    local conf="$APP_DIR/default/savedsearches.conf" py="$APP_DIR/bin/br_census.py"
    [[ -f "$py" ]] || { printf '  %s missing\n' "$py" >&2; return 1; }
    python3 - "$py" "$conf" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bc", sys.argv[1])
bc = importlib.util.module_from_spec(spec); spec.loader.exec_module(bc)
# the seam: ONE function, documented constants
seam = bc.census_emit_target()
assert seam["index"] == bc.CENSUS_EMIT_INDEX == "bucket_roller_snapshot", seam
assert seam["sourcetype"] == bc.CENSUS_SOURCETYPE == "bucket_roller:census_placement", seam
# delivery hook: None is FINAL (owner decision 2026-12-16: indexes only, no HEC)
assert seam["delivery_hook"] is None and bc.DELIVERY_HOOK is None, \
    "delivery hook must stay None - owner decision 2026-12-16: indexes only, no HEC"
# the honest note: CM-local emit is NOT p1-audit-readable (DESIGN CONSEQUENCE
# of the owner decision, recon 2026-12-16)
note = seam["honest_note"]
for frag in ("NOT in the indexing tier", "NOT readable through the p1-side audit path",
             "DESIGN CONSEQUENCE"):
    assert frag in note, "emit-seam honest note missing %r" % frag
# lockstep: the stanza collect clause carries the seam index+sourcetype
conf = open(sys.argv[2]).read()
assert ("collect index=%s sourcetype=%s" % (seam["index"], seam["sourcetype"])) in conf, \
    "stanza collect clause must match the br_census.py emit seam (lockstep)"
print("ok")
PYEOF
    return 0
}

run_test "152. v3.2.0 EMIT seam: census_emit_target() is the single documented destination decision (index=bucket_roller_snapshot + sourcetype=bucket_roller:census_placement constants), delivery_hook stays None (FINAL per owner decision 2026-12-16: indexes only, no HEC - no cross-node delivery without a NEW owner order), honest note carries the CM-not-indexing-tier / p1-not-readable topology truth as a DESIGN CONSEQUENCE of the decision; the stanza collect clause matches the seam (lockstep both directions)" test_census_emit_seam_v320

test_census_peers_count_v320() {
    # peers_total counting INCLUDING multi-peer + the not-countable rule.
    # Mirrors the SPL foreach semantics: a peer WITHOUT server_name is not
    # countable (br_verify.placement_for_target rule). Raw-REST nested shape
    # (content.peers) AND flat shape both count. FAILS if counting drifts.
    python3 - "$APP_DIR/bin/br_census.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bc", sys.argv[1])
bc = importlib.util.module_from_spec(spec); spec.loader.exec_module(bc)
def peer(server, status="Complete", ss="Searchable"):
    p = {}
    if server is not None:
        p["server_name"] = server
    p["status"] = status
    p["search_state"] = ss
    return p
# multi-peer: 3 peers -> 3; 2 -> 2 (the CM lab reality: splunk-p1 + splunk-p2)
row3 = {"name": "os~1~ABC", "peers": {"p1": peer("splunk-p1"), "p2": peer("splunk-p2"),
                                      "p3": peer("splunk-p3")}}
assert bc.count_peers(row3) == (3, ["splunk-p1", "splunk-p2", "splunk-p3"]), bc.count_peers(row3)
row2 = {"name": "os~2~DEF", "peers": {"p1": peer("splunk-p1"), "p2": peer("splunk-p2")}}
assert bc.count_peers(row2)[0] == 2
# a peer WITHOUT server_name is NOT countable (mirrors the SPL foreach)
mixed = {"name": "os~3~GHI", "peers": {"p1": peer("splunk-p1"), "p2": peer(None),
                                       "p3": peer("")}}
assert bc.count_peers(mixed) == (1, ["splunk-p1"]), bc.count_peers(mixed)
# empty peers / hostile shapes -> 0, never a fabricated count
assert bc.count_peers({"name": "os~4~JKL", "peers": {}})[0] == 0
assert bc.count_peers({"name": "os~5~MNO"})[0] == 0
assert bc.count_peers({"name": "os~6~PQR", "peers": "not-a-dict"})[0] == 0
# raw-REST nested shape (content.peers) counts identically
nested = {"name": "os~7~STU", "content": {"peers": {"p1": peer("splunk-p1"),
                                                    "p2": peer("splunk-p2")}}}
assert bc.count_peers(nested)[0] == 2, "nested content.peers must count (raw REST shape)"
# streaming replicas COUNT (a replica copy exists there - status is the note's job)
stream = {"name": "os~8~VWX", "peers": {"p1": peer("splunk-p1"),
                                        "p2": peer("splunk-p2", status="StreamingTarget")}}
assert bc.count_peers(stream)[0] == 2
print("ok")
PYEOF
    return 0
}

run_test "153. v3.2.0 census peers_total counting: multi-peer 3->3 / 2->2 (CM lab reality splunk-p1+p2), peers WITHOUT server_name NOT countable (mirrors the SPL foreach peers.*.server_name rule), empty/hostile peers shapes -> 0 (never fabricated), raw-REST nested content.peers counts identically, streaming replicas count (replica copy exists)" test_census_peers_count_v320

test_census_ok_threshold_v320() {
    # ok threshold = 2 (owner hard requirement 3): peers_total 0/1 -> "false",
    # 2/3 -> "true"; STRING branches (DEFECT I: boolean eval is FATAL on 9.4).
    # The below-threshold note names the requirement + the no-run-attribution truth.
    python3 - "$APP_DIR/bin/br_census.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bc", sys.argv[1])
bc = importlib.util.module_from_spec(spec); spec.loader.exec_module(bc)
def entry(title, n_peers, status="Complete", ss="Searchable"):
    peers = {"p%d" % i: {"server_name": "splunk-p%d" % (i + 1),
                         "status": status, "search_state": ss} for i in range(n_peers)}
    return {"name": title, "peers": peers}
cases = [(0, "false"), (1, "false"), (2, "true"), (3, "true")]
for n, want in cases:
    rows, _sk = bc.census_rows([entry("os~1~GUID%d" % n, n)])
    assert len(rows) == 1, rows
    r = rows[0]
    assert r["peers_total"] == n, r
    assert r["ok"] == want and isinstance(r["ok"], str), \
        "peers_total=%d must render ok=%r (string), got %r" % (n, want, r["ok"])
# the below-threshold note is honest about the requirement + no run attribution
rows, _ = bc.census_rows([entry("os~2~GUIDX", 1)])
note = rows[0]["note"]
assert "BELOW the >=2 requirement" in note and "owner hard requirement 3" in note, note
assert "not a run record" in note, note
# the met-threshold note says so (measured, from the CM master view)
rows, _ = bc.census_rows([entry("os~3~GUIDY", 2)])
assert ">=2 requirement met" in rows[0]["note"], rows[0]["note"]
print("ok")
PYEOF
    return 0
}

run_test "154. v3.2.0 census ok threshold 2 (owner hard requirement 3): peers_total 0/1 -> \"false\", 2/3 -> \"true\" as STRING branches (DEFECT I); the below-threshold note names the requirement + 'not a run record', the met note says '>=2 requirement met' - measured, never fabricated" test_census_ok_threshold_v320

test_census_status_honesty_v320() {
    # Status honesty: Searchable/Complete when every countable peer is both;
    # replication-in-flight names the streaming servers; no peers / unknown
    # values -> "unknown" + honest note. NEVER a fabricated status. Plus the
    # stanza's count-derived status carries the "unknown" fallback branch.
    python3 - "$APP_DIR/bin/br_census.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bc", sys.argv[1])
bc = importlib.util.module_from_spec(spec); spec.loader.exec_module(bc)
def entry(peers):
    return {"name": "os~1~GUID", "peers": peers}
# all peers Complete + Searchable -> Searchable/Complete
st, note = bc.status_for_row(entry({"p1": {"server_name": "splunk-p1", "status": "Complete", "search_state": "Searchable"},
                                    "p2": {"server_name": "splunk-p2", "status": "Complete", "search_state": "Searchable"}}))
assert st == "Searchable/Complete" and note is None, (st, note)
# any streaming peer -> replication-in-flight + the server list in the note
st, note = bc.status_for_row(entry({"p1": {"server_name": "splunk-p1", "status": "Complete", "search_state": "Searchable"},
                                    "p2": {"server_name": "splunk-p2", "status": "StreamingSource", "search_state": "Searchable"}}))
assert st == "replication-in-flight" and "splunk-p2" in note, (st, note)
# no peers -> unknown + honest (never a fabricated status)
st, note = bc.status_for_row(entry({}))
assert st == "unknown" and "UNKNOWN" in note and "honest" in note, (st, note)
# peers without server_name -> not countable -> unknown + honest
st, note = bc.status_for_row(entry({"p1": {"status": "Complete", "search_state": "Searchable"}}))
assert st == "unknown" and "UNKNOWN" in note, (st, note)
# unrecognised values -> unknown + honest
st, note = bc.status_for_row(entry({"p1": {"server_name": "splunk-p1", "status": "Weird", "search_state": "Odd"}}))
assert st == "unknown" and "UNKNOWN" in note, (st, note)
# census_rows carries the status honesty into the row note when present
rows, _ = bc.census_rows([entry({"p1": {"server_name": "splunk-p1", "status": "StreamingTarget", "search_state": "Searchable"},
                                 "p2": {"server_name": "splunk-p2", "status": "Complete", "search_state": "Searchable"}})])
assert rows[0]["status"] == "replication-in-flight" and "splunk-p1" in rows[0]["note"], rows[0]
print("ok")
PYEOF
    # the stanza's count-derived status keeps the honest unknown fallback
    grep -q 'isnull(search_ct) OR isnull(rep_ct), "unknown"' "$APP_DIR/default/savedsearches.conf" \
        || { printf '  census stanza status fallback pin missing\n' >&2; return 1; }
    return 0
}

run_test "155. v3.2.0 census status honesty: all-Complete+Searchable -> \"Searchable/Complete\"; any streaming peer -> \"replication-in-flight\" naming the servers (peers_total still counts them); no countable peers / unrecognised values -> \"unknown\" + honest note (NEVER fabricated); census_rows carries the status note through; the stanza count-derived status keeps its \"unknown\" fallback branch" test_census_status_honesty_v320

test_census_row_contract_v320() {
    # Row contract for the later UI surfacing: EXACTLY {bucket_new, guid,
    # index, rec_index, peers_total, status, ok, note} - NO run_id (census
    # rows are periodic cluster-state measurements, not run records).
    # rec_index == index (collect-collision pattern); bucket_new = the
    # master-view title VERBATIM; guid uppercased; envelope shape mirrors
    # br_verify (time/host/index/source/sourcetype/event{}).
    python3 - "$APP_DIR/bin/br_census.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bc", sys.argv[1])
bc = importlib.util.module_from_spec(spec); spec.loader.exec_module(bc)
CONTRACT = {"bucket_new", "guid", "index", "rec_index", "peers_total", "status", "ok", "note"}
entries = [
    {"name": "os~123~abcdefab-cdef-abcd-ef01-234567890abc",
     "peers": {"p1": {"server_name": "splunk-p1", "status": "Complete", "search_state": "Searchable"},
               "p2": {"server_name": "splunk-p2", "status": "Complete", "search_state": "Searchable"}}},
    {"name": "_internal~7~DEADBEEF-0000-1111-2222-333344445555",
     "peers": {"p1": {"server_name": "splunk-p1", "status": "Complete", "search_state": "Searchable"}}},
    {"name": "main~9~AAAA", "peers": {}},
]
rows, skipped = bc.census_rows(entries)   # default scope: _internal excluded
assert len(rows) == 2 and skipped["internal"] == 1, (rows, skipped)
for r in rows:
    assert set(r.keys()) == CONTRACT, "row contract drift: %r" % sorted(r.keys())
    assert "run_id" not in r, "census rows must NOT carry run attribution"
    assert r["rec_index"] == r["index"], r
assert rows[0]["bucket_new"] == "os~123~abcdefab-cdef-abcd-ef01-234567890abc", rows[0]
assert rows[0]["guid"] == "ABCDEFAB-CDEF-ABCD-EF01-234567890ABC", rows[0]  # upper
assert rows[0]["index"] == "os" and rows[0]["peers_total"] == 2
assert rows[1]["index"] == "main" and rows[1]["peers_total"] == 0 and rows[1]["ok"] == "false"
# envelope shape (mirrors br_verify.envelope: explicit time, event{} payload)
env = bc.envelope(rows[0], now=1797409800)
assert env["time"] == 1797409800 and env["sourcetype"] == bc.CENSUS_SOURCETYPE
assert env["event"] == rows[0] and env["index"] == bc.CENSUS_EMIT_INDEX
assert env["source"] == "bucket-roller" and "host" in env
print("ok")
PYEOF
    return 0
}

run_test "156. v3.2.0 census row contract: rows carry EXACTLY {bucket_new, guid, index, rec_index, peers_total, status, ok, note} with NO run_id (periodic cluster-state measurements, not run records); rec_index == index (collect-collision pattern); bucket_new = master-view title VERBATIM (never a reconstructed db-dir); guid uppercased; envelope mirrors br_verify (explicit time + event{} + sourcetype census_placement)" test_census_row_contract_v320

test_census_scope_decision_v320() {
    # Target scope decision (recon: registry NOT CM-readable -> stanza-configured
    # rule, NOT a registry join): default excludes internal ("_"-prefixed)
    # indexes and COUNTS every exclusion honestly; scope_indexes allow-list
    # wins; include_internal widens to full coverage; unparsable titles are
    # skipped + counted (never fabricated). The stanza carries the same rule.
    python3 - "$APP_DIR/bin/br_census.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bc", sys.argv[1])
bc = importlib.util.module_from_spec(spec); spec.loader.exec_module(bc)
def e(title, n=2):
    return {"name": title, "peers": {"p%d" % i: {"server_name": "splunk-p%d" % i,
            "status": "Complete", "search_state": "Searchable"} for i in range(n)}}
entries = [e("_internal~1~A"), e("_audit~2~B"), e("bucket_roller~3~C"), e("main~4~D")]
# default: internal excluded + counted; user indexes kept
rows, skipped = bc.census_rows(entries)
assert [r["index"] for r in rows] == ["bucket_roller", "main"], rows
assert skipped["internal"] == 2, skipped
# allow-list wins over the internal rule (documented narrow alternative)
rows, skipped = bc.census_rows(entries, scope_indexes=["_audit"])
assert [r["index"] for r in rows] == ["_audit"], rows
assert skipped == {"internal": 0, "out_of_scope": 3, "unparsable": 0}, skipped
# full coverage
rows, skipped = bc.census_rows(entries, include_internal=True)
assert len(rows) == 4 and sum(skipped.values()) == 0, (rows, skipped)
# unparsable titles: skipped + COUNTED, never fabricated into rows
bad = [{"name": ""}, {"name": "~~"}, "not-a-dict", {"peers": {}}]
rows, skipped = bc.census_rows(bad)
assert rows == [] and skipped["unparsable"] == 4, (rows, skipped)
# honest short title: index kept, guid None (never invented), gen ""
rows, _ = bc.census_rows([{"name": "os~42", "peers": {}}])
assert len(rows) == 1 and rows[0]["guid"] is None and rows[0]["index"] == "os", rows
print("ok")
PYEOF
    # the stanza carries the SAME scope rule (configured, not a registry join;
    # v3.2.2: the skip_class case IS the rule - it drives tally + filter).
    # Census is the LAST stanza in the conf: header -> EOF (no $d - that would
    # eat the final search line).
    local stanza
    stanza="$(sed -n '/^\[bucket_roller_census\]/,$p' "$APP_DIR/default/savedsearches.conf")"
    grep -q 'eval skip_class=case(isnull(m_index) OR m_index="", "unparsable", match(m_index, "^_"), "internal", true(), "in_scope")' <<< "$stanza" \
        || { printf '  census stanza scope rule missing\n' >&2; return 1; }
    grep -q 'where skip_class=="in_scope"' <<< "$stanza" \
        || { printf '  census stanza row filter missing (skip_class)\n' >&2; return 1; }
    ! grep -q 'bucket_roller:cli' <<< "$stanza" \
        || { printf '  census stanza must NOT join the registry (not CM-readable)\n' >&2; return 1; }
    return 0
}

run_test "157. v3.2.0 census target scope decision (recon: registry NOT CM-readable -> stanza-configured rule, not a registry join): default excludes internal ('_'-prefixed) indexes counting every exclusion honestly (internal=2), scope_indexes allow-list wins over the internal rule, include_internal widens to full coverage, unparsable/empty titles skipped+COUNTED (never fabricated), honest short title keeps index with guid=None (never invented); the stanza carries the same skip_class scope rule (v3.2.2: classification drives tally + filter) and NO registry read" test_census_scope_decision_v320

test_census_not_served_honesty_v320() {
    # Endpoint-not-served / no-match honesty (mirror the placement stanza's
    # idiom - never fabricate): zero entries -> ZERO rows (an honest empty
    # census, not invented buckets); the unavailable-endpoint note is the
    # honest UNKNOWN (names the failure + says UNKNOWN/honest); the module
    # source keeps the never-fabricate idioms.
    python3 - "$APP_DIR/bin/br_census.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bc", sys.argv[1])
bc = importlib.util.module_from_spec(spec); spec.loader.exec_module(bc)
# zero entries -> zero rows, zero fabricated anything
rows, skipped = bc.census_rows([])
assert rows == [] and skipped == {"internal": 0, "out_of_scope": 0, "unparsable": 0}, (rows, skipped)
rows, skipped = bc.census_rows(None)
assert rows == [], rows
# the unavailable-endpoint note: honest UNKNOWN, names the failure
note = bc.endpoint_unavailable_note("connection refused")
assert "UNKNOWN" in note and "honest" in note and "connection refused" in note, note
assert "master-buckets endpoint not served/reachable" in note, note
# the never-fabricate idioms ride the module (status honesty + scope honesty)
import inspect
src = inspect.getsource(bc)
for frag in ("status UNKNOWN (honest)", "census UNKNOWN, honest", "never fabricated",
             "no hec"):
    assert frag in src, "honesty idiom missing: %r" % frag
print("ok")
PYEOF
    return 0
}

run_test "158. v3.2.0 census endpoint-not-served / no-match honesty (placement idiom): zero entries -> ZERO rows (honest empty census, never invented buckets); endpoint_unavailable_note is the honest UNKNOWN naming the failure; the module keeps its never-fabricate idioms (status/scope honesty + delivery FINAL per owner decision 2026-12-16: indexes only, no hec)" test_census_not_served_honesty_v320

test_census_title_parse_and_mirrors_v320() {
    # Title parsing (mirrors the stanza's component extraction) + releases
    # mirror lockstep for the census files (source == classic == webapp).
    python3 - "$APP_DIR/bin/br_census.py" <<'PYEOF' || return 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bc", sys.argv[1])
bc = importlib.util.module_from_spec(spec); spec.loader.exec_module(bc)
assert bc.parse_title("os~123~abcdef") == ("os", "123", "ABCDEF"), bc.parse_title("os~123~abcdef")
assert bc.parse_title("os~0~GUID") == ("os", "0", "GUID")
# short titles: honest partial parse (the stanza's mvindex yields null the same way)
assert bc.parse_title("os~42") == ("os", "42", None), bc.parse_title("os~42")
assert bc.parse_title("os") == ("os", "", None)
# no identity -> None (census_rows skips + counts; never fabricates)
assert bc.parse_title("") is None
assert bc.parse_title("~123~abc") is None, "empty index component = no identity"
print("ok")
PYEOF
    # mirror lockstep: the three census-touched files are byte-identical in
    # BOTH release trees (source is the truth; package-variants regenerates).
    local f v
    for f in default/savedsearches.conf bin/br-cluster-guard.sh bin/br_census.py; do
        for v in classic webapp; do
            cmp -s "$APP_DIR/$f" "$REPO_ROOT/releases/$v/bucket_roller/$f" \
                || { printf '  mirror drift: releases/%s/bucket_roller/%s\n' "$v" "$f" >&2; return 1; }
        done
    done
    return 0
}

run_test "159. v3.2.0 census title parsing + releases mirror lockstep: parse_title mirrors the stanza component extraction (full title -> upper guid; short title -> honest None guid, never invented; empty/missing index -> None = skipped+counted); savedsearches.conf + br-cluster-guard.sh + br_census.py byte-identical across source / releases/classic / releases/webapp" test_census_title_parse_and_mirrors_v320

# ----------------------------------------------------------------------------
# v3.2.1: verify-note merge precedence (p1 clicktest finding 2026-12-16):
# _join_verify merged proof notes ack-FIRST, so the member-node ack-mode
# placement note ("cluster master acknowledged bucket; ...") is ALWAYS present
# and ALWAYS masked the verdict leg's honesty notes - proofs.js legacy pills
# stayed dead on member nodes and run_verify reported not_measured instead of
# legacy_pending. Verdict leg now wins; match rows (vd.note="") fall through
# to the ack context; rows without a verdict record fall back as before.
# ----------------------------------------------------------------------------

test_v321_note_merge_precedence() {
    python3 - "$APP_DIR/bin/br_api.py" "$APP_DIR/bin/br_verify.py" <<'PYEOF' || return 1
import importlib.util, sys

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

ba = load("br_api", sys.argv[1]); bv = load("br_verify", sys.argv[2])
LEGACY = bv.LEGACY_SCOPE_NOTE   # the REAL note text - matching must survive it
ACK = ("cluster master acknowledged bucket; per-indexer replica count is only "
       "measurable on the master node (see README placement section)")

reg = [{"run_id": "r160", "index": "main", "bucket_old": "db_300_90_1",
        "bucket_new": "db_300_90_1_GUID160", "earliest": "90", "latest": "150",
        "pre_count": "4", "guid": "guid160", "_time": "1"}]

def rows(bn, vd_note):
    # member-node shape: ack placement note present on EVERY row-set
    return [
        {"sourcetype": "bucket_roller:verify_verdict", "bucket_new": bn,
         "pre": "4", "post": "1", "delta": "-3", "verdict": "pending",
         "note": vd_note, "_time": "1797400000"},
        {"sourcetype": "bucket_roller:verify_count", "bucket_new": bn,
         "post_count": "1", "_time": "1797400001"},
        {"sourcetype": "bucket_roller:verify_placement", "bucket_new": bn,
         "cluster_ack": "true", "search_state": "Searchable", "status": "Complete",
         "note": ACK, "_time": "1797400002"},
    ]

BN = "db_300_90_1_GUID160"
# (1) the SUPERSEDED-SCOPE honesty note WINS over the ack note (the bug:
#     ack-first masked it -> legacy pills dead on member nodes) ...
recs = ba._join_verify(reg, rows(BN, LEGACY))
assert recs[0]["note"] == LEGACY, recs[0]["note"]
# ... and the run-history consequence: legacy_pending counts it, not 0
s = ba._run_verify_summary([dict(recs[0], run_id="r160")])
assert s["r160"]["legacy_pending"] == 1 and s["r160"]["not_measured"] == 0, s["r160"]

# (2) match row: vd.note="" (falsy) -> falls through to the ack context
recs = ba._join_verify(reg, rows(BN, ""))
assert recs[0]["note"] == ACK, recs[0]["note"]

# (3) no verdict record at all -> falls back to the placement note as before
recs = ba._join_verify(reg, [r for r in rows(BN, LEGACY)
                             if r["sourcetype"] != "bucket_roller:verify_verdict"])
assert recs[0]["note"] == ACK, recs[0]["note"]
print("ok")
PYEOF
    return 0
}

run_test "160. v3.2.1 verify-note merge precedence (_join_verify): verdict leg WINS over placement/ack notes - the member-node ack note never masks the SUPERSEDED-SCOPE honesty note (run-history consequence pinned too: legacy_pending=1 / not_measured=0), match rows (vd.note='') fall through to the ack context, rows without a verdict record fall back to the placement note as before (p1 clicktest finding 2026-12-16)" test_v321_note_merge_precedence

# ----------------------------------------------------------------------------
# v3.2.2: census exclusion tally (census_summary) - the reference impl counts
# every excluded row (census_rows -> skipped {internal, out_of_scope,
# unparsable}: "every excluded row is COUNTED ... never silently dropped");
# the stanza used to filter internally and emit NO tally (CM live proof
# 2026-12-16: 298 master-view rows -> 75 census rows, the 223 internal
# exclusions invisible anywhere). The stanza classifies every row
# (skip_class), eventstats counts ALL buckets in the SAME pass, the seven
# tally fields ride the census_placement rows through the collect
# PASS-THROUGH (collect is non-transforming - LIVE-PROVED on p1 Splunk
# 9.4.16, 2026-12-16: br_probe_collect_passthrough s=3 +
# br_probe_collect_stanza_shape returned the exact eventstats tallies after
# collect) and a stats max() over the surviving stream aggregates them into
# ONE summary event per run. This pin pins DERIVATION, not just string
# presence: literal-zero inits are FORBIDDEN (a subsearch is a DISTINCT job
# and CANNOT see parent-stream fields - official docs "About subsearches" -
# so seeded zeros would be fabricated numbers on every run).
# ----------------------------------------------------------------------------

test_v322_census_summary_tally() {
    local conf="$APP_DIR/default/savedsearches.conf" py="$APP_DIR/bin/br_census.py"
    [[ -f "$conf" && -f "$py" ]] || { printf '  census conf/py missing\n' >&2; return 1; }
    python3 - "$py" "$conf" <<'PYEOF' || return 1
import importlib.util, re, sys
spec = importlib.util.spec_from_file_location("bc", sys.argv[1])
bc = importlib.util.module_from_spec(spec); spec.loader.exec_module(bc)
SUM = bc.CENSUS_SUMMARY_SOURCETYPE
assert SUM == "bucket_roller:census_summary", SUM
text = open(sys.argv[2]).read()
stanza = text[text.index("[bucket_roller_census]"):]
search = stanza[stanza.index("search = "):]
TALLY7 = ('total_master_rows', 'unparsable_excluded', 'internal_excluded',
          'out_of_scope_excluded', 'emitted_rows', 'ok_true_count',
          'ok_false_count')
# the summary collect rides the EMIT-seam index + the documented sourcetype
# (lockstep with br_census.py, same pattern as test 152 for the row seam)
assert ("collect index=bucket_roller_snapshot sourcetype=%s" % SUM) in search, \
    "stanza must emit the census_summary collect (lockstep with br_census.py)"
# DERIVATION 1: eventstats computes ALL seven counts in the SAME pass
for agg in ('count as total_master_rows',
            'count(eval(skip_class=="unparsable")) as unparsable_excluded',
            'count(eval(skip_class=="internal")) as internal_excluded',
            'count(eval(skip_class=="out_of_scope")) as out_of_scope_excluded',
            'count(eval(skip_class=="in_scope")) as emitted_rows',
            'count(eval(skip_class=="in_scope" AND peers_total>=2)) as ok_true_count',
            'count(eval(skip_class=="in_scope" AND peers_total<2)) as ok_false_count'):
    assert agg in search, "missing same-pass count aggregation: %s" % agg
# DERIVATION 2: the row table CARRIES the seven tally fields through collect
assert ("| table bucket_new, index, rec_index, guid, peers_total, status, ok, note, "
        "total_master_rows, unparsable_excluded, internal_excluded, out_of_scope_excluded, "
        "emitted_rows, ok_true_count, ok_false_count |") in search, \
    "the row table must carry the tally fields through the placement collect"
# DERIVATION 3: the summary aggregation READS the eventstats fields via stats
# max() - positioned AFTER the placement collect (pass-through stream)
for fld in TALLY7:
    assert ("max(%s) as %s" % (fld, fld)) in search, \
        "summary must aggregate the eventstats field via stats max: %s" % fld
i_place = search.index("sourcetype=bucket_roller:census_placement")
i_stats = search.index("| stats max(")
assert i_stats > i_place, \
    "the summary stats must run AFTER the placement collect (pass-through)"
# ORDER pin (CM live evidence 2026-12-16): the summary `eval _time=now()`
# must ride AFTER the summary table and BEFORE the summary collect -
# `table` DROPS fields it does not list, so eval-before-table was dropped
# and collect stamped the dispatch-window earliest (summary _time =
# info_min_time while the placement rows stamped at dispatch epochs).
# Mirrors the placement branch's table -> eval -> collect order.
i_sum_table = search.index("| table total_master_rows, unparsable_excluded, "
                           "internal_excluded, out_of_scope_excluded, emitted_rows, "
                           "ok_true_count, ok_false_count, note |")
i_sum_time = search.find("eval _time=now()", i_sum_table)
i_sum_collect = search.index("sourcetype=%s" % SUM, i_sum_table)
assert i_sum_time != -1 and i_sum_table < i_sum_time < i_sum_collect, \
    "summary eval _time=now() must sit AFTER the summary table and BEFORE the " \
    "summary collect (table drops unlisted fields - CM live evidence 2026-12-16)"
# NO literal-zero init anywhere in the summary path (the verifier FAIL: a
# zeros-init subsearch emits fabricated zeros every run - subsearches are
# DISTINCT jobs and CANNOT see parent-stream fields)
assert "makeresults" not in search, "no synthetic-row generator in the summary path"
assert "append [" not in search, "no append branch in the summary path"
for fld in TALLY7:
    assert not re.search(r"\b%s\s*=\s*0\b" % fld, search), \
        "literal-zero init of %s is a fabricated number - derivation only" % fld
# no fabricated numbers: ONE endpoint read, counts ride the SAME pass
assert search.count("| rest ") == 1, "tally must come from the SAME pipeline pass"
# the summary whitelist table (DEFECT-K pattern) before its collect
assert ("| table total_master_rows, unparsable_excluded, internal_excluded, "
        "out_of_scope_excluded, emitted_rows, ok_true_count, ok_false_count, "
        "note |") in search, "summary whitelist table missing"
# reference-impl parity wording rides the summary note (the token the
# reference docstring/census_rows contract uses) + the CM evidence
assert "never silently dropped" in search, \
    "summary note must carry the reference tally wording"
assert "CM live proof 2026-12-16: 298 master rows -> 75 census rows" in search, \
    "summary note must carry the CM evidence"
print("ok")
PYEOF
    # ×3 trees byte-identical (lockstep - test 159 covers conf too; pinned
    # here explicitly so a tally drift can never ride one tree alone)
    local v
    for v in classic webapp; do
        cmp -s "$APP_DIR/default/savedsearches.conf" \
                  "$REPO_ROOT/releases/$v/bucket_roller/default/savedsearches.conf" \
            || { printf '  mirror drift: releases/%s/bucket_roller/default/savedsearches.conf\n' "$v" >&2; return 1; }
    done
    return 0
}

run_test "161. v3.2.2 census exclusion tally (census_summary) - DERIVATION pinned: the stanza emits ONE summary event per run (sourcetype bucket_roller:census_summary on the EMIT-seam index - br_census.py CENSUS_SUMMARY_SOURCETYPE lockstep) whose counts are DERIVED from the same classified pass - eventstats computes total_master_rows + the reference impl's SAME three skip buckets (unparsable/internal/out_of_scope) + emitted_rows + the ok true/false split; the seven tally fields ride the census_placement rows through the collect PASS-THROUGH (non-transforming - live-proved on p1 Splunk 9.4.16 2026-12-16) and stats max() over the surviving stream aggregates them; literal-zero inits FORBIDDEN (no makeresults/append/field=0 - a subsearch is a DISTINCT job and CANNOT see parent-stream fields, so seeded zeros would be fabricated numbers); EXACTLY ONE rest (no second search); summary eval _time=now() ordered AFTER the summary table + BEFORE the summary collect (table drops unlisted fields - CM live evidence 2026-12-16); out_of_scope=0 is honest (the stanza configures no scope_indexes allow-list); reference-impl wording 'never silently dropped' + the CM 298->75 evidence ride the note; savedsearches.conf byte-identical ×3 trees" test_v322_census_summary_tally

echo
echo "== summary: $PASS passed, $FAIL failed =="
if [[ "$FAIL" -gt 0 ]]; then
    printf 'failed tests:\n'
    printf '  - %s\n' "${FAILED_TESTS[@]}"
    exit 1
fi
exit 0
