#!/usr/bin/env bash
# br-cluster-guard.sh - SHARED cluster-membership detection + guard messaging.
#
# v2.7.0 (steer 2026-12-10): the CLI, the enqueue path and the brsetup CSC all
# need the SAME answer to "is this instance part of an indexer cluster?". ONE
# implementation, sourced - never executed directly. Sourced by:
#   bin/bucket-roller         (REAL-run guard + --i-know-standalone escape hatch)
#   bin/bucket-roller-enqueue (REAL-job refusal; queue path: force=true is the
#   operator bypass - v3.0.3)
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
# v3.0.3 (user report, Splunk 9.4.16: "the guard doesnt work ... rest probe and
# server.conf inconclusive"): EVIDENCE-FIRST detection. The verdict is unchanged
# (never guess clustered), but every detection now also builds a CSV-safe
# evidence chain so ONE read explains WHY a box landed where it did:
#   1. REST probe: HTTP status + classifier. An auth wall (401/403, login
#      HTML, "Not authorized") is explicitly "inconclusive: authentication
#      required" - NEVER misread as standalone (the old code fell through to
#      unknown with zero diagnosis).
#   2. server.conf scan: system/local AND system/default (per-file verdict).
#   3. CLI-observable signal when REST+conf are inconclusive:
#      "$SPLUNK_HOME/bin/splunk btool server list clustering" - read-only,
#      needs NO credentials (runs as the splunk user), merges local+default.
#      Authenticated REST is NOT attempted: 9.x offers no host-local unauth
#      trust for /services/cluster, and storing creds is out of scope - that
#      path stays an evidence-rich inconclusive.
#
# Test/stub hooks (harness test 48):
#   BUCKET_ROLLER_CLUSTER_PROBE_FILE   canned probe output (skips curl)
#   BUCKET_ROLLER_CLUSTER_REST_BASE    REST base (default https://127.0.0.1:8089)
#   BUCKET_ROLLER_SPLUNK_HOME          home for the server.conf signal
#                                       (default: $SPLUNK_HOME)

# br_classify_probe_body BODY -> license-standalone | clustered | auth-denied |
#                                html-auth-wall | json-other | non-json | empty
br_classify_probe_body() {
    local b="$1"
    [[ -z "${b//[[:space:]]/}" ]] && { printf 'empty\n'; return 0; }
    if [[ "$b" == *"license features"* ]]; then
        printf 'license-standalone\n'; return 0
    fi
    if [[ "$b" == *"cluster_name"* || "$b" == *"master_guid"* ]]; then
        printf 'clustered\n'; return 0
    fi
    if [[ "$b" == *"Not authorized"* || "$b" == *"Unauthorized"* \
        || "$b" == *"authentication"* || "$b" == *"login.html"* ]]; then
        printf 'auth-denied\n'; return 0
    fi
    if [[ "$b" == *"<html"* || "$b" == *"<HTML"* || "$b" == *"<!DOCTYPE"* \
        || "$b" == *"<!doctype"* || "$b" == *"<title>"* || "$b" == *"<TITLE>"* ]]; then
        printf 'html-auth-wall\n'; return 0
    fi
    if [[ "$b" == *"{"* || "$b" == *"["* ]]; then
        printf 'json-other\n'; return 0
    fi
    printf 'non-json\n'
}

# br_csv_safe TEXT -> comma-free, newline-free single line (CSV column-safe)
br_csv_safe() {
    printf '%s' "$1" | tr ',\n' ';  ' | tr -s ' '
}

