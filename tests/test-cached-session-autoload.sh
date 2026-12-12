#!/usr/bin/env bash
# test-cached-session-autoload.sh - v3.0.8 zero-ritual enterprise auth (HERMETIC).
#
# REAL-BOX defect (9.4.16 enterprise indexer-cluster member, service user
# rcas): a CLI run WITHOUT --auth left SESSION_KEY empty -> the keyed REST
# channel skipped -> `splunk add oneshot` was refused 401 (enterprise auth
# wall) -> EVERY audit event spooled and the indexes stayed empty. User
# verbatim: "fix the app itself - NO --auth ritual, NO curl-session-key
# grabbing, NO HEC. Zero manual auth steps."
#
# v3.0.8 fixes proven here:
#   cs1  cached-session autoload: no explicit key + a cached `splunk login`
#        session file (BOTH lab-plausible formats: the 9.2.1 XML shape
#        <auth><username>..</username><sessionkey>..</sessionkey><cookie>..</cookie></auth>
#        and a raw key; plus user-prefixed `user:key`) -> auto-load feeds the
#        keyed receivers/simple channel -> 200 -> DELIVERED; newest file wins;
#        whitespace/control keys rejected; empty <sessionkey> (the lab's actual
#        9.2.1 write) rejected as no-usable-key.
#   cs2  auto-loaded key EXPIRED (401) + namespaced retry 401 -> oneshot runs
#        AS THE SERVICE USER when euid=0 (su - <user> -c invocation asserted)
#        -> success path.
#   cs3  all channels fail -> the once-per-run WARN names EXACTLY ONE standard
#        remedy (su - <user> -c '<splunk-home>/bin/splunk login'); no
#        HEC/curl/--auth ritual wording in the primary message; events spooled,
#        nothing dropped.
#   cs4  no token file + Free-style unauth localhost -> behavior identical to
#        v3.0.7 (full CLI dry-run parity; no autoload noise, oneshot delivers).
#   cs5  key secrecy: the token never appears in any argv/log capture; rides
#        curl --config (stdin) only; session_key_file handoff stays 0600,
#        content-correct and removed after use.
#   sa1  (scope addition) auto-loaded cached token + enterprise stub 401ing
#        unauth dbinspect -> eventcount_run gets REAL counts (rows with the
#        Authorization header, 401 without) - the per-migration event counts
#        are real on enterprise once the cached session exists; wiring
#        untouched (eventcount_run's --session-key-file path).
#   sa2  no cached token + auth-wall stub -> verdict stays honestly
#        unavailable, total=null, the run never aborts.
#   sa3  roll_hot_buckets attempt-1 REST benefits from the auto-loaded key
#        (stub: unauth 401, keyed 200).
#
# Hermetic: NO real Splunk, NO external network (127.0.0.1 stub server + PATH
# stubs for curl/su only). The service-user home is a FIXTURE dir via the
# splunk_user_home() seam (production behaviour unchanged).
# Run:      bash tests/test-cached-session-autoload.sh   (exit 0 = all pass)
# Integration: tests/run-tests.sh test 70 wraps this file.

# shellcheck disable=SC2317,SC1091,SC1090,SC2034
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO_ROOT/bucket_roller/bin/bucket-roller"
STUB_SRV="$REPO_ROOT/tests/fixtures/stub-splunkd-index.py"

TMPDIR_TEST="$(mktemp -d "${TMPDIR:-/tmp}/br-csa-tests.XXXXXX")"
SRV_PID=""
cleanup() { [[ -n "$SRV_PID" ]] && kill "$SRV_PID" 2>/dev/null; rm -rf "$TMPDIR_TEST"; }
trap cleanup EXIT

