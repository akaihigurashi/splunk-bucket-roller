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

# ----------------------------------------------------------------------------
# v3.1.0 placement leg: NODE ROLE probe + role-managed conf overlay.
#
# Problem (live p1 evidence 2026-12-13, findings §F-PLACEMENT): the placement
# verify stanza's `| rest /services/cluster/master/buckets` subsearch gets
# HTTP 503 ("Cluster manager is not enabled on this node") on cluster MEMBER
# nodes and KILLS THE ENTIRE SEARCH - every */5 cycle leaves splunkd.log
# error noise and ZERO verify_placement records. Only the CM serves that
# endpoint; peers cannot pull master data cross-node (proven dead even with
# identical passwords). Peers CAN read their local /services/cluster/peer/
# buckets (zero-credential; rows carry title=<index>~<localid>~<GUID> +
# search_state/status) - the honest member-side evidence is the cluster
# ACKNOWLEDGMENT, not per-indexer placement.
#
# Locked design: 3 modes, the app self-configures per node:
#   master     (localhost master/buckets -> 200): full placement measurement
#   member     (localhost peer/buckets   -> 200): cluster-ack records only
#   standalone (neither endpoint serves):         both placement variants off
# v3.2.0 CM CENSUS: the [bucket_roller_census] stanza (measured >=2-indexer
# proof from master/buckets - owner hard requirement 3) rides the SAME
# overlay: enabled ONLY on role=master (the CM); members keep placement_ack;
# standalone/unknown keep it disabled=1. Role-detection note (CM recon
# 2026-12-16): an UNAUTH master/buckets probe on the CM answers 401 (auth
# wall) - br_role_probe retries ONCE with a threaded session key (the CLI's
# EXISTING channels); only a confirmed 200 reads as master. Inconclusive =>
# role unknown => overlay UNTOUCHED => census stays disabled=1 (fail-safe).
# The DEFAULT conf ships BOTH placement stanzas disabled=1; this probe +
# br_apply_role_overlay enable exactly the right one via a managed block in
# local/savedsearches.conf (btool-proved: the local overlay wins over the
# default; mechanism proven on a bundle-receiving peer). EVERY call re-probes
# + re-asserts (self-healing - survives bundle redistribution; the peer
# apps/ copy is writable).
#
# Fail-safe (SAME discipline as the membership guard above): an inconclusive
# probe (transport failure, auth wall without a threaded session key) is
# NEVER read as standalone - the role stays "unknown" and the overlay is left
# UNTOUCHED (both placement stanzas keep their disabled=1 defaults; a later
# call re-probes).
#
# Auth convention: local management probes may stay unauth/-sk (documented
# policy - they only READ state; same as br_cluster_probe above and the
# roll-hot-buckets attempt 1). When an operator session key IS threaded
# (SESSION_KEY / BUCKET_ROLLER_AUTH - the CLI's EXISTING channels; NO new
# credential storage) an auth-walled probe retries ONCE with the key via curl
# --config stdin (key never in argv - same discipline as hec_curl_post).
#
# Test/stub hooks (harness tests 85/86; same pattern as the membership hook):
#   BUCKET_ROLLER_ROLE_MASTER_FILE / BUCKET_ROLLER_ROLE_PEER_FILE
#       canned probe answer: line 1 = HTTP code ("" = transport failure),
#       remainder = body. Unset = real curl. The harness exports both as
#       EMPTY files => role unknown everywhere => overlay untouched.
# ----------------------------------------------------------------------------

BR_ROLE_MARK_BEGIN="# >>> bucket_roller:role-managed (do not edit; rewritten by role probe) <<<"
BR_ROLE_MARK_END="# >>> end bucket_roller:role-managed >>>"

# br_role_cfg_escape S -> escape backslash/quote for a curl --config quoted
# string (same discipline as the CLI's hec_cfg_escape; inlined here because
# the guard lib is sourced by consumers that do NOT define it).
br_role_cfg_escape() {
    local s="$1"
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    printf '%s' "$s"
}