# br_conf_signal FILE -> "readable=<yes/no> keys=<none|mode manager_uri ...>" (never fails)
# v3.0.3: operative key set widened to the DOCUMENTED [clustering] variants
# (Splunk 9.2/9.3/9.4 indexer-cluster docs + `splunk edit cluster-config`):
# mode, manager_uri, master_uri (legacy spelling in the wild), pass4SymmKey.
# v3.0.4 SECURITY: emit KEY NAMES ONLY - everything from '=' onward is
# stripped. pass4SymmKey is cluster symmetric-key material and MUST NEVER
# reach evidence/UI/log (the corporate screenshot showed the full "$7$..."
# value printed by the old whole-line awk). Verdict logic unchanged: the key
# NAME's presence is still the positive signal.
br_conf_signal() {
    local f="$1" keys=""
    if [[ ! -r "$f" ]]; then
        printf 'readable=no keys=-'
        return 0
    fi
    keys="$(awk '/^[[:space:]]*\[clustering\]/{inf=1; next} /^[[:space:]]*\[/{inf=0} \
        inf && /^[[:space:]]*(mode|manager_uri|master_uri|pass4SymmKey)[[:space:]]*=/{ \
            sub(/^[[:space:]]*/,""); sub(/[[:space:]]*=.*$/,""); print }' \
        "$f" 2>/dev/null | head -4 | tr '\n' ' ')"
    printf 'readable=yes keys=%s' "${keys:-none}"
}

