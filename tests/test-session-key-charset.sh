#!/usr/bin/env bash
# test-session-key-charset.sh - STANDALONE fixture harness for the v3.0.6
# session-key charset relaxation (bin/bucket-roller, -enqueue, -worker).
#
# v3.0.5 bug: the alphanumeric-only guard REFUSED legitimate operator keys
# (real Splunk session keys carry ^ * + / = and other base64-ish characters) -
# REAL forced runs died with "ERROR: --session-key contains unsupported
# characters" before any work. v3.0.6: reject ONLY whitespace / control
# characters; safety comes from the handoff discipline (0600 session-key-file /
# quoted env, never argv-interpolated, never shell-eval'd), NOT from the charset.
#
# Hermetic: NO Splunk, NO network. Proves:
#   T1  enqueue -> job JSON -> worker --once -> CLI env -> keyed roll chain:
#       a REALISTIC non-alphanumeric key round-trips BYTE-IDENTICAL (the
#       auth-enforcing curl stub captures the Authorization value) and the
#       roll authenticates (HTTP 200 via "operator session key" path).
#   T2  CLI direct: --auth and BUCKET_ROLLER_AUTH accept the realistic key.
#   T3  Injection safety: keys carrying $(...) / backtick payloads are treated
#       as OPAQUE strings - never executed (marker files never appear), the
#       literal value rides the Authorization header.
#   T4  Rejections: whitespace / control-char keys refused (rc 2) by BOTH
#       enqueue and CLI; empty key = "no key" (unchanged v3.0.4 semantics).
#   T5  Worker blanking: a hand-edited job with an unsafe key blanks it
#       (run degrades to the honest auth-wall error; the key never reaches curl).
#
# Run directly:            bash tests/test-session-key-charset.sh  (exit 0 = all pass)
# Integration:             add to tests/run-tests.sh when its owner sees fit.
# Style parity with run-tests.sh / test-eventcount.sh: pass/fail counters.

# shellcheck disable=SC2317
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO_ROOT/bucket_roller/bin/bucket-roller"
ENQUEUE="$REPO_ROOT/bucket_roller/bin/bucket-roller-enqueue"
WORKER="$REPO_ROOT/bucket_roller/bin/bucket-roller-worker"

TMPDIR_TEST="$(mktemp -d "${TMPDIR:-/tmp}/br-sk-charset-tests.XXXXXX")"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

PASS=0
FAIL=0
FAILED_TESTS=()
pass() { PASS=$((PASS+1)); printf 'PASS: %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf 'FAIL: %s\n' "$1" >&2; }
run_test() { # NAME FUNC
    local name="$1" fn="$2"
    if ( "$fn" ); then pass "$name"; else fail "$name"; fi
}

# A REALISTIC non-alphanumeric Splunk-style session key (base64-ish charset:
# letters, digits, + / = ^ * and a dot - the exact class the old guard refused).
REAL_KEY='vK9^mZ2*qL+x/pH7==nT4bW8yQ1sD0fA6gJ3uE5rI9oP.zQ'
GUID="C16FD67A-5DF5-45BB-AF59-F81518BFBBC3"

# ----------------------------------------------------------------------------
# fixture: fake SPLUNK_HOME + auth-enforcing curl stub + splunk CLI stub
# ----------------------------------------------------------------------------
setup_fixture() { # $1 = fixture root -> echoes nothing; exports FX etc.
    local root="$1"
    FX="$root/splunk-home"
    mkdir -p "$FX/etc" "$FX/bin" "$FX/var/lib/splunk/main/db"
    printf '# fixture\nguid = %s\n' "$GUID" > "$FX/etc/instance.cfg"
    mkdir -p "$FX/var/lib/splunk/main/db/db_1600000000_1599999600_1"

    # stub splunk: service commands ok; oneshot accepted (logged); no bundled
    # python; _internal refused (so the roll chain MUST use keyed REST).
    cat > "$FX/bin/splunk" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "add" && "$2" == "oneshot" ]]; then
    f="$3"; [[ -f "$f" ]] && cat "$f" >> "${ONESHOT_LOG:-/dev/null}"
fi
case "$1" in
    cmd) exit 1 ;;
    _internal) exit 1 ;;
esac
exit 0
EOF
    chmod +x "$FX/bin/splunk"

    # auth-enforcing curl stub: EVERY endpoint demands Authorization.
    # - keyed   -> 200, the Authorization VALUE is captured (round-trip proof)
    # - unkeyed -> 401 (the v3.0.4 enterprise wall)
    mkdir -p "$root/bin"
    cat > "$root/bin/curl" <<'EOF'