# br_role_probe URL [KEY] -> echoes "CODE<TAB>body(200 chars)"; "" code =
# transport failure (curl missing / no answer / timeout). Unauth first; ONE
# keyed retry (curl --config stdin, key never argv) when the answer is an
# auth wall AND a key was threaded. Never fails the caller.
br_role_probe() {
    local url="$1" key="${2:-}" resp="" code="" body="" class=""
    command -v curl >/dev/null 2>&1 || { printf '\t'; return 0; }
    resp="$(curl -sk -m 5 -w $'\n%{http_code}' "$url" 2>/dev/null)" || resp=""
    if [[ -z "$resp" ]]; then
        printf '\t'
        return 0
    fi
    code="${resp##*$'\n'}"
    body="${resp%$'\n'*}"
    class="$(br_classify_probe_body "$body")"
    if [[ ( "$code" == "401" || "$code" == "403" || "$class" == "auth-denied" \
         || "$class" == "html-auth-wall" ) && -n "$key" ]]; then
        resp="$(
            {
                printf 'header = "Authorization: Splunk %s"\n' "$(br_role_cfg_escape "$key")"
            } | curl -sk -m 5 --config - -w $'\n%{http_code}' "$url" 2>/dev/null
        )" || resp=""
        if [[ -n "$resp" ]]; then
            code="${resp##*$'\n'}"
            body="${resp%$'\n'*}"
        fi
    fi
    printf '%s\t%s\n' "$code" "${body:0:200}"
}

# br_role_hook ANSWER_FILE -> echoes "CODE<TAB>body" from the canned file.
# Empty/unreadable file = transport failure ("" code).
br_role_hook() {
    local f="$1" code="" body=""
    if [[ -r "$f" ]]; then
        code="$(head -n1 "$f" 2>/dev/null)" || code=""
        body="$(tail -n +2 "$f" 2>/dev/null | head -c 200)" || body=""
    fi
    printf '%s\t%s\n' "$code" "$body"
}

# br_detect_node_role -> echoes master|member|standalone|unknown (exactly one
# word); sets BR_ROLE_EVIDENCE (CSV-safe lines). Probe chain per the locked
# design: master/buckets FIRST (200 = CM => done, the peer endpoint is not
# probed); otherwise peer/buckets (200 = member). A license-gate body is NEVER
# a positive role signal (definitive standalone evidence, same read as
# br_cluster_probe). Auth wall / transport failure are inconclusive - unknown,
# never standalone (guard precedent: 401 is NOT "not clustered").
br_detect_node_role() {
    local base="${BUCKET_ROLLER_CLUSTER_REST_BASE:-https://127.0.0.1:8089}"
    local key="${BR_ROLE_SESSION_KEY:-${SESSION_KEY:-${BUCKET_ROLLER_AUTH:-}}}"
    local m_ans="" p_ans="" m_code="" m_body="" p_code="" p_body=""
    local m_pos=0 p_pos=0 m_wall=0 p_wall=0 role="" e
    BR_ROLE_EVIDENCE=()

    # -- probe 1: master/buckets (the CM endpoint) ---------------------------
    if [[ -n "${BUCKET_ROLLER_ROLE_MASTER_FILE:-}" ]]; then
        m_ans="$(br_role_hook "${BUCKET_ROLLER_ROLE_MASTER_FILE}")"
        BR_ROLE_EVIDENCE+=("$(br_csv_safe "master probe: file-hook ${BUCKET_ROLLER_ROLE_MASTER_FILE}")")
    else
        m_ans="$(br_role_probe "$base/services/cluster/master/buckets?output_mode=json&count=1" "$key")"
    fi
    m_code="${m_ans%%$'\t'*}"; m_body="${m_ans#*$'\t'}"
    [[ "$m_code" == "200" && "$(br_classify_probe_body "$m_body")" != "license-standalone" ]] && m_pos=1
    [[ "$m_code" == "401" || "$m_code" == "403" ]] && m_wall=1
    BR_ROLE_EVIDENCE+=("$(br_csv_safe "master/buckets: http=${m_code:-<no answer>} body=${m_body:0:120}")")

    # -- probe 2: peer/buckets - ONLY on the fallback chain (master not 200) --
    if [[ $m_pos -eq 1 ]]; then
        p_code="skipped"; p_body=""
        BR_ROLE_EVIDENCE+=("$(br_csv_safe "peer probe: skipped (master/buckets served 200)")")
    elif [[ -n "${BUCKET_ROLLER_ROLE_PEER_FILE:-}" ]]; then
        p_ans="$(br_role_hook "${BUCKET_ROLLER_ROLE_PEER_FILE}")"
        p_code="${p_ans%%$'\t'*}"; p_body="${p_ans#*$'\t'}"
        BR_ROLE_EVIDENCE+=("$(br_csv_safe "peer probe: file-hook ${BUCKET_ROLLER_ROLE_PEER_FILE}")")
    else
        p_ans="$(br_role_probe "$base/services/cluster/peer/buckets?output_mode=json&count=1" "$key")"
        p_code="${p_ans%%$'\t'*}"; p_body="${p_ans#*$'\t'}"
    fi
    BR_ROLE_EVIDENCE+=("$(br_csv_safe "peer/buckets: http=${p_code:-<no answer>} body=${p_body:0:120}")")
    if [[ $m_pos -eq 0 ]]; then
        [[ "$p_code" == "200" && "$(br_classify_probe_body "$p_body")" != "license-standalone" ]] && p_pos=1
        [[ "$p_code" == "401" || "$p_code" == "403" ]] && p_wall=1
    fi

    if [[ $m_pos -eq 1 ]]; then
        role="master"
    elif [[ $p_pos -eq 1 ]]; then
        role="member"
    elif [[ $m_wall -eq 1 || $p_wall -eq 1 ]]; then
        role="unknown"
    elif [[ -z "$m_code" || -z "$p_code" ]]; then
        role="unknown"
    else
        role="standalone"
    fi
    BR_ROLE_EVIDENCE+=("$(br_csv_safe "verdict: master=${m_code:-none} peer=${p_code:-none} => ${role}")")
    printf '%s\n' "$role"
    return 0
}