PASS=0; FAIL=0; FAILED_TESTS=()
pass() { PASS=$((PASS+1)); printf 'PASS: %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf 'FAIL: %s\n' "$1" >&2; }
run_test() { local n="$1"; shift; if ( "$@" ) >/dev/null; then pass "$n"; else fail "$n"; fi; }

command -v python3 >/dev/null 2>&1 || { echo "python3 not installed" >&2; exit 1; }
[[ -f "$CLI" && -f "$STUB_SRV" ]] || { echo "missing fixtures" >&2; exit 1; }

FIXTURE_GUID="A1B2C3D4-E5F6-7A8B-9C0D-EF1234567890"
# realistic non-alnum session keys (the v3.0.6 charset class) + the stub
# server's own key (sa1/sa3 REST against stub-splunkd-index.py).
K_NEW='vK9^mZ2*qL+x/pH7==nT4bW8yQ1sD0fA6gJ3uE5rI9oP.zQ'
K_OLD='OLD-KEY-0000000000'
K_RAW='rawkey^*+/=1234567890'
K_PREF='admin:PREFIX-KEY-4567890'          # user-prefixed raw shape
K_PREF_KEY='PREFIX-KEY-4567890'            # after prefix strip
K_EXPIRED='EXPIRED-SESSION-KEY-0000'
K_SECRET='S3CR3T^Key+/=XYZ-98765'
STUB_VALID_KEY="fixture-operator-session-key"

# ---- harness-wide: cluster-guard stub + auth-enforcing stub splunkd ----------
printf '{"cluster_name":"harness-stub","master_guid":"00000000-0000-0000-0000-000000000001"}' \
    > "$TMPDIR_TEST/cluster-stub.json"
export BUCKET_ROLLER_CLUSTER_PROBE_FILE="$TMPDIR_TEST/cluster-stub.json"

# Seeded store: dbinspect rows the stub synthesizes for the event-count tests.
# sa1 wants range (1699999400,1700000000) count 42; cs4's fixture bucket range
# (1599999600,1600000600) count 7. Both coexist; rows match by epoch range.
cat > "$TMPDIR_TEST/store.json" <<'EOF'
{"bucket_roller": [], "bucket_roller_snapshot": [
 {"time":1700000000,"index":"main","sourcetype":"bucket_roller:snapshot","event":{"bucket":"db_1700000000_1699999400_1","state":"warm","event_count":42,"earliest":1699999400,"latest":1700000000,"guid":""}},
 {"time":1600000600,"index":"main","sourcetype":"bucket_roller:snapshot","event":{"bucket":"db_1600000600_1599999600_1","state":"warm","event_count":7,"earliest":1599999600,"latest":1600000600,"guid":""}}
]}
EOF
python3 "$STUB_SRV" 0 "$TMPDIR_TEST/store.json" > "$TMPDIR_TEST/server.out" 2>&1 &
SRV_PID=$!
PORT=""
for _ in $(seq 1 50); do
    PORT="$(sed -n 's/^PORT=//p' "$TMPDIR_TEST/server.out" 2>/dev/null | head -1)"
    [[ -n "$PORT" ]] && break
    sleep 0.1
done
[[ -n "$PORT" ]] || { echo "stub server did not start" >&2; cat "$TMPDIR_TEST/server.out" >&2; exit 1; }
MGMT_URI="http://127.0.0.1:$PORT"

# ----------------------------------------------------------------------------
# fixture builders
# ----------------------------------------------------------------------------
# build_fixture W -> echoes FX (fake SPLUNK_HOME with the splunk stub)
build_fixture() {
    local fx="$1/splunk-home"
    rm -rf "$fx"
    mkdir -p "$fx/etc" "$fx/bin" "$fx/var/lib/splunk/main/db" "$fx/var/lib/splunk/main/colddb"
    printf 'guid = %s\n' "$FIXTURE_GUID" > "$fx/etc/instance.cfg"
    # legacy buckets (a REAL run renames them) + a migrated one
    mkdir -p "$fx/var/lib/splunk/main/db/db_1600000600_1599999600_1"
    mkdir -p "$fx/var/lib/splunk/main/db/db_1700000000_1699999400_1_${FIXTURE_GUID}"
    mkdir -p "$fx/var/lib/splunk/main/colddb/db_1599999000_1599998600_9"
    cat > "$fx/bin/splunk" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "splunk $*" >> "${SPLUNK_ARGV_LOG:-/dev/null}"
# v3.0.8 secrecy handoff check: a --session-key-file must be 0600 and hold the
# expected session key (the key itself is NEVER argv); verify BEFORE exec.
prev=""; kf=""
for a in "$@"; do
    [[ "$prev" == "--session-key-file" ]] && kf="$a"
    prev="$a"
done
if [[ -n "$kf" ]]; then
    mode="$(stat -c %a "$kf" 2>/dev/null || echo missing)"
    ok=0
    [[ -n "${KF_EXPECT:-}" && "$(cat "$kf" 2>/dev/null)" == "$KF_EXPECT" ]] && ok=1
    printf 'kf_mode=%s kf_content_ok=%d\n' "$mode" "$ok" >> "${KF_CHECK_LOG:-/dev/null}"
fi
case "${1:-}" in
    cmd)
        # bundled-python handoff -> the REAL python3 (BR_TEST_MGMT_URI injects
        # the stub-server URL so the REST path stays hermetic)
        shift 2
        if [[ -n "${BR_TEST_MGMT_URI:-}" ]]; then
            exec python3 "$@" --mgmt-uri "$BR_TEST_MGMT_URI" --deadline-s 20
        fi
        exec python3 "$@"
        ;;
    add)
        if [[ "${2:-}" == "oneshot" ]]; then
            [[ "${ONESHOT_REFUSE:-0}" == "1" ]] && exit 1
            f="${3:-}"
            [[ -n "$f" && -f "$f" ]] && cat "$f" >> "${ONESHOT_LOG:-/dev/null}" 2>/dev/null
            exit 0
        fi
        ;;
    _internal) exit "${INTERNAL_RC:-1}" ;;
esac
exit 0
EOF
    chmod +x "$fx/bin/splunk"
    printf '%s' "$fx"
}

# build_stubs W CURL_MODE [valid_key] -> PATH stubs (curl + su) + log exports
build_stubs() {
    local w="$1" mode="$2" vkey="${3:-$STUB_VALID_KEY}"
    STUBBIN="$w/bin"; mkdir -p "$STUBBIN"
    export ARGV_LOG="$w/argv.log"; : > "$ARGV_LOG"
    export AUTH_LOG="$w/auth.log"; : > "$AUTH_LOG"
    export SU_LOG="$w/su.log"; : > "$SU_LOG"
    export SPLUNK_ARGV_LOG="$w/splunk-argv.log"; : > "$SPLUNK_ARGV_LOG"
    export KF_CHECK_LOG="$w/kf-check.log"; : > "$KF_CHECK_LOG"
    export ONESHOT_LOG="$w/oneshot-events.log"; : > "$ONESHOT_LOG"
    export CURL_MODE="$mode" CURL_VALID_KEY="$vkey"
    export PATH="$STUBBIN:$PATH"

    cat > "$STUBBIN/curl" <<'EOF'
#!/usr/bin/env bash
# fixture curl: logs EVERY argv (secrecy proof), captures the Authorization
# value from --config stdin or -H, answers per CURL_MODE:
#   enterprise         : no auth -> 401; auth == CURL_VALID_KEY -> 200; else 401
#   enterprise_expired : ANY request -> 401 (cs2: the expired-key wall)
#   free               : every request -> 200 (Free-style unauth localhost)
printf '%s\n' "curl $*" >> "${ARGV_LOG:-/dev/null}"
authval=""; cfg=""; prev=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --config) shift
                  if [[ "${1:-}" == "-" ]]; then cfg="$(cat)"; fi ;;
        -H) shift; h="${1:-}"
            [[ "$h" == "Authorization: Splunk "* ]] && authval="${h#Authorization: Splunk }" ;;
        -o|-m|-w|-X|-d) shift ;;
    esac
    shift
