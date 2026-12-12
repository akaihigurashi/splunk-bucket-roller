#!/usr/bin/env bash
# test-delivery-v310.sh - v3.1.0 §7.1 (warm-up-window delivery) + §7.2
# (per-record granularity). Standalone sub-suite (same pattern as
# test-eventcount.sh): hermetic, own pass/fail counter, exit 0 = all-pass.
#
# Usage: test-delivery-v310.sh [warmup|perrecord|both] [repo-root-override]
#
# §7.1 THE SCENARIO (spec §1.4): splunkd is RESTARTING (warm-up window):
# `splunk add oneshot` answers rc=0 but the monitor NEVER reads the file -
# read-back finds nothing. v3.0.9 semantics: rc=0 -> temp file deleted ->
# record silently LOST (the audit F-A blocker). v3.1.0: spool-FIRST (§1.1) +
# deterministic-key read-back confirmation (§1.2) -> the record SURVIVES in
# the durable spool, DELIVERED_COUNT stays 0 (rc=0 is never a landing, §1.3),
# and the window end says so honestly (WARN, never silent).
# The assertions are v3.1.0 semantics, so this scenario FAILS against
# pre-v3.1.0 code by design - the fail->pass demo is the §7.1 evidence
# artifact (run against a v3.0.9 export: expect the LOST assertion).
#
# §7.2 (spec §2.3): an N-line spool batch must reach the wire as N separate
# single-line deliveries with N distinct deterministic keys (D1 blob fix,
# §2.1), confirmed BEFORE truncate (§1.4). v3.0.9's drain POSTed the whole
# multi-line file as ONE blob event - same assertions fail there by design.
#
# Stub transport: every splunk call rc=0; `add oneshot` records what ACTUALLY
# reached the wire (per-call line count + body) into BR_TRANSPORT_LOG.
set -uo pipefail

SCENARIO="${1:-both}"
REPO="${2:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CLI="$REPO/bucket_roller/bin/bucket-roller"
[[ -f "$CLI" ]] || { printf 'ERROR: %s missing\n' "$CLI" >&2; exit 1; }

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'PASS: %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/br-delivery-v310.XXXXXX")"
trap 'rm -rf "$T"' EXIT

# ---------------------------------------------------------------------------
# stubs
# ---------------------------------------------------------------------------
cat > "$T/splunk-stub" <<'STUB'
#!/bin/sh
# warm-up transport stub: EVERY invocation answers rc=0 (the restarting
# splunkd accepts the file). `add oneshot <file> ...` records the wire truth:
# how many lines this call carried + the body itself.
if [ "$1 $2" = "add oneshot" ] && [ -n "${BR_TRANSPORT_LOG:-}" ]; then
    f="$3"
    printf 'ONESHOT lines=%s\n' "$(wc -l < "$f" 2>/dev/null || echo 0)" >> "$BR_TRANSPORT_LOG"
    cat "$f" >> "$BR_TRANSPORT_LOG" 2>/dev/null
fi
exit 0
STUB
chmod +x "$T/splunk-stub"

# read-back seams (BUCKET_ROLLER_CONFIRM_SEARCH_CMD): MISS answers nothing
# (nothing landed); ALL echoes every key as landed.
printf '#!/bin/sh\nexit 0\n' > "$T/confirm-miss"
chmod +x "$T/confirm-miss"
printf '#!/bin/sh\nfor k in "$@"; do printf "%%s\\n" "$k"; done\n' > "$T/confirm-all"
chmod +x "$T/confirm-all"