#!/usr/bin/env bash
url=""; authval=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --config) shift; cfg="$(cat)"
                  if [[ "$cfg" == *"Authorization: Splunk "* ]]; then
                      authval="${cfg#*Authorization: Splunk }"
                      # curl --config quoted-string semantics: strip the closing
                      # quote + undo hec_cfg_escape (\\" -> ", \\\\ -> \\) so the
                      # captured value is BYTE-IDENTICAL to the caller's key
                      authval="${authval%\"}"
                      authval="${authval//\\\"/\"}"
                      authval="${authval//\\\\/\\}"
                  fi ;;
        -H) shift; h="${1:-}"
            [[ "$h" == "Authorization: Splunk "* ]] && authval="${h#Authorization: Splunk }" ;;
        -d|-o|-m|-w) shift ;;
        http*) url="$1" ;;
    esac
    shift
done
[[ -n "$authval" ]] && printf '%s\n' "$authval" >> "${AUTH_LOG:-/dev/null}"
if [[ -n "$authval" ]]; then printf '200'; else printf '401'; fi
EOF
    chmod +x "$root/bin/curl"
    export AUTH_LOG="$root/auth-header.log"; : > "$AUTH_LOG"
    export ONESHOT_LOG="$root/oneshot-events.log"; : > "$ONESHOT_LOG"
    export PATH="$root/bin:$PATH"
}

run_cli_real() { # LOGFILE KEY_ENV_VALUE_OR_EMPTY -> rc
    local logf="$1" key="$2" rc=0
    if [[ -n "$key" ]]; then
        BUCKET_ROLLER_AUTH="$key" "$CLI" --yes --force --index main \
            --splunk-home "$FX" --splunk-user "$(id -un)" --splunk-group "$(id -gn)" \
            --roll-wait 1 --log-file "$logf" --lock-file "$logf.lock" >/dev/null 2>&1 || rc=$?
    else
        "$CLI" --yes --force --index main \
            --splunk-home "$FX" --splunk-user "$(id -un)" --splunk-group "$(id -gn)" \
            --roll-wait 1 --log-file "$logf" --lock-file "$logf.lock" >/dev/null 2>&1 || rc=$?
    fi
    return "$rc"
}

reset_buckets() { # legacy bucket back (T-runs rename it)
    rm -rf "$FX/var/lib/splunk/main/db/db_1600000000_1599999600_1"
    mkdir -p "$FX/var/lib/splunk/main/db/db_1600000000_1599999600_1"
    rm -rf "$FX/var/lib/bucket_roller/spool"
}

# ----------------------------------------------------------------------------
run_test_t1() {
    local W="$TMPDIR_TEST/t1" state job_id logf
    mkdir -p "$W"; setup_fixture "$W"
    state="$W/state"; mkdir -p "$state"/{queue,inprogress,done,failed}
    logf="$W/worker-job.log"; : > "$logf"

    job_id="$("$ENQUEUE" --index main --force --requested-via app \
        --session-key "$REAL_KEY" \
        --state-dir "$state" --log-file "$logf" 2>"$W/enqueue.err")" || {
        printf '  enqueue refused the realistic key:\n%s\n' "$(cat "$W/enqueue.err")" >&2
        return 1; }
    [[ -n "$job_id" ]] || { printf '  enqueue produced no job_id\n' >&2; return 1; }

    # the worker does not forward --splunk-user; the CLI reads the service
    # identity from env (the standard deployment runs as the splunk user).
    BUCKET_ROLLER_HOME="$W/toolhome" \
        BUCKET_ROLLER_SPLUNK_USER="$(id -un)" \
        BUCKET_ROLLER_SPLUNK_GROUP="$(id -gn)" \
        "$WORKER" --once --quiet-secs 0 \
        --state-dir "$state" \
        --lock-file "$W/worker.lock" \
        --cli-bin "$CLI" \
        --splunk-home "$FX" >/dev/null 2>&1 || {
        printf '  worker --once exited nonzero\n' >&2; return 1; }

    [[ -f "$state/done/${job_id}.json" ]] || { printf '  job not in done/\n' >&2; return 1; }
    grep -q 'operator session key): HTTP 200' "$logf" \
        || { printf '  keyed roll did NOT authenticate:\n%s\n' "$(tail -5 "$logf")" >&2; return 1; }
    # BYTE-IDENTICAL round trip: enqueue -> JSON -> worker json_field -> env -> CLI
    grep -Fxq "$REAL_KEY" "$AUTH_LOG" \
        || { printf '  key did not round-trip byte-identical (got: %s)\n' "$(sort -u "$AUTH_LOG" | head -3)" >&2; return 1; }
    # the key never appears in the worker's own log lines (env-only handoff)
    ! grep -Fq "$REAL_KEY" "$W/toolhome/log/worker.log" 2>/dev/null \
        || { printf '  session key leaked into worker.log\n' >&2; return 1; }
    return 0
}