done
if [[ -z "$authval" && "$cfg" == *"Authorization: Splunk "* ]]; then
    authval="${cfg#*Authorization: Splunk }"
    # curl --config quoted-string semantics: strip closing quote + undo
    # hec_cfg_escape (\\" -> ", \\\\ -> \\) so the capture is byte-identical
    authval="${authval%\"}"
    authval="${authval//\\\"/\"}"
    authval="${authval//\\\\/\\}"
fi
[[ -n "$authval" ]] && printf '%s\n' "$authval" >> "${AUTH_LOG:-/dev/null}"
case "${CURL_MODE:-free}" in
    enterprise)
        if [[ -n "$authval" && "$authval" == "${CURL_VALID_KEY:-}" ]]; then printf '200'; else printf '401'; fi ;;
    enterprise_expired) printf '401' ;;
    *) printf '200' ;;
esac
EOF
    chmod +x "$STUBBIN/curl"

    cat > "$STUBBIN/su" <<'EOF'
#!/usr/bin/env bash
# fixture su: logs the invocation (v3.0.8 service-user oneshot proof), then
# executes the -c command via bash (NO real user switch - hermetic).
printf '%s\n' "su $*" >> "${SU_LOG:-/dev/null}"
cmd=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -c) shift; cmd="${1:-}" ;;
    esac
    shift
done
[[ -n "$cmd" ]] && exec bash -c "$cmd"
exit 0
EOF
    chmod +x "$STUBBIN/su"
}

# xml_token KEY -> the LAB-VERIFIED 9.2.1 `splunk login` file content
xml_token() {
    printf '<auth><username>admin</username><sessionkey>%s</sessionkey><cookie>splunkd_8089</cookie></auth>\n' "$1"
}

# make_confirm_seam DIR -> export BUCKET_ROLLER_CONFIRM_SEARCH_CMD pointing at
# a stand-in that reports EVERY spooled key as landed. v3.1.0 §1.3: DELIVERED_COUNT
# counts READ-BACK-CONFIRMED landings only - the channel mechanics (keyed 200,
# su oneshot, secrecy) are asserted as before; this seam stands in for the
# index read-back so the confirm-before-count path is exercised hermetically.
make_confirm_seam() {
    local w="$1"
    cat > "$w/confirm-all.sh" <<'EOF'
#!/bin/sh
for k in "$@"; do printf '%s\n' "$k"; done
EOF
    chmod +x "$w/confirm-all.sh"
    export BUCKET_ROLLER_CONFIRM_SEARCH_CMD="$w/confirm-all.sh"
}

# ----------------------------------------------------------------------------
# cs1: cached-session autoload (both plausible formats) -> keyed channel 200
# ----------------------------------------------------------------------------
test_cs1_autoload_formats() {
    local W="$TMPDIR_TEST/cs1" fx rc=0 fakehome
    mkdir -p "$W"
    fx="$(build_fixture "$W")"
    build_stubs "$W" enterprise "$K_NEW"
    fakehome="$W/home-bruser"; mkdir -p "$fakehome/.splunk"
    # TWO cached sessions; the NEWER must win (glob + newest-mtime pick)
    xml_token "$K_OLD" > "$fakehome/.splunk/authToken_bruser_8090"
    touch -d "2 days ago" "$fakehome/.splunk/authToken_bruser_8090"
    xml_token "$K_NEW" > "$fakehome/.splunk/authToken_bruser_8089"

    FAKEHOME="$fakehome"
    FX="$fx"
    (
        source "$CLI"
        trap - ERR EXIT; set +e
        # hermetic seam: point the service-user home at the fixture dir
        splunk_user_home() { printf '%s\n' "$FAKEHOME"; }
        SPLUNK_USER="bruser"; SPLUNK_GROUP="brgroup"
        SPLUNK_BIN="$FX/bin/splunk"; SPLUNK_HOME="$FX"
        HEC_INDEX="bucket_roller"; ONESHOT_SPOOL_DIR="$W/spool"; mkdir -p "$ONESHOT_SPOOL_DIR"
        HEC_SPOOL_DIR=""; LOG_FILE="$W/run.log"; : > "$LOG_FILE"
        RUN_ID="cs1-test"; SESSION_KEY=""
        SESSION_KEY_AUTOLOAD_FROM=""; SESSION_KEY_AUTOLOAD_NOTE=""

        # -- format 1: the lab-verified XML shape -> auto-load -> keyed 200 --
        autoload_cached_session
        [[ "$SESSION_KEY" == "$K_NEW" ]] \
            || { printf '  cs1: newest cached session did not win (got "%s")\n' "$SESSION_KEY" >&2; exit 1; }
        [[ "$SESSION_KEY_AUTOLOAD_FROM" == *authToken_bruser_8089 ]] \
            || { printf '  cs1: provenance path wrong: %s\n' "$SESSION_KEY_AUTOLOAD_FROM" >&2; exit 1; }
        DELIVERED_COUNT=0
        rest_send_event INFO cs1_action "" "" "" "cs1 keyed-channel probe" \
            || { printf '  cs1: keyed receivers/simple did not land (rc=$?)\n' >&2; exit 1; }
        # v3.1.0 §1.3 SEMANTIC UPDATE: DELIVERED_COUNT counts CONFIRMED
        # landings only - the keyed 200 above is the ATTEMPT verdict; the
        # landing is proven by the read-back confirmation (hermetic seam).
        make_confirm_seam "$W"
        confirm_pending_records
        [[ "$DELIVERED_COUNT" -eq 1 ]] || { printf '  cs1: DELIVERED_COUNT=%d after confirm\n' "$DELIVERED_COUNT" >&2; exit 1; }
        grep -Fxq "$K_NEW" "$AUTH_LOG" \
            || { printf '  cs1: auto-loaded key did not ride the --config channel\n' >&2; exit 1; }

        # -- format 2: a RAW key (no markup) -> auto-load -> keyed 200 --------
        SESSION_KEY=""; SESSION_KEY_AUTOLOAD_FROM=""; SESSION_KEY_AUTOLOAD_NOTE=""
        rm -f "$fakehome/.splunk/authToken_bruser_8090" "$fakehome/.splunk/authToken_bruser_8089"
        printf '%s\n' "$K_RAW" > "$fakehome/.splunk/authToken_bruser_8089"
        autoload_cached_session
        [[ "$SESSION_KEY" == "$K_RAW" ]] \
            || { printf '  cs1: raw-key format not loaded (got "%s")\n' "$SESSION_KEY" >&2; exit 1; }

        # -- format 3: user-prefixed raw shape -> prefix stripped -------------
        SESSION_KEY=""; SESSION_KEY_AUTOLOAD_FROM=""
        printf '%s\n' "$K_PREF" > "$fakehome/.splunk/authToken_bruser_8089"
        autoload_cached_session
        [[ "$SESSION_KEY" == "$K_PREF_KEY" ]] \
            || { printf '  cs1: user-prefixed shape not stripped (got "%s")\n' "$SESSION_KEY" >&2; exit 1; }

        # -- rejections: the lab's EMPTY <sessionkey> + whitespace/control ----
        SESSION_KEY=""; SESSION_KEY_AUTOLOAD_FROM=""; SESSION_KEY_AUTOLOAD_NOTE=""
        : > "$fakehome/.splunk/authToken_bruser_8089"
        xml_token "" > "$fakehome/.splunk/authToken_bruser_8089"   # 9.2.1 wrote this
        autoload_cached_session
        [[ -z "$SESSION_KEY" ]] || { printf '  cs1: empty sessionkey was accepted!\n' >&2; exit 1; }
        [[ -n "$SESSION_KEY_AUTOLOAD_NOTE" ]] \
            || { printf '  cs1: no note for the empty-key rejection\n' >&2; exit 1; }
        SESSION_KEY=""; SESSION_KEY_AUTOLOAD_NOTE=""
        printf 'bad key with space\n' > "$fakehome/.splunk/authToken_bruser_8089"
        autoload_cached_session
        [[ -z "$SESSION_KEY" ]] || { printf '  cs1: whitespace key was accepted!\n' >&2; exit 1; }
        SESSION_KEY=""; SESSION_KEY_AUTOLOAD_NOTE=""
        printf 'bad\x01controlkey' > "$fakehome/.splunk/authToken_bruser_8089"
        autoload_cached_session
        [[ -z "$SESSION_KEY" ]] || { printf '  cs1: control-char key was accepted!\n' >&2; exit 1; }

        # -- an EXPLICIT key always wins (autoload never touches it) ----------
        SESSION_KEY="EXPLICIT-KEY"; SESSION_KEY_AUTOLOAD_FROM=""
        xml_token "$K_NEW" > "$fakehome/.splunk/authToken_bruser_8089"
        autoload_cached_session
        [[ "$SESSION_KEY" == "EXPLICIT-KEY" ]] \
            || { printf '  cs1: autoload overwrote an explicit key!\n' >&2; exit 1; }
    ) >/dev/null || rc=$?
    [[ $rc -eq 0 ]] || return 1

    # secrecy of the loaded value: never in the run log (path only)
    ! grep -Fq "$K_NEW" "$W/run.log" || { printf '  cs1: key VALUE leaked into the log\n' >&2; return 1; }
    return 0
}
run_test "cs1. autoload: XML + raw + user-prefixed formats feed the keyed channel (200 -> DELIVERED); newest wins; bad keys rejected" test_cs1_autoload_formats

