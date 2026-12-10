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

# shellcheck disable=SC2317,SC2034,SC1091,SC2016

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO_ROOT/bin/bucket-roller"
APP_DIR="$REPO_ROOT/splunk-app"

FIXTURE_GUID="A1B2C3D4-E5F6-7A8B-9C0D-EF1234567890"
TMPDIR_TEST="$(mktemp -d "${TMPDIR:-/tmp}/bucket-roller-tests.XXXXXX")"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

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
# shellcheck source=bin/bucket-roller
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
        "$REPO_ROOT/bin/bucket-roller-enqueue"
        "$REPO_ROOT/bin/bucket-roller-worker"
        "$APP_DIR/bin/bucket_roller_queue"
        "$APP_DIR/bin/setup_hec.sh"
        "$REPO_ROOT/tests/run-tests.sh"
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
# Test 8: XML well-formedness of all splunk-app XML files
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
    out="$("$REPO_ROOT/bin/bucket-roller-enqueue" \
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
        if "$REPO_ROOT/bin/bucket-roller-enqueue" --index "$bad" --state-dir "$state" >/dev/null 2>&1; then
            printf '  enqueue ACCEPTED bad index name: %s\n' "$bad" >&2
            return 1
        fi
    done
    # nothing may have been written
    local n
    n="$(find "$state/queue" -name '*.json' | wc -l)"
    assert_eq "$n" "0" "no job file written for rejected names" || return 1
    # a valid name in the same state dir still works
    "$REPO_ROOT/bin/bucket-roller-enqueue" --index main --state-dir "$state" >/dev/null || return 1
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

    job_id="$("$REPO_ROOT/bin/bucket-roller-enqueue" \
        --index main --dry-run --requested-via app \
        --state-dir "$state" --log-file "$TMPDIR_TEST/worker-job.log")" || return 1
    [[ -n "$job_id" ]] || return 1

    "$REPO_ROOT/bin/bucket-roller-worker" --once \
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

    # worker log exists
    [[ -s "$state/worker.log" ]] || { printf '  worker.log missing\n' >&2; return 1; }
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

    "$REPO_ROOT/bin/bucket-roller-worker" --once \
        --state-dir "$state" \
        --lock-file "$TMPDIR_TEST/worker-tamper.lock" \
        --cli-bin "$CLI" \
        --splunk-home "$FIXTURE" >/dev/null 2>&1 || {
            printf '  worker exited nonzero on tampered jobs\n' >&2; return 1; }

    for i in tampered-system tampered-underscore tampered-empty; do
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
    for f in "$REPO_ROOT/bin/bucket-roller-enqueue" \
             "$REPO_ROOT/bin/bucket-roller-worker" \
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
    python3 - "$APP_DIR/default/commands.conf" "$APP_DIR/default/searchbnf.conf" <<'PYEOF'
import sys
for path in sys.argv[1:]:
    sections = []
    current = None
    with open(path) as f:
        for line in f:
            s = line.strip()
            if not s or s.startswith('#') or s.startswith(';'):
                continue
            if s.startswith('[') and s.endswith(']'):
                current = s[1:-1]
                sections.append(current)
                continue
            if current is None or '=' not in s:
                raise SystemExit('malformed line in %s: %s' % (path, line))
    if 'bucket_roller_queue' not in sections:
        raise SystemExit('missing [bucket_roller_queue] stanza in ' + path)
print('ok')
PYEOF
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
run_test "8. XML well-formedness (splunk-app)"                 test_xml_wellformed
run_test "9. enqueue valid job JSON (round-trip, allowlist ok)" test_enqueue_valid_job
run_test "10. enqueue rejects system/_-prefixed/bad names"     test_enqueue_rejects_bad_names
run_test "11. worker --once dry-run job end-to-end (splunk user)" test_worker_dry_run_e2e
run_test "12. worker re-validates job indexes (allowlist)"     test_worker_revalidates_indexes
run_test "13. chown skipped in splunk mode (stray dirs WARN)"  test_chown_skipped_in_splunk_mode
run_test "14. EXIT trap restarts Splunk after failed run"      test_exit_trap_restarts_splunk
run_test "15. brand assets present + executable bits"          test_brand_assets
run_test "16. commands.conf/searchbnf.conf well-formed"        test_conf_wellformed

echo
echo "== summary: $PASS passed, $FAIL failed =="
if [[ "$FAIL" -gt 0 ]]; then
    printf 'failed tests:\n'
    printf '  - %s\n' "${FAILED_TESTS[@]}"
    exit 1
fi
exit 0