run_test_t2() {
    local W="$TMPDIR_TEST/t2" logf rc
    mkdir -p "$W"; setup_fixture "$W"; reset_buckets
    # --auth flag form (via env BUCKET_ROLLER_AUTH the CLI takes either path;
    # exercise the flag directly too):
    rc=0
    BUCKET_ROLLER_AUTH="$REAL_KEY" "$CLI" --yes --force --index main \
        --splunk-home "$FX" --splunk-user "$(id -un)" --splunk-group "$(id -gn)" \
        --roll-wait 1 --log-file "$W/direct.log" --lock-file "$W/direct.lock" \
        >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 0 ]] || { printf '  CLI refused the realistic key (rc=%d)\n' "$rc" >&2; return 1; }
    grep -q 'operator session key): HTTP 200' "$W/direct.log" || return 1
    grep -Fxq "$REAL_KEY" "$AUTH_LOG" || return 1
    # --auth flag variant
    reset_buckets; : > "$AUTH_LOG"
    rc=0
    "$CLI" --yes --force --index main --auth "$REAL_KEY" \
        --splunk-home "$FX" --splunk-user "$(id -un)" --splunk-group "$(id -gn)" \
        --roll-wait 1 --log-file "$W/flag.log" --lock-file "$W/flag.lock" \
        >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 0 ]] || { printf '  CLI --auth refused the realistic key (rc=%d)\n' "$rc" >&2; return 1; }
    grep -Fxq "$REAL_KEY" "$AUTH_LOG" || return 1
    return 0
}

run_test_t3() {
    local W="$TMPDIR_TEST/t3" logf marker_a marker_b key_a key_b rc
    mkdir -p "$W"; setup_fixture "$W"; reset_buckets
    marker_a="$TMPDIR_TEST/sk-pwned-A"; marker_b="$TMPDIR_TEST/sk-pwned-B"
    # command-substitution + backtick payloads, NO whitespace (so the charset
    # guard accepts them - they must be treated as OPAQUE, never executed).
    key_a="INJ\$(id>${marker_a})"
    key_b='INJ`id>'"$marker_b"'`'
    rc=0
    run_cli_real "$W/inj.log" "$key_a" || rc=$?
    [[ $rc -eq 0 ]] || { printf '  injection-key run failed (rc=%d)\n' "$rc" >&2; return 1; }
    reset_buckets
    rc=0
    run_cli_real "$W/inj2.log" "$key_b" || rc=$?
    [[ $rc -eq 0 ]] || { printf '  backtick-key run failed (rc=%d)\n' "$rc" >&2; return 1; }
    [[ ! -e "$marker_a" && ! -e "$marker_b" ]] \
        || { printf '  INJECTION EXECUTED (marker file appeared)\n' >&2; return 1; }
    # the literal value rode the Authorization header (quoted, never evaluated)
    grep -Fxq "$key_a" "$AUTH_LOG" || { printf '  key_a not delivered literally\n' >&2; return 1; }
    return 0
}