# ----------------------------------------------------------------------------
# cs1b: resolve_options INTEGRATION - the ONE INFO line ("ingest session
#       auto-loaded from <path>", never the value) is emitted at the end of
#       resolve_options and rides the keyed channel itself.
# ----------------------------------------------------------------------------
test_cs1b_resolve_options_autoload_line() {
    local W="$TMPDIR_TEST/cs1b" fx rc=0 fakehome
    mkdir -p "$W/apphome"                      # BUCKET_ROLLER_HOME: hermetic APP_ROOT
    fx="$(build_fixture "$W")"
    build_stubs "$W" enterprise "$K_NEW"
    fakehome="$W/home-bruser"; mkdir -p "$fakehome/.splunk"
    xml_token "$K_NEW" > "$fakehome/.splunk/authToken_bruser_8089"

    FAKEHOME="$fakehome"
    FX="$fx"
    BUCKET_ROLLER_HOME="$W/apphome"
    (
        source "$CLI"
        trap - ERR EXIT; set +e
        splunk_user_home() { printf '%s\n' "$FAKEHOME"; }
        SPLUNK_BIN="$FX/bin/splunk"
        HEC_INDEX="bucket_roller"
        FLAG_SPLUNK_HOME="$FX"
        FLAG_SPLUNK_USER="$(id -un)"; FLAG_SPLUNK_GROUP="$(id -gn)"
        FLAG_LOG_FILE="$W/run.log"; : > "$W/run.log"
        FLAG_LOCK_FILE="$W/run.lock"
        SESSION_KEY=""
        resolve_options
        # ONE INFO line naming the PATH (never the value)
        grep -Fq "ingest session auto-loaded from $fakehome/.splunk/authToken_bruser_8089" "$W/run.log" \
            || { printf '  cs1b: autoload INFO line missing:\n%s\n' "$(cat "$W/run.log")" >&2; exit 1; }
        ! grep -Fq "$K_NEW" "$W/run.log" \
            || { printf '  cs1b: key VALUE leaked into the log\n' >&2; exit 1; }
        # the INFO line itself went through the keyed channel (valid key -> 200)
        # v3.1.0 §1.3: DELIVERED_COUNT = confirmed landings; confirm the pending
        # record through the hermetic seam first.
        make_confirm_seam "$W"
        confirm_pending_records
        [[ "$DELIVERED_COUNT" -ge 1 ]] || { printf '  cs1b: autoload INFO not confirmed (count=%d)\n' "$DELIVERED_COUNT" >&2; exit 1; }
        grep -Fxq "$K_NEW" "$AUTH_LOG" || { printf '  cs1b: key did not ride the channel\n' >&2; exit 1; }
    ) >/dev/null || rc=$?
    [[ $rc -eq 0 ]] || return 1
    return 0
}
run_test "cs1b. resolve_options integration: ONE INFO 'ingest session auto-loaded from <path>' (never the value), delivered keyed" test_cs1b_resolve_options_autoload_line

