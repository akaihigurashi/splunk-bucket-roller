#!/usr/bin/env bash
# setup_hec.sh - create the bucket_roller logging index + HEC token via Splunk REST.
#
# Bash + curl only (no python, no jq). Idempotent: checks existing state first.
#
# Documented endpoints used:
#   - Index creation:            POST /data/indexes/<name>
#       (data/indexes POST is documented under introspection endpoints:
#        https://docs.splunk.com/Documentation/Splunk/9.2.1/RESTREF/RESTintrospect)
#   - HEC token creation:        POST /services/data/inputs/http  -d name=<token>
#       (https://docs.splunk.com/Documentation/Splunk/9.3.0/Data/HTTPEventCollectortokenmanagement
#        "Manage HEC token management with cURL"; the creation response contains the
#        generated token value, cf. the Splunk Cloud "Classic non-ACS endpoints" example
#        on https://help.splunk.com/en/splunk-cloud-platform/administer/admin-config-service-manual/10.6/administer-splunk-cloud-platform-using-the-admin-config-service-acs-api/manage-http-event-collector-hec-tokens-in-splunk-cloud-platform)
#   - HEC token listing/check:   GET  /services/data/inputs/http
#   - HEC token index scoping:   the "index"/"indexes" request keys follow the example
#       above. INFERENCE: exact accepted parameter names for index scoping on the
#       /services/data/inputs/http endpoint vary by Splunk version; verify in Splunk Web
#       (Settings > Data > HTTP Event Collector) after running this script.
#
# Usage:
#   sudo -u splunk bin/setup_hec.sh [options]
# Options:
#   -u, --uri URI           Splunk management URI (default: https://localhost:8089)
#   -c, --credentials CRED  admin user:pass (else prompted, hidden input)
#   -i, --index NAME        index to create/use (default: bucket_roller)
#   -n, --token-name NAME   HEC token name (default: same as index name)
#   -k, --insecure          pass -k to curl (self-signed certs)
#   -h, --help              show help
# Env equivalents: BUCKET_ROLLER_MGMT_URI, BUCKET_ROLLER_ADMIN_CREDENTIALS,
#   BUCKET_ROLLER_HEC_INDEX, BUCKET_ROLLER_HEC_TOKEN_NAME.

set -Eeuo pipefail

MGMT_URI="${BUCKET_ROLLER_MGMT_URI:-https://localhost:8089}"
CREDENTIALS="${BUCKET_ROLLER_ADMIN_CREDENTIALS:-}"
HEC_INDEX="${BUCKET_ROLLER_HEC_INDEX:-bucket_roller}"
TOKEN_NAME="${BUCKET_ROLLER_HEC_TOKEN_NAME:-}"
INSECURE=""

usage() {
    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -u|--uri)         [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 2; }; MGMT_URI="$2"; shift ;;
        -c|--credentials) [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 2; }; CREDENTIALS="$2"; shift ;;
        -i|--index)       [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 2; }; HEC_INDEX="$2"; shift ;;
        -n|--token-name)  [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 2; }; TOKEN_NAME="$2"; shift ;;
        -k|--insecure)    INSECURE="-k" ;;
        -h|--help)        usage; exit 0 ;;
        *) echo "ERROR: unknown option '$1'" >&2; exit 2 ;;
    esac
    shift
done

[[ -n "$TOKEN_NAME" ]] || TOKEN_NAME="$HEC_INDEX"

if [[ -z "$CREDENTIALS" ]]; then
    read -r -p "Splunk admin user:pass (input hidden): " -s CREDENTIALS || true
    echo
fi
[[ -n "$CREDENTIALS" ]] || { echo "ERROR: no credentials provided" >&2; exit 1; }

command -v curl >/dev/null 2>&1 || { echo "ERROR: curl is required" >&2; exit 1; }

# curl wrapper: silent, show errors, optional -k, management auth
splunk_curl() {
    # shellcheck disable=SC2086  # INSECURE is intentionally word-split (-k or empty)
    curl -sS $INSECURE -u "$CREDENTIALS" \
        -H 'Accept: application/json' \
        "$@"
}

http_code() {
    # shellcheck disable=SC2086
    curl -o /dev/null -w '%{http_code}' -sS $INSECURE -u "$CREDENTIALS" "$1"
}

echo "== bucket_roller HEC setup =="
echo "management URI: $MGMT_URI"
echo "index:          $HEC_INDEX"
echo "token name:     $TOKEN_NAME"