# br_apply_role_overlay ROLE -> writes/refreshes the role-managed block in
# $home/etc/apps/bucket_roller/local/savedsearches.conf (home = the SAME env
# chain as br_cluster_probe). Echoes ONE summary line; rc 0 = written or
# unchanged, rc 1 = failure (the summary line says why). Read-modify-write:
# foreign content OUTSIDE a complete begin->end marker pair is preserved
# byte-for-byte; the block is rewritten ONLY when the content differs (no
# conf churn). An orphan begin marker (begin with no end) is NOT inert: the
# extractor below opens the block ON the begin line and swallows EVERY line
# after it until an end marker or EOF - swallowed lines are DISCARDED, not
# preserved as foreign. The writer never emits orphan markers (its block
# template is always a complete begin->end pair), so this is a pathological
# manual-corruption edge only; deliberately left as-is. Role -> disabled mapping
# (locked; v3.2.0 adds the census stanza): master=(placement 0, ack 1, census 0);
# member=(placement 1, ack 0, census 1); standalone=(1, 1, 1). The census
# ([bucket_roller_census], v3.2.0 CM census = measured >=2-indexer proof) rides
# the SAME overlay: enabled ONLY where master/buckets serves 200 (role=master =
# the CM - the census is the CM-position supplement); members keep placement_ack
# (today's behavior); standalone/unknown keep it disabled=1.
br_apply_role_overlay() {
    local role="${1:-}" home="" dir="" overlay="" tmp="" old="" foreign="" new="" block=""
    local pl=0 ack=0 cen=0
    case "$role" in
        master)     pl=0; ack=1; cen=0 ;;
        member)     pl=1; ack=0; cen=1 ;;
        standalone) pl=1; ack=1; cen=1 ;;
        *) printf 'apply failed: unknown role "%s"\n' "$role"; return 1 ;;
    esac
    home="${BUCKET_ROLLER_SPLUNK_HOME:-${SPLUNK_HOME:-}}"
    if [[ -z "$home" ]]; then
        printf 'apply failed: no splunk home resolved (BUCKET_ROLLER_SPLUNK_HOME/SPLUNK_HOME empty)\n'
        return 1
    fi
    dir="$home/etc/apps/bucket_roller/local"
    overlay="$dir/savedsearches.conf"
    if ! mkdir -p "$dir" 2>/dev/null; then
        printf 'apply failed: cannot create %s\n' "$dir"
        return 1
    fi
    old=""
    [[ -f "$overlay" ]] && old="$(cat "$overlay" 2>/dev/null)" || old=""
    # foreign content: every line OUTSIDE a complete marker pair. NB an orphan
    # begin marker (no end) sets inb=1 and swallows/discards everything after
    # it - see the contract comment above; writer never emits orphans.
    foreign="$(printf '%s' "$old" | awk -v b="$BR_ROLE_MARK_BEGIN" -v e="$BR_ROLE_MARK_END" '
        index($0, b) { inb=1; next }
        inb { if (index($0, e)) inb=0; next }
        { print }')"
    block="$(printf '%s\n[bucket_roller_verification_placement]\ndisabled = %s\n[bucket_roller_verification_placement_ack]\ndisabled = %s\n[bucket_roller_census]\ndisabled = %s\n%s\n' \
        "$BR_ROLE_MARK_BEGIN" "$pl" "$ack" "$cen" "$BR_ROLE_MARK_END")"
    new="$block"
    if [[ -n "$foreign" ]]; then
        new="${foreign%$'\n'}"$'\n'"$block"
    fi
    # idempotency: compare with trailing-newline normalization ($() strips the
    # file's trailing \n; the block always ends with one - a raw compare would
    # rewrite on every call = conf churn, which this writer must never cause).
    if [[ "${old%$'\n'}" == "${new%$'\n'}" ]]; then
        printf 'unchanged (role-managed block already current for role=%s)\n' "$role"
        return 0
    fi
    tmp="$(mktemp "$dir/.savedsearches.conf.role.XXXXXX" 2>/dev/null)" || {
        printf 'apply failed: cannot create temp file in %s\n' "$dir"
        return 1
    }
    if ! printf '%s' "$new" > "$tmp" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null || true
        printf 'apply failed: cannot write %s\n' "$tmp"
        return 1
    fi
    chmod 0644 "$tmp" 2>/dev/null || true
    # root-run discipline (v2.4.0 auto-chown mirror, best effort): the app runs
    # as the splunk user; a root-created overlay must stay readable/writable
    # for it. Never fatal.
    if [[ "$(id -u)" -eq 0 ]] && command -v chown >/dev/null 2>&1; then
        chown "${SPLUNK_USER:-splunk}" "$tmp" 2>/dev/null || true
    fi
    if ! mv -f "$tmp" "$overlay" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null || true
        printf 'apply failed: cannot move temp file onto %s\n' "$overlay"
        return 1
    fi
    printf 'wrote role-managed block (placement disabled=%s; ack disabled=%s; census disabled=%s) for role=%s\n' "$pl" "$ack" "$cen" "$role"
    return 0
}

# br_role_self_configure -> the ONE call every consumer uses (CLI entry,
# worker cycle, br_api dispatch): detect + apply. Stdout: line 1 = the role
# word; line 2 = ONE summary/evidence line. rc 0 = ok (INCLUDING the
# unknown fail-safe: overlay untouched), rc 1 = overlay-write failure (the
# summary line says why; consumers WARN, never abort).
br_role_self_configure() {
    local role="" summary="" rc=0 e out=""
    role="$(br_detect_node_role)"
    if [[ "$role" == "unknown" ]]; then
        out=""
        for e in "${BR_ROLE_EVIDENCE[@]}"; do
            out="${out:+$out; }$e"
        done
        printf 'unknown\n'
        printf 'probe inconclusive (%s) - role-managed overlay UNTOUCHED (fail-safe); placement + census stanzas keep their conf defaults (disabled=1)\n' "${out:-no evidence}"
        return 0
    fi
    summary="$(br_apply_role_overlay "$role")" || rc=1
    printf '%s\n%s\n' "$role" "$summary"
    return "$rc"
}