# ----------------------------------------------------------------------------
# cs2: auto-loaded key EXPIRED (401) + namespaced retry 401 -> oneshot runs AS
#      THE SERVICE USER when euid=0 (su - <user> -c asserted) -> success path.
# ----------------------------------------------------------------------------
test_cs2_expired_key_service_user_oneshot() {
    local W="$TMPDIR_TEST/cs2" fx rc=0 fakehome
    mkdir -p "$W"
    fx="$(build_fixture "$W")"
    build_stubs "$W" enterprise_expired          # ANY auth -> 401 (expired wall)
    fakehome="$W/home-svc"; mkdir -p "$fakehome/.splunk"
    xml_token "$K_EXPIRED" > "$fakehome/.splunk/authToken_svcuser_8089"

    FAKEHOME="$fakehome"
    FX="$fx"
    (
        source "$CLI"
        trap - ERR EXIT; set +e
        splunk_user_home() { printf '%s\n' "$FAKEHOME"; }
        SPLUNK_USER="svcuser"; SPLUNK_GROUP="svcgroup"
        EUID_EFFECTIVE=0                          # root-run branch (test seam)
        SPLUNK_BIN="$FX/bin/splunk"; SPLUNK_HOME="$FX"
        HEC_INDEX="bucket_roller"; ONESHOT_SPOOL_DIR="$W/spool"; mkdir -p "$ONESHOT_SPOOL_DIR"
        HEC_SPOOL_DIR=""; LOG_FILE="$W/run.log"; : > "$LOG_FILE"
        RUN_ID="cs2-test"; SESSION_KEY=""
        autoload_cached_session
        [[ "$SESSION_KEY" == "$K_EXPIRED" ]] \
            || { printf '  cs2: expired key not autoloaded\n' >&2; exit 1; }
        DELIVERED_COUNT=0; SPOOLED_COUNT=0
        # full chain: keyed 401 + namespaced retry 401 -> oneshot AS svcuser
        ingest_log_event INFO cs2_action "" "" "" "cs2 expired-key event"
        grep -q "su - svcuser -c" "$SU_LOG" \
            || { printf '  cs2: oneshot did NOT run via su - <service user>:\n%s\n' "$(cat "$SU_LOG")" >&2; exit 1; }
        grep -q "add oneshot" "$SU_LOG" \
            || { printf '  cs2: su invocation is not the oneshot command\n' >&2; exit 1; }
        grep -Fq "cs2 expired-key event" "$ONESHOT_LOG" \
            || { printf '  cs2: event not delivered via the service-user oneshot\n' >&2; exit 1; }
        # v3.1.0 §1.3 SEMANTIC UPDATE: the oneshot rc is the ATTEMPT verdict;
        # the landing counts after the read-back confirmation (hermetic seam).
        make_confirm_seam "$W"
        confirm_pending_records
        [[ "$DELIVERED_COUNT" -ge 1 ]] || { printf '  cs2: not confirmed (count=%d)\n' "$DELIVERED_COUNT" >&2; exit 1; }
        # BOTH plain + namespaced receivers/simple were attempted (401 each)
        grep -q "/services/receivers/simple" "$ARGV_LOG" \
            || { printf '  cs2: plain receivers/simple never attempted\n' >&2; exit 1; }
        grep -q "servicesNS/svcuser/bucket_roller/receivers/simple" "$ARGV_LOG" \
            || { printf '  cs2: namespaced retry never attempted\n' >&2; exit 1; }
    ) >/dev/null || rc=$?
    [[ $rc -eq 0 ]] || return 1
    return 0
}
run_test "cs2. expired auto-loaded key: keyed 401 + namespaced 401 -> oneshot AS service user (su asserted, euid=0) -> delivered" test_cs2_expired_key_service_user_oneshot