# ---------------------------------------------------------------------------
# §7.1 warm-up-window delivery
# ---------------------------------------------------------------------------
scenario_warmup() {
    local tlog="$T/warmup-transport.log" sp="$T/warmup-spool" out="$T/warmup-out.log" rc=0
    rm -f "$tlog" "$out"; rm -rf "$sp"; mkdir -p "$sp"
    (
        # shellcheck source=/dev/null
        source "$CLI"; trap - ERR EXIT; set +e
        SPLUNK_USER="$(id -un)"          # direct-exec path (no su wrapper)
        SPLUNK_BIN="$T/splunk-stub"
        ONESHOT_SPOOL_DIR="$sp"
        HEC_INDEX="bucket_roller"; SNAPSHOT_INDEX="bucket_roller_snapshot"
        LOG_FILE="$T/warmup-run.log"
        RUN_ID="warmup-run"; REC_SEQ=0; DELIVERED_COUNT=0; SPOOLED_COUNT=0
        PENDING_KEYS=(); PENDING_GROUPS=()
        SESSION_KEY=""; HEC_URL=""; HEC_TOKEN=""
        export BUCKET_ROLLER_CONFIRM_RETRIES=1
        export BUCKET_ROLLER_CONFIRM_SEARCH_CMD="$T/confirm-miss"   # read-back MISS
        export BR_TRANSPORT_LOG="$tlog"
        # the scenario: rc=0 delivery that is NEVER read back.
        ingest_log_event INFO guid_append main db_1600000600_1600000200_2 GUIDX \
            "warm-up scenario record (delivered rc=0, never read back)"
        unconf=""
        if type -t confirm_window_end >/dev/null 2>&1; then
            # log() echoes to stdout as well - take the verdict from the
            # variable confirm_window_end sets, not from its captured stdout.
            confirm_window_end >/dev/null
            unconf="${REC_UNCONFIRMED:-}"
        fi
        # --- §7.1 assertions: the record SURVIVES, honestly unconfirmed ---
        key="warmup-run:1:guid_append"
        [[ -s "$sp/oneshot.ndjson" ]] || {
            echo "ASSERT-FAIL: record LOST - rc=0 delivery deleted it; no durable spool line (§1.1)"; exit 1; }
        grep -q "\"event_key\":\"$key\"" "$sp/oneshot.ndjson" || {
            echo "ASSERT-FAIL: spool lacks the deterministic event_key $key (§1.2)"; exit 1; }
        [[ "${DELIVERED_COUNT:-0}" -eq 0 ]] || {
            echo "ASSERT-FAIL: DELIVERED_COUNT=${DELIVERED_COUNT} - rc=0 must NEVER count as landed (§1.3)"; exit 1; }
        [[ "$unconf" == "1" ]] || {
            echo "ASSERT-FAIL: window-end unconfirmed count '${unconf}' != 1 (§1.3)"; exit 1; }
        grep -q "NOT read-back confirmed" "$T/warmup-run.log" || {
            echo "ASSERT-FAIL: no honest unconfirmed WARN at window end (§1.3 never silent)"; exit 1; }
        exit 0
    ) > "$out" 2>&1 || rc=$?
    if [[ $rc -eq 0 ]]; then
        ok "warm-up window: rc=0-but-unread delivery SURVIVES in the durable spool (key warmup-run:1:guid_append), 0 confirmed, honestly unconfirmed"
    else
        bad "warm-up window delivery (§7.1)"
        sed 's/^/  /' "$out"
    fi
}