# --- 1. index ---------------------------------------------------------------
# List existing indexes and check for our name. /data/indexes GET returns all
# indexes (documented introspection endpoint, see header comment).
echo "-- checking index '${HEC_INDEX}'"
idx_json="$(splunk_curl "${MGMT_URI%/}/data/indexes?output_mode=json" || true)"
if printf '%s' "$idx_json" | grep -Eq "\"name\"[[:space:]]*:[[:space:]]*\"${HEC_INDEX}\""; then
    echo "index '${HEC_INDEX}' already exists; skipping creation"
else
    echo "creating index '${HEC_INDEX}' (POST /data/indexes/${HEC_INDEX})"
    create_out="$(splunk_curl -X POST "${MGMT_URI%/}/data/indexes/${HEC_INDEX}" || true)"
    if printf '%s' "$create_out" | grep -qi 'error'; then
        echo "ERROR: index creation failed:" >&2
        printf '%s\n' "$create_out" >&2
        exit 1
    fi
    echo "index '${HEC_INDEX}' created"
fi

# --- 2. HEC token ------------------------------------------------------------
# Check for an existing token with our name.
echo "-- checking HEC token '${TOKEN_NAME}'"
hec_list="$(splunk_curl "${MGMT_URI%/}/services/data/inputs/http?output_mode=json" || true)"
token_exists=0
if printf '%s' "$hec_list" | grep -Eq "\"name\"[[:space:]]*:[[:space:]]*\"${TOKEN_NAME}\""; then
    token_exists=1
fi

if [[ "$token_exists" -eq 1 ]]; then
    echo "token '${TOKEN_NAME}' already exists; attempting to read its value"
    # INFERENCE: whether the token value is readable back via REST depends on the
    # Splunk version; if it is masked here, check $SPLUNK_HOME/etc/apps/splunk_httpinput/local/inputs.conf
    tok_json="$(splunk_curl "${MGMT_URI%/}/services/data/inputs/http/${TOKEN_NAME}?output_mode=json" || true)"
    token_value="$(printf '%s' "$tok_json" | grep -o '"token"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*:[[:space:]]*"//; s/"$//')"
    if [[ -n "$token_value" ]]; then
        echo "existing token value: ${token_value}"
    else
        echo "WARNING: token exists but its value is not retrievable via REST on this"
        echo "         Splunk version. Look in \$SPLUNK_HOME/etc/apps/splunk_httpinput/local/inputs.conf"
        echo "         or delete and re-run this script to generate a fresh token."
    fi
    exit 0
fi

echo "creating HEC token '${TOKEN_NAME}' scoped to index '${HEC_INDEX}'"
# Documented creation call (see header comment). index/indexes params: see INFERENCE note above.
tok_out="$(splunk_curl -X POST "${MGMT_URI%/}/services/data/inputs/http" \
    -d "name=${TOKEN_NAME}" \
    -d "index=${HEC_INDEX}" \
    -d "indexes=${HEC_INDEX}" || true)"

# The creation response contains the generated token value (documented for the
# analogous endpoint; see header comment). Parse it out without jq/python.
token_value="$(printf '%s' "$tok_out" | grep -o '"token"[[:space:]]*[:=][[:space:]]*"[^"]*"' | head -1 | sed 's/.*[:=][[:space:]]*"//; s/"$//')"
if [[ -z "$token_value" ]]; then
    # Fallback: XML responses use <field name="token">VALUE</field>
    token_value="$(printf '%s' "$tok_out" | grep -o '<field name="token">[^<]*</field>' | head -1 | sed 's/<field name="token">//; s|</field>||')"
fi

if [[ -z "$token_value" ]]; then
    echo "ERROR: token creation response did not contain a token value. Raw response:" >&2
    printf '%s\n' "$tok_out" >&2
    exit 1
fi

echo
echo "HEC token created for index '${HEC_INDEX}':"
echo "  ${token_value}"
echo
echo "Configure the CLI with:"
# HEC hint: replace ONLY a trailing :8089 (a host containing "8089" elsewhere
# in the URI must not be mangled).
hec_url_hint="$MGMT_URI"
case "$hec_url_hint" in
    *:8089) hec_url_hint="${hec_url_hint%:8089}:8088" ;;
esac
echo "  --hec-url ${hec_url_hint} --hec-token ${token_value} --hec-index ${HEC_INDEX}"
echo "(HEC listens on port 8088 by default, not 8089 - adjust if your HEC port differs.)"