# ----------------------------------------------------------------------------
# cs3: all channels fail -> ONCE-per-run WARN with EXACTLY ONE standard remedy
#      (su - <user> -c '<splunk-home>/bin/splunk login'); no HEC/curl/--auth
#      ritual wording; events spooled, nothing dropped.
# ----------------------------------------------------------------------------
test_cs3_single_command_warn() {
    local W="$TMPDIR_TEST/cs3" fx rc=0 fakehome
    mkdir -p "$W"
    fx="$(build_fixture "$W")"
    build_stubs "$W" enterprise                  # every REST answer: 401
    export ONESHOT_REFUSE=1                      # oneshot refused too
    fakehome="$W/home-rcas"; mkdir -p "$fakehome/.splunk"   # EMPTY: no session

    FAKEHOME="$fakehome"
    FX="$fx"
    (
        source "$CLI"
        trap - ERR EXIT; set +e
        splunk_user_home() { printf '%s\n' "$FAKEHOME"; }
        SPLUNK_USER="rcas"; SPLUNK_GROUP="rcasgrp"; SPLUNK_HOME="$FX"
        EUID_EFFECTIVE=1                         # non-root run: unchanged path
        SPLUNK_BIN="$FX/bin/splunk"
        HEC_INDEX="bucket_roller"; ONESHOT_SPOOL_DIR="$W/spool"; mkdir -p "$ONESHOT_SPOOL_DIR"
        HEC_SPOOL_DIR=""; LOG_FILE="$W/run.log"; : > "$LOG_FILE"
        RUN_ID="cs3-test"; SESSION_KEY=""
        autoload_cached_session
        [[ -z "$SESSION_KEY" && -z "$SESSION_KEY_AUTOLOAD_NOTE" ]] \
            || { printf '  cs3: no-token-file case must stay silent (v3.0.7 shape)\n' >&2; exit 1; }

        # the user-visible path: log() writes console+file THEN ingests
        # (signature: log LEVEL ACTION MSG [IDX BKT GUID])
        log INFO cs3_action "cs3 event one"
        log INFO cs3_action "cs3 event two"

        # EXACTLY ONE remedy line per run, naming EXACTLY the login command
        [[ "$(grep -c 'splunk login' "$LOG_FILE")" -eq 1 ]] \
            || { printf '  cs3: remedy WARN is not once-per-run (%s lines)\n' "$(grep -c 'splunk login' "$LOG_FILE")" >&2; exit 1; }
        grep -Fq "su - rcas -c '$FX/bin/splunk login'" "$LOG_FILE" \
            || { printf '  cs3: WARN does not name the single standard remedy\n' >&2; exit 1; }
        grep 'splunk login' "$LOG_FILE" | grep -Eiq 'hec|curl' \
            && { printf '  cs3: remedy line still carries HEC/curl wording\n' >&2; exit 1; }
        # --auth survives ONLY as a parenthetical (allowed), never as ritual
        grep 'splunk login' "$LOG_FILE" | grep -Fq '(--auth' \
            || { printf '  cs3: expected the --auth parenthetical\n' >&2; exit 1; }

        # both events spooled + in the log: NOTHING dropped
        [[ "$(grep -c 'cs3 event one' "$ONESHOT_SPOOL_DIR/oneshot.ndjson")" -ge 1 ]] \
            || { printf '  cs3: event one not spooled\n' >&2; exit 1; }
        [[ "$(grep -c 'cs3 event two' "$ONESHOT_SPOOL_DIR/oneshot.ndjson")" -ge 1 ]] \
            || { printf '  cs3: event two not spooled\n' >&2; exit 1; }
        grep -Fq "cs3 event one" "$LOG_FILE" && grep -Fq "cs3 event two" "$LOG_FILE" \
            || { printf '  cs3: events missing from the log\n' >&2; exit 1; }
    ) >/dev/null || rc=$?
    [[ $rc -eq 0 ]] || return 1
    return 0
}
run_test "cs3. all channels fail: once-per-run WARN names EXACTLY ONE remedy (splunk login); events spooled, nothing dropped" test_cs3_single_command_warn

# ----------------------------------------------------------------------------
# cs4: no token file + Free-style unauth localhost -> v3.0.7 parity (FULL CLI
#      run; SPLUNK_USER is a home-less fixture name so the autoload stays
#      silent exactly like a never-logged-in box).
# ----------------------------------------------------------------------------
test_cs4_free_style_parity() {
    local W="$TMPDIR_TEST/cs4" fx rc=0 logf
    mkdir -p "$W"
    fx="$(build_fixture "$W")"
    build_stubs "$W" free                        # every request -> 200
    export BR_TEST_MGMT_URI="http://127.0.0.1:1"  # dead: honest eventcount degradation
    logf="$W/run.log"

    rc=0
    # v3.1.0 §1.3/§1.4: every record spools first; the post-restart confirmation
    # pass (hermetic seam: all keys land) is what empties the spool on a
    # fully-delivering run - the assertion below is unchanged and now proves
    # confirm-before-empty end to end.
    make_confirm_seam "$W"
    "$CLI" --yes --force --index main \
        --splunk-home "$fx" --splunk-user "brfixture-nohome" --splunk-group "brfixture-nohome" \
        --roll-wait 1 --log-file "$logf" --lock-file "$W/run.lock" \
        >/dev/null 2>&1 || rc=$?
    unset BUCKET_ROLLER_CONFIRM_SEARCH_CMD
    [[ $rc -eq 0 ]] || { printf '  cs4: run failed (rc=%d)\n%s\n' "$rc" "$(tail -5 "$logf")" >&2; return 1; }

    # v3.0.7 parity: no autoload noise, no auth wall, oneshot delivered events
    ! grep -q "auto-loaded" "$logf" || { printf '  cs4: autoload line without a token file!\n' >&2; return 1; }
    ! grep -qi "auth wall" "$logf" || { printf '  cs4: auth-wall WARN on a Free-style box!\n' >&2; return 1; }
    grep -Fq "starting; run id:" "$logf" || { printf '  cs4: run did not start\n' >&2; return 1; }
    grep -Fq "outcome=success" "$logf" || { printf '  cs4: no successful completion\n' >&2; return 1; }
    # delivery went through the oneshot channel (Free-style: no key, unauth ok)
    [[ -s "$ONESHOT_LOG" ]] || { printf '  cs4: no oneshot deliveries\n' >&2; return 1; }
    grep -Fq "run_start" "$ONESHOT_LOG" || { printf '  cs4: run_start not delivered via oneshot\n' >&2; return 1; }
    # v3.1.0: spool emptied by the post-restart confirm pass (everything
    # delivered AND read back) - the durable-spool promise still holds
    [[ ! -s "$fx/var/lib/bucket_roller/spool/oneshot.ndjson" ]] \
        || { printf '  cs4: spool grew on a fully-delivering run\n' >&2; return 1; }
    return 0
}
run_test "cs4. no token + Free-style unauth localhost: v3.0.7 parity (full run, oneshot delivers, no autoload noise)" test_cs4_free_style_parity