# ---------------------------------------------------------------------------
# §7.2 per-record granularity (N-line batch -> N indexed events)
# ---------------------------------------------------------------------------
scenario_perrecord() {
    local tlog="$T/perrecord-transport.log" sp="$T/perrecord-spool" out="$T/perrecord-out.log" rc=0 i
    rm -f "$tlog" "$out"; rm -rf "$sp"; mkdir -p "$sp"
    # seed the durable batch: 3 envelope records with distinct deterministic
    # keys (run_id:seq:action, §1.2) - exactly what a run window leaves behind.
    for i in 1 2 3; do
        printf '{"time":%s,"host":"h","index":"bucket_roller","source":"bucket-roller","sourcetype":"bucket_roller:cli","event":{"run_id":"perrecord-run","level":"INFO","action":"guid_append","index":"main","bucket":"","guid":"","event_key":"perrecord-run:%s:guid_append","message":"record %s of 3"}}\n' \
            "$(date +%s)" "$i" "$i" >> "$sp/oneshot.ndjson"
    done
    (
        # shellcheck source=/dev/null
        source "$CLI"; trap - ERR EXIT; set +e
        # these vars are consumed by the SOURCED CLI (delivery/drain paths);
        # static analysis cannot see the consumer.
        # shellcheck disable=SC2034
        SPLUNK_USER="$(id -un)"
        # shellcheck disable=SC2034
        SPLUNK_BIN="$T/splunk-stub"
        # shellcheck disable=SC2034
        ONESHOT_SPOOL_DIR="$sp"
        # shellcheck disable=SC2034
        HEC_INDEX="bucket_roller"
        # shellcheck disable=SC2034
        SNAPSHOT_INDEX="bucket_roller_snapshot"
        # shellcheck disable=SC2034
        LOG_FILE="$T/perrecord-run.log"
        # shellcheck disable=SC2034
        RUN_ID="perrecord-run"
        # shellcheck disable=SC2034
        REC_SEQ=0
        # shellcheck disable=SC2034
        DELIVERED_COUNT=0
        # shellcheck disable=SC2034
        SPOOLED_COUNT=0
        DRAINED_COUNT=0
        # shellcheck disable=SC2034
        PENDING_KEYS=()
        # shellcheck disable=SC2034
        PENDING_GROUPS=()
        # shellcheck disable=SC2034
        SESSION_KEY=""
        # shellcheck disable=SC2034
        HEC_URL=""
        # shellcheck disable=SC2034
        HEC_TOKEN=""
        export BUCKET_ROLLER_CONFIRM_RETRIES=1
        export BUCKET_ROLLER_CONFIRM_SEARCH_CMD="$T/confirm-all"   # read-back: all 3 landed
        export BR_TRANSPORT_LOG="$tlog"
        oneshot_spool_drain "$sp/oneshot.ndjson" "bucket_roller" "bucket_roller:cli"
        # --- §7.2/§2.3 assertions: N records -> N single-line deliveries ---
        calls="$(grep -c '^ONESHOT ' "$tlog" 2>/dev/null || echo 0)"
        [[ "$calls" == "3" ]] || {
            echo "ASSERT-FAIL: transport saw $calls add-oneshot call(s), want 3 (one per record, §2.1 - a multi-line file lands as ONE blob event)"; exit 1; }
        single="$(grep -c '^ONESHOT lines=1$' "$tlog")"
        [[ "$single" == "3" ]] || {
            echo "ASSERT-FAIL: only $single/3 calls carried a SINGLE line (D1 blob defect, §2.1)"; exit 1; }
        for i in 1 2 3; do
            grep -q "\"event_key\":\"perrecord-run:$i:guid_append\"" "$tlog" || {
                echo "ASSERT-FAIL: record $i's deterministic key never reached the wire (§2.2)"; exit 1; }
        done
        [[ ! -s "$sp/oneshot.ndjson" ]] || {
            echo "ASSERT-FAIL: spool not emptied after confirmation (§1.4 confirm-before-truncate)"; exit 1; }
        [[ "${DELIVERED_COUNT:-0}" == "3" && "${DRAINED_COUNT:-0}" == "3" ]] || {
            echo "ASSERT-FAIL: DELIVERED=${DELIVERED_COUNT:-?} DRAINED=${DRAINED_COUNT:-?} (want 3/3 CONFIRMED landings, §1.3)"; exit 1; }
        grep -q "re-delivered per-record AND read-back confirmed" "$T/perrecord-run.log" || {
            echo "ASSERT-FAIL: drain log lacks the per-record + confirmed verdict"; exit 1; }
        exit 0
    ) > "$out" 2>&1 || rc=$?
    if [[ $rc -eq 0 ]]; then
        ok "per-record granularity: 3-line spool batch -> 3 single-line deliveries, distinct keys, confirmed-before-truncate (3/3)"
    else
        bad "per-record granularity (§7.2)"
        sed 's/^/  /' "$out"
    fi
}

case "$SCENARIO" in
    warmup)    scenario_warmup ;;
    perrecord) scenario_perrecord ;;
    both)      scenario_warmup; scenario_perrecord ;;
    *) printf 'usage: %s [warmup|perrecord|both] [repo-root]\n' "$0" >&2; exit 2 ;;
esac

printf '\n== delivery v3.1.0 (%s): %d passed, %d failed ==\n' "$SCENARIO" "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]] || exit 1
exit 0