# br_cluster_probe -> sets BR_MODE + BR_EVIDENCE (array, CSV-safe lines).
# One pass, three signals, verdict unchanged: clustered only on positive
# evidence; everything inconclusive stays unknown (fail-safe, never a guess).
br_cluster_probe() {
    local home="${BUCKET_ROLLER_SPLUNK_HOME:-${SPLUNK_HOME:-}}"
    local url="${BUCKET_ROLLER_CLUSTER_REST_BASE:-https://127.0.0.1:8089}/services/cluster/master/info?output_mode=json"
    BR_MODE="unknown"
    BR_EVIDENCE=()
    local body="" code="" class="" positive=0 conf_note="" f
    local -a conf_files=()

    # -- signal 1: REST probe -----------------------------------------------
    if [[ -n "${BUCKET_ROLLER_CLUSTER_PROBE_FILE:-}" ]]; then
        if [[ -r "${BUCKET_ROLLER_CLUSTER_PROBE_FILE}" ]]; then
            body="$(cat "${BUCKET_ROLLER_CLUSTER_PROBE_FILE}" 2>/dev/null)" || body=""
        fi
        code="file-hook"
    else
        local resp=""
        resp="$(curl -sk -m 5 -w $'\n%{http_code}' "$url" 2>/dev/null)" || resp=""
        if [[ -z "$resp" ]]; then
            code="unreachable"; body=""
        else
            code="${resp##*$'\n'}"; body="${resp%$'\n'*}"
        fi
    fi
    class="$(br_classify_probe_body "$body")"
    BR_EVIDENCE+=("$(br_csv_safe "probe: http=${code} class=${class} body=${body:0:200}")")
    case "$class" in
        license-standalone) BR_MODE="standalone"; positive=1 ;;
        clustered)          BR_MODE="clustered"; positive=1 ;;
        auth-denied|html-auth-wall)
            BR_EVIDENCE+=("$(br_csv_safe "probe inconclusive: authentication required - NOT read as standalone")") ;;
    esac

    # -- signal 2: server.conf, system/local THEN system/default -------------
    if [[ "$positive" -eq 0 && -n "$home" ]]; then
        conf_files=("$home/etc/system/local/server.conf" "$home/etc/system/default/server.conf")
        for f in "${conf_files[@]}"; do
            conf_note="$(br_conf_signal "$f")"
            BR_EVIDENCE+=("$(br_csv_safe "conf $f: $conf_note")")
            if [[ "$conf_note" == *"keys=none"* || "$conf_note" == *"readable=no"* ]]; then
                continue
            fi
            BR_MODE="clustered"; positive=1
            BR_EVIDENCE+=("$(br_csv_safe "config positive: operative [clustering] key found")")
            break
        done
    fi

    # -- signal 3: CLI-observable btool (no creds needed) --------------------
    if [[ "$positive" -eq 0 && -n "$home" && -x "$home/bin/splunk" ]]; then
        local bt="" keys=""
        if command -v timeout >/dev/null 2>&1; then
            bt="$(timeout 8 "$home/bin/splunk" btool server list clustering 2>/dev/null)" || bt=""
        else
            bt="$("$home/bin/splunk" btool server list clustering 2>/dev/null)" || bt=""
        fi
        if [[ -z "$bt" ]]; then
            BR_EVIDENCE+=("btool: no [clustering] keys (or btool unavailable) - inconclusive")
        else
            # v3.0.4 SECURITY: KEY NAMES ONLY (strip "= ..." values - the
            # merged btool output can carry pass4SymmKey material).
            keys="$(printf '%s\n' "$bt" | grep -v '^[[:space:]]*#' \
                | awk '/^[[:space:]]*(mode|manager_uri|master_uri|pass4SymmKey)[[:space:]]*=/{ \
                    sub(/^[[:space:]]*/,""); sub(/[[:space:]]*=.*$/,""); print }' \
                | head -4 | tr '\n' ' ')"
            if [[ -n "$keys" ]]; then
                BR_EVIDENCE+=("$(br_csv_safe "btool: operative [clustering] keys in merged conf: $keys")")
                BR_MODE="clustered"; positive=1
            else
                BR_EVIDENCE+=("btool: ran but no operative [clustering] keys - inconclusive")
            fi
        fi
    fi

    # -- chain summary --------------------------------------------------------
    BR_EVIDENCE+=("$(br_csv_safe "verdict-chain: probe=${class:-none} conf-scanned=${#conf_files[@]} positive=${positive} => ${BR_MODE}")")
    return 0
}

# br_detect_cluster_mode -> echoes clustered|standalone|unknown; never fails.
br_detect_cluster_mode() {
    br_cluster_probe
    printf '%s\n' "$BR_MODE"
}

# br_cluster_report -> FIRST line: mode; remaining lines: CSV-safe evidence.
# One source/subprocess gives consumers both (br_api._guard, brsetup).
br_cluster_report() {
    br_detect_cluster_mode
    local e
    for e in "${BR_EVIDENCE[@]}"; do
        printf '%s\n' "$e"
    done
}

# br_cluster_detail MODE -> one line, CSV-safe (NO commas: brsetup emits CSV).
# v3.0.3 (operator decision): the machine MUST be clustered to run by default;
# --force (CLI) / force=true (queue+API+UI) is the explicit bypass for ANY
# verdict. --i-know-standalone stays the legacy standalone hatch.
br_cluster_detail() {
    case "$1" in
        clustered)
            printf 'indexer-cluster membership detected; real migrations allowed\n' ;;
        standalone)
            printf 'this instance is not part of an indexer cluster; GUID-suffix migration has no replication purpose here; REAL runs are refused (dry runs and test mode unaffected); CLI escape hatch: --i-know-standalone\n' ;;
        *)
            printf 'cluster membership could not be determined (REST probe and server.conf inconclusive); REAL runs are refused; run brsetup -action cluster_check for the full evidence chain; bypasses: --force (any verdict) or --i-know-standalone (standalone verdicts)\n' ;;
    esac
}

# br_cluster_refusal MODE -> actionable refusal text (stderr + log ERROR).
# Evidence lines from the SAME process's last br_cluster_probe are appended
# when available (CLI/enqueue probe once, then refuse - no second probe).
br_cluster_refusal() {
    printf 'cluster guard: refusing a REAL migration run - %s\n' "$(br_cluster_detail "$1")"
    printf '  unaffected paths: test mode (rehearsal) and --dry-run previews.\n'
    printf '  documented CLI-only escape hatch (no UI path): --i-know-standalone\n'
    local e
    if [[ "${BR_EVIDENCE[*]:-}" != "" ]]; then
        printf '  evidence:\n'
        for e in "${BR_EVIDENCE[@]}"; do
            printf '    %s\n' "$e"
        done
    fi
}