run_test_t4() {
    local W="$TMPDIR_TEST/t4" state rc out
    mkdir -p "$W"; setup_fixture "$W"
    state="$W/state"; mkdir -p "$state"/{queue,inprogress,done,failed}
    # whitespace key -> refused by enqueue (rc 2) AND by the CLI (rc 2)
    rc=0; "$ENQUEUE" --index main --force --session-key 'Bad Key' \
        --state-dir "$state" --log-file "$W/e.log" >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || { printf '  enqueue accepted whitespace key (rc=%d)\n' "$rc" >&2; return 1; }
    rc=0; out="$("$CLI" --yes --force --index main --auth 'Bad Key' \
        --splunk-home "$FX" --splunk-user "$(id -un)" --splunk-group "$(id -gn)" \
        --roll-wait 1 --log-file "$W/c.log" --lock-file "$W/c.lock" 2>&1)" || rc=$?
    [[ $rc -eq 2 ]] || { printf '  CLI accepted whitespace key (rc=%d)\n' "$rc" >&2; return 1; }
    printf '%s' "$out" | grep -q 'unsupported characters' || return 1
    # control-char key -> refused by both
    rc=0; "$ENQUEUE" --index main --force --session-key $'Bad\x01Key' \
        --state-dir "$state" --log-file "$W/e2.log" >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || { printf '  enqueue accepted control-char key (rc=%d)\n' "$rc" >&2; return 1; }
    rc=0; "$CLI" --yes --force --index main --auth $'Bad\x7fKey' \
        --splunk-home "$FX" --splunk-user "$(id -un)" --splunk-group "$(id -gn)" \
        --roll-wait 1 --log-file "$W/c2.log" --lock-file "$W/c2.lock" \
        >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || { printf '  CLI accepted control-char key (rc=%d)\n' "$rc" >&2; return 1; }
    # empty key = "no key" (unchanged v3.0.4 semantics: absent, not an error)
    rc=0; "$ENQUEUE" --index main --force --dry-run --session-key '' \
        --state-dir "$state" --log-file "$W/e3.log" >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 0 ]] || { printf '  enqueue refused empty key (must mean "no key", rc=%d)\n' "$rc" >&2; return 1; }
    # the key VALUE is never echoed in rejection errors
    rc=0; out="$("$CLI" --yes --force --index main --auth 'SuperSecret Key' \
        --splunk-home "$FX" --splunk-user "$(id -un)" --splunk-group "$(id -gn)" \
        --roll-wait 1 --log-file "$W/c3.log" --lock-file "$W/c3.lock" 2>&1)" || rc=$?
    printf '%s' "$out" | grep -q 'SuperSecret' && return 1
    return 0
}

run_test_t5() {
    local W="$TMPDIR_TEST/t5" state job_file logf
    mkdir -p "$W"; setup_fixture "$W"; reset_buckets
    state="$W/state"; mkdir -p "$state"/{queue,inprogress,done,failed}
    logf="$W/handcrafted.log"; : > "$logf"
    # hand-edited job file with an UNSAFE (whitespace) key: the worker must
    # blank it (never-trust-the-queue) - the key never reaches curl.
    job_file="$state/queue/sk5.json"
    printf '{"job_id":"sk5","created_at":%d,"created_by":"hacker","requested_via":"cli","indexes":["main"],"options":{"dry_run":false,"roll_wait":1,"test_mode":false,"force":true,"test_buckets":0,"test_events":0,"hec_url":"","hec_token":"","session_key":"Bad Key","hec_index":"bucket_roller","log_file":"%s","splunk_home":"%s"},"status":"queued"}\n' \
        "$(date +%s)" "$logf" "$FX" > "$job_file"
    BUCKET_ROLLER_HOME="$W/toolhome" \
        BUCKET_ROLLER_SPLUNK_USER="$(id -un)" \
        BUCKET_ROLLER_SPLUNK_GROUP="$(id -gn)" \
        "$WORKER" --once --quiet-secs 0 \
        --state-dir "$state" \
        --lock-file "$W/worker.lock" \
        --cli-bin "$CLI" \
        --splunk-home "$FX" >/dev/null 2>&1
    # run degrades honestly (no key -> unauth roll 401 -> _internal refused):
    # job lands failed, and the unsafe key NEVER appears in any captured header.
    [[ -f "$state/failed/sk5.json" ]] || { printf '  unsafe-key job not filed failed\n' >&2; return 1; }
    ! grep -Fq 'Bad Key' "$AUTH_LOG" 2>/dev/null \
        || { printf '  blanked key still reached curl\n' >&2; return 1; }
    return 0
}

run_test "T1. realistic non-alphanumeric key: enqueue->worker->CLI->keyed roll round-trips byte-identical" run_test_t1
run_test "T2. CLI --auth / BUCKET_ROLLER_AUTH accept the realistic key charset" run_test_t2
run_test "T3. injection safety: \$(...) / backtick payloads never executed, delivered literally" run_test_t3
run_test "T4. rejections: whitespace/control refused (rc 2, value never echoed); empty = no key" run_test_t4
run_test "T5. worker blanks hand-edited unsafe keys (never-trust-the-queue intact)" run_test_t5

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]] || { printf 'failed: %s\n' "${FAILED_TESTS[*]}" >&2; exit 1; }
exit 0
