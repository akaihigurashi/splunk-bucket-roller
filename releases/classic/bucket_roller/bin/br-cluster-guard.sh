#!/usr/bin/env bash
# br-cluster-guard.sh - SHARED cluster-membership detection + guard messaging.
#
# v2.7.0 (steer 2026-12-10): the CLI, the enqueue path and the brsetup CSC all
# need the SAME answer to "is this instance part of an indexer cluster?". ONE
# implementation, sourced - never executed directly. Sourced by:
#   bin/bucket-roller         (REAL-run guard + --i-know-standalone escape hatch)
#   bin/bucket-roller-enqueue (REAL-job refusal; no override in the queue path)
#   bin/bucket_roller_setup   (brsetup -action cluster_check -> CSV for views)
#
# Detection basis (empirical, akasplunk Splunk 9.2.1 Free, 2026-12-10):
#  * REST GET /services/cluster/master/info?output_mode=json on a NON-clustered
#    Free instance returns:
#      {"messages":[{"type":"ERROR","text":"Requires one of the following
#      license features: MultisiteClustering, UnisiteClustering."}]}
#    -> the license gate is a DEFINITIVE standalone signal: clustering cannot
#       run without a clustering license, so a GUID-suffix migration (whose
#       only purpose is replication to cluster peers) has no purpose here.
#  * A cluster identity in the REST response ("cluster_name" / "master_guid")
#    is the positive clustered signal.
#  * server.conf [clustering] with an operative key (mode= / manager_uri=) is
#    a config-file positive signal (works when REST is unreachable).
#  * Anything else = "unknown": fail-safe. REAL runs refuse on unknown too
#    (CLI escape hatch: --i-know-standalone; dry runs and test mode are
#    unaffected either way).
#
# Test/stub hooks (harness test 48):
#   BUCKET_ROLLER_CLUSTER_PROBE_FILE   canned probe output (skips curl)
#   BUCKET_ROLLER_CLUSTER_REST_BASE    REST base (default https://127.0.0.1:8089)
#   BUCKET_ROLLER_SPLUNK_HOME          home for the server.conf signal
#                                       (default: $SPLUNK_HOME)

# br_detect_cluster_mode -> echoes clustered|standalone|unknown; never fails.
br_detect_cluster_mode() {
    local out="" conf="" home=""
    home="${BUCKET_ROLLER_SPLUNK_HOME:-${SPLUNK_HOME:-}}"
    if [[ -n "${BUCKET_ROLLER_CLUSTER_PROBE_FILE:-}" ]]; then
        if [[ -r "${BUCKET_ROLLER_CLUSTER_PROBE_FILE}" ]]; then
            out="$(cat "${BUCKET_ROLLER_CLUSTER_PROBE_FILE}" 2>/dev/null)" || out=""
        fi
    else
        out="$(curl -sk -m 5 \
            "${BUCKET_ROLLER_CLUSTER_REST_BASE:-https://127.0.0.1:8089}/services/cluster/master/info?output_mode=json" \
            2>/dev/null)" || out=""
    fi
    # 1. definitive negative: clustering license gate (cannot be clustered)
    if [[ "$out" == *"license features"* ]]; then
        printf 'standalone\n'; return 0
    fi
    # 2. positive: cluster identity in the REST response
    if [[ "$out" == *"cluster_name"* || "$out" == *"master_guid"* ]]; then
        printf 'clustered\n'; return 0
    fi
    # 3. config-file positive: [clustering] stanza with an operative key
    conf="${home}/etc/system/local/server.conf"
    if [[ -n "$home" && -r "$conf" ]] \
        && awk '/^[[:space:]]*\[clustering\]/{inf=1; next} /^[[:space:]]*\[/{inf=0} \
                inf && /^[[:space:]]*(mode|manager_uri)[[:space:]]*=/{found=1} \
                END{exit !found}' "$conf" 2>/dev/null; then
        printf 'clustered\n'; return 0
    fi
    # 4. no evidence either way - fail safe
    printf 'unknown\n'
}

# br_cluster_detail MODE -> one line, CSV-safe (NO commas: brsetup emits CSV).
br_cluster_detail() {
    case "$1" in
        clustered)
            printf 'indexer-cluster membership detected; real migrations allowed\n' ;;
        standalone)
            printf 'this instance is not part of an indexer cluster; GUID-suffix migration has no replication purpose here; REAL runs are refused (dry runs and test mode unaffected)\n' ;;
        *)
            printf 'cluster membership could not be determined (REST probe and server.conf inconclusive); REAL runs are refused; CLI escape hatch: --i-know-standalone\n' ;;
    esac
}

# br_cluster_refusal MODE -> actionable refusal text (stderr + log ERROR).
br_cluster_refusal() {
    printf 'cluster guard: refusing a REAL migration run - %s\n' "$(br_cluster_detail "$1")"
    printf '  unaffected paths: test mode (rehearsal) and --dry-run previews.\n'
    printf '  documented CLI-only escape hatch (no UI path): --i-know-standalone\n'
}