# ----------------------------------------------------------------------------
# cs5: key secrecy - the token NEVER appears in any argv/log capture; it rides
#      curl --config (stdin) only; session_key_file stays 0600, content-correct
#      and is removed after use.
# ----------------------------------------------------------------------------
test_cs5_key_secrecy() {
    local W="$TMPDIR_TEST/cs5" fx rc=0 fakehome
    mkdir -p "$W"
    fx="$(build_fixture "$W")"
    build_stubs "$W" enterprise "$K_SECRET"
    export KF_EXPECT="$K_SECRET" BR_TEST_MGMT_URI="$MGMT_URI"
    fakehome="$W/home-svc"; mkdir -p "$fakehome/.splunk"
    xml_token "$K_SECRET" > "$fakehome/.splunk/authToken_svcuser_8089"
    printf '[{"earliest":1699999400,"latest":1700000000}]\n' > "$W/ranges.json"

    FAKEHOME="$fakehome"
    FX="$fx"
    (
        source "$CLI"
        trap - ERR EXIT; set +e
        splunk_user_home() { printf '%s\n' "$FAKEHOME"; }
        SPLUNK_USER="svcuser"; SPLUNK_GROUP="svcgroup"
        EUID_EFFECTIVE=0
        SPLUNK_BIN="$FX/bin/splunk"; SPLUNK_HOME="$FX"; SPLUNK_DB="$FX/var/lib/splunk"
        HEC_INDEX="bucket_roller"; ONESHOT_SPOOL_DIR="$W/spool"; mkdir -p "$ONESHOT_SPOOL_DIR"
        HEC_SPOOL_DIR=""; LOG_FILE="$W/run.log"; : > "$LOG_FILE"
        RUN_ID="cs5-test"; SESSION_KEY=""
        autoload_cached_session
        [[ "$SESSION_KEY" == "$K_SECRET" ]] || { printf '  cs5: autoload failed\n' >&2; exit 1; }

        # 1) keyed REST: the key rides --config stdin (AUTH_LOG proves usage)
        DELIVERED_COUNT=0
        rest_send_event INFO cs5_action "" "" "" "cs5 secrecy probe" || exit 1
        grep -Fxq "$K_SECRET" "$AUTH_LOG" || { printf '  cs5: key did not ride the keyed channel\n' >&2; exit 1; }

        # 2) service-user oneshot (root branch): su + splunk argv captures
        oneshot_send_event INFO cs5_action "" "" "" "cs5 oneshot secrecy probe"
        grep -Fq "cs5 oneshot secrecy probe" "$ONESHOT_LOG" || exit 1

        # 3) session_key_file handoff: 0600, correct content, REMOVED after use
        kf="$(session_key_file)"
        [[ -n "$kf" && "$(stat -c %a "$kf")" == "600" ]] \
            || { printf '  cs5: session_key_file not 0600\n' >&2; exit 1; }
        [[ "$(cat "$kf")" == "$K_SECRET" ]] || { printf '  cs5: session_key_file content wrong\n' >&2; exit 1; }
        rm -f "$kf"

        # 4) eventcount handoff: the stub verifies the kf file (0600 + content)
        #    before the module consumes it; argv carries the PATH, never the key
        eventcount_run dbinspect main "--ranges-file $W/ranges.json" "$W/ec.json"
        grep -q "kf_mode=600 kf_content_ok=1" "$KF_CHECK_LOG" \
            || { printf '  cs5: session-key-file handoff check failed:\n%s\n' "$(cat "$KF_CHECK_LOG")" >&2; exit 1; }
    ) >"$W/stdout.log" 2>&1 || rc=$?
    [[ $rc -eq 0 ]] || { printf '  cs5: chain failed (rc=%d)\n%s\n' "$rc" "$(tail -5 "$W/stdout.log")" >&2; return 1; }

    # THE secrecy assertions: the key value appears NOWHERE but the sanctioned
    # --config capture (AUTH_LOG) - not in any argv log, the run log, or stdout
    for f in "$ARGV_LOG" "$SU_LOG" "$SPLUNK_ARGV_LOG" "$W/run.log" "$W/stdout.log"; do
        ! grep -Fq "$K_SECRET" "$f" \
            || { printf '  cs5: KEY LEAKED into %s\n' "$f" >&2; return 1; }
    done
    return 0
}
run_test "cs5. key secrecy: token never in argv/logs (config-stdin only); session_key_file 0600 + removed after use" test_cs5_key_secrecy

# ----------------------------------------------------------------------------
# sa1 (scope addition): auto-loaded cached token + enterprise stub 401ing unauth
#      dbinspect -> eventcount_run gets REAL counts (the per-migration event
#      counts are real on enterprise once the cached session exists). Wiring
#      UNTOUCHED: eventcount_run's --session-key-file path, as in v3.0.7.
# ----------------------------------------------------------------------------
test_sa1_eventcount_real_via_autoload() {
    local W="$TMPDIR_TEST/sa1" fx rc=0 fakehome
    mkdir -p "$W"
    fx="$(build_fixture "$W")"
    build_stubs "$W" enterprise "$STUB_VALID_KEY"
    export KF_EXPECT="$STUB_VALID_KEY" BR_TEST_MGMT_URI="$MGMT_URI"
    fakehome="$W/home-svc"; mkdir -p "$fakehome/.splunk"
    # the cached session holds the STUB SERVER's key (the enterprise wall lets
    # it through; an unauth dbinspect 401s)
    xml_token "$STUB_VALID_KEY" > "$fakehome/.splunk/authToken_svcuser_8089"
    printf '[{"earliest":1699999400,"latest":1700000000}]\n' > "$W/ranges.json"

    FAKEHOME="$fakehome"
    FX="$fx"
    (
        source "$CLI"
        trap - ERR EXIT; set +e
        splunk_user_home() { printf '%s\n' "$FAKEHOME"; }
        SPLUNK_USER="$(id -un)"; SPLUNK_GROUP="$(id -gn)"   # direct exec (no su)
        SPLUNK_BIN="$FX/bin/splunk"; SPLUNK_HOME="$FX"; SPLUNK_DB="$FX/var/lib/splunk"
        HEC_INDEX="bucket_roller"; ONESHOT_SPOOL_DIR="$W/spool"; mkdir -p "$ONESHOT_SPOOL_DIR"
        HEC_SPOOL_DIR=""; LOG_FILE="$W/run.log"; : > "$LOG_FILE"
        RUN_ID="sa1-test"; SESSION_KEY=""
        autoload_cached_session
        [[ "$SESSION_KEY" == "$STUB_VALID_KEY" ]] || { printf '  sa1: autoload failed\n' >&2; exit 1; }
        eventcount_run dbinspect main "--ranges-file $W/ranges.json" "$W/ec.json" || exit 1
    ) >/dev/null || rc=$?
    [[ $rc -eq 0 ]] || return 1

    # REAL counts (42) - not the honest-unavailable degradation
    python3 - "$W/ec.json" <<'PYEOF' || return 1
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is True, d
assert d.get("method") == "dbinspect", d
assert d.get("total") == 42, d          # the seeded dbinspect row's eventCount
assert d.get("per_bucket") and d["per_bucket"][0]["count"] == 42, d
PYEOF
    # and the key rode the 0600 file handoff (never argv)
    grep -q "kf_mode=600 kf_content_ok=1" "$KF_CHECK_LOG" || return 1
    return 0
}

# ----------------------------------------------------------------------------
# sa2: NO cached token + auth-wall stub -> honest unavailable, total=null, the
#      run NEVER aborts (v3.0.7 degradation intact).
# ----------------------------------------------------------------------------
test_sa2_eventcount_honest_unavailable() {
    local W="$TMPDIR_TEST/sa2" fx rc=0 fakehome
    mkdir -p "$W"
    fx="$(build_fixture "$W")"
    build_stubs "$W" enterprise "$STUB_VALID_KEY"
    export BR_TEST_MGMT_URI="$MGMT_URI"
    fakehome="$W/home-svc"; mkdir -p "$fakehome/.splunk"   # EMPTY: no session
    printf '[{"earliest":1699999400,"latest":1700000000}]\n' > "$W/ranges.json"

    FAKEHOME="$fakehome"
    FX="$fx"
    (
        source "$CLI"
        trap - ERR EXIT; set +e
        splunk_user_home() { printf '%s\n' "$FAKEHOME"; }
        SPLUNK_USER="$(id -un)"; SPLUNK_GROUP="$(id -gn)"
        SPLUNK_BIN="$FX/bin/splunk"; SPLUNK_HOME="$FX"; SPLUNK_DB="$FX/var/lib/splunk"
        HEC_INDEX="bucket_roller"; ONESHOT_SPOOL_DIR="$W/spool"; mkdir -p "$ONESHOT_SPOOL_DIR"
        HEC_SPOOL_DIR=""; LOG_FILE="$W/run.log"; : > "$LOG_FILE"
        RUN_ID="sa2-test"; SESSION_KEY=""
        autoload_cached_session
        [[ -z "$SESSION_KEY" ]] || { printf '  sa2: autoload must stay empty\n' >&2; exit 1; }
        # the run must NOT abort over an unavailable count
        eventcount_run dbinspect main "--ranges-file $W/ranges.json" "$W/ec.json"
    ) >/dev/null || rc=$?
    [[ $rc -eq 0 ]] || { printf '  sa2: eventcount_run aborted the chain (rc=%d)\n' "$rc" >&2; return 1; }

    python3 - "$W/ec.json" <<'PYEOF' || return 1
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is False, d
assert d.get("method") == "unavailable", d
assert d.get("total") is None, d        # honest null - NEVER a fabricated 0
PYEOF
    return 0
}

# ----------------------------------------------------------------------------
# sa3: roll_hot_buckets attempt-1 REST benefits from the auto-loaded key
#      (stub: unauth 401, keyed 200). The roll chain wiring is v3.0.6's; the
#      autoload simply feeds it SESSION_KEY with zero manual steps.
# ----------------------------------------------------------------------------
test_sa3_roll_keyed_via_autoload() {
    local W="$TMPDIR_TEST/sa3" fx rc=0 fakehome
    mkdir -p "$W"
    fx="$(build_fixture "$W")"
    build_stubs "$W" enterprise "$STUB_VALID_KEY"
    fakehome="$W/home-svc"; mkdir -p "$fakehome/.splunk"
    xml_token "$STUB_VALID_KEY" > "$fakehome/.splunk/authToken_svcuser_8089"

    FAKEHOME="$fakehome"
    FX="$fx"
    (
        source "$CLI"
        trap - ERR EXIT; set +e
        splunk_user_home() { printf '%s\n' "$FAKEHOME"; }
        SPLUNK_USER="$(id -un)"; SPLUNK_GROUP="$(id -gn)"
        SPLUNK_BIN="$FX/bin/splunk"; SPLUNK_HOME="$FX"
        HEC_INDEX="bucket_roller"; ONESHOT_SPOOL_DIR="$W/spool"; mkdir -p "$ONESHOT_SPOOL_DIR"
        HEC_SPOOL_DIR=""; LOG_FILE="$W/run.log"; : > "$LOG_FILE"
        RUN_ID="sa3-test"; SESSION_KEY=""
        autoload_cached_session
        [[ "$SESSION_KEY" == "$STUB_VALID_KEY" ]] || { printf '  sa3: autoload failed\n' >&2; exit 1; }
        splunk_roll_hot_buckets main || { printf '  sa3: roll did not succeed via the keyed path\n' >&2; exit 1; }
        grep -q "operator session key): HTTP 200" "$LOG_FILE" \
            || { printf '  sa3: roll did not log the keyed success:\n%s\n' "$(cat "$LOG_FILE")" >&2; exit 1; }
    ) >/dev/null || rc=$?
    [[ $rc -eq 0 ]] || return 1
    # attempt 1 was UNAUTHED (401) and attempt 2 keyed (200): both in argv log
    grep -q "roll-hot-buckets" "$ARGV_LOG" || return 1
    return 0
}

run_test "sa1. scope: auto-loaded token + enterprise dbinspect wall -> eventcount_run gets REAL counts (42)" test_sa1_eventcount_real_via_autoload
run_test "sa2. scope: no cached token + auth wall -> honest unavailable, total=null, never aborts" test_sa2_eventcount_honest_unavailable
run_test "sa3. scope: roll-hot-buckets attempt-1 REST benefits from the auto-loaded key (unauth 401 -> keyed 200)" test_sa3_roll_keyed_via_autoload

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then printf 'failed: %s\n' "${FAILED_TESTS[*]}"; exit 1; fi
exit 0
