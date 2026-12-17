#!/bin/bash
 
# Color definitions
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Color
 
LOG_FILE="/var/log/bucket_roller.log"
 
log() {
    local level="$1"
    shift
    local msg="$*"
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    # To console (with colors if you want)
    echo -e "${CYAN}[$ts] [$level]${NC} $msg"
    # To log file (no color codes)
    echo "[$ts] [$level] $msg" >> "$LOG_FILE"
}
 
# Ensure log file directory exists
mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE" 2>/dev/null || {
    echo "ERROR: Cannot write to $LOG_FILE" >&2
    exit 1
}
 
# Check for root privileges
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}${BOLD}Error:${NC} This script must be run as root (use ${YELLOW}sudo${NC} or log in as root)."
    exit 1
fi
 
SPLUNK_HOME="/opt/splunk"
SPLUNK_DB="$SPLUNK_HOME/var/lib/splunk"
SPLUNK_BIN="$SPLUNK_HOME/bin/splunk"
SPLUNK_USER="splunk"
SPLUNK_GROUP="splunk"
 
# Run a Splunk command as the splunk user
run_splunk() {
    su - "$SPLUNK_USER" -c "$SPLUNK_BIN $*"
}
 
# Get Splunk server GUID from instance.cfg
get_guid() {
    grep -E '^[[:space:]]*guid[[:space:]]*=' "$SPLUNK_HOME/etc/instance.cfg" | awk -F= '{print $2}' | tr -d '[:space:]'
}
 
# List indexes where at least one bucket in db/ does NOT have a GUID
 
list_nonclustered_indexes() {
    exclude="$*"
    for idx_path in "$SPLUNK_DB"/*; do
        idx=$(basename "$idx_path")
        [ ! -d "$idx_path/db" ] && continue
        case " $exclude " in
            *" $idx "*) continue ;;
        esac
        found=0
        for bucket in "$idx_path"/db/*; do
            [ ! -d "$bucket" ] && continue
            bucket_name=$(basename "$bucket")
            case "$bucket_name" in
                db_*|rb_*|tb_*)
                    # Print the actual command with variables expanded
                    #echo "DEBUG: echo \"$bucket_name\" | grep -Eq '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'"
                    # Check for any valid GUID anywhere in the name
                    if echo "$bucket_name" | grep -Eqv '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'; then
                        found=1
                        break
                    else
                        :
                    fi
                    ;;
            esac
        done
        if [ "$found" -eq 1 ]; then
            printf "%s\n" "$idx"
        fi
    done
}
 
list_nonclustered_indexes_cold() {
    exclude="$*"
    for idx_path in "$SPLUNK_DB"/*; do
        idx=$(basename "$idx_path")
        [ ! -d "$idx_path/colddb" ] && continue
        case " $exclude " in
            *" $idx "*) continue ;;
        esac
        found=0
        for bucket in "$idx_path"/colddb/*; do
            [ ! -d "$bucket" ] && continue
            bucket_name=$(basename "$bucket")
            case "$bucket_name" in
                db_*|rb_*|tb_*)
                    # Print the actual command with variables expanded
                    #echo "DEBUG: echo \"$bucket_name\" | grep -Eq '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'"
                    # Check for any valid GUID anywhere in the name
                    if echo "$bucket_name" | grep -Eqv '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'; then
                        found=1
                        break
                    else
                        :
                    fi
                    ;;
            esac
        done
        if [ "$found" -eq 1 ]; then
            printf "%s\n" "$idx"
        fi
    done
}
 
# Roll hot buckets to warm
roll_hot_buckets() {
    local index="$1"
    selindex="$1"
    singlePath="$SPLUNK_DB/$index/db "
    echo "singlepath variable: $singlePath"
    findIdxPath+=$singlePath
    echo "findIdxPathvariable: $findIdxPath"
    run_splunk "_internal call /data/indexes/$index/roll-hot-buckets -method POST"
    echo "Rolling Bucket $1..."
    sleep 4
}
 
 
# Append GUID to buckets
append_guid_to_buckets() {
    local index="$1"
    local guid="$2"
    local idx_path="$SPLUNK_DB/$index/db"
    shopt -s nullglob
    for bucket in "$idx_path"/*; do
        [[ ! -d "$bucket" ]] && continue
        bucket_name=$(basename "$bucket")   
        # Only operate on db_*, rb_*, tb_* (not hot buckets)
        if [[ "$bucket_name" == db_* || "$bucket_name" == rb_* || "$bucket_name" == tb_* ]]; then
            # Only append if the name does NOT already end with _<guid>
            if [[ ! "$bucket_name" =~ _$guid$ ]]; then
                mv "$bucket" "${bucket}_$guid"
            fi
        fi
    done
    shopt -u nullglob
}
 
# Microwave cold buckets
microwave_cold() {
    local index="$1"
    local guid="$2"
    local idx_cold_path="$SPLUNK_DB/$index/colddb"
    local idx_path="$SPLUNK_DB/$index/db"
 
    shopt -s extglob
 
    find "$idx_cold_path" -maxdepth 1 -type d -name 'db_*' -regextype posix-extended ! -regex '.*/db_.*_[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$' -exec mv {} "$idx_path" \;
}
 
count_legacy_buckets() {
    local total=0
    for idx in "$@"; do
        count=$(find "$SPLUNK_DB/$idx/db/" -mindepth 1 -maxdepth 1 -type d \( -name 'db_*' -o -name 'rb_*' -o -name 'tb_*' \) 2>/dev/null | while read -r bucket; do
            bucket_name=$(basename "$bucket")
            case "$bucket_name" in
                db_*|rb_*|tb_*)
                    suffix="${bucket_name##*_}"
                    echo "$suffix" | grep -Eq '^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$' && continue
                    echo "$bucket_name"
                    ;;
            esac
        done | wc -l)
        total=$((total + count))
    done
    echo "$total"
}
 
 
print_legacy_count_and_monitor_cmd() {
    local total="$1"
    shift
    echo $findIdxPath
    echo "Total legacy buckets before migration: $total"
    echo
    echo "To monitor replicated buckets with GUID $guid, run this command on a cluster peer:"
    echo
    echo "=============================================="
    echo "TARGET=$total; BARLEN=20; while true; do COUNT=\$(sudo find $findIdxPath -maxdepth 1 -type d -name '*$guid' 2>/dev/null | wc -l); FILLED=\$(( COUNT * BARLEN / TARGET )); EMPTY=\$(( BARLEN - FILLED )); BAR=\"\$(printf '%0.s#' \$(seq 1 \$FILLED))\$(printf '%0.s-' \$(seq 1 \$EMPTY))\"; PERCENT=\$(( 100 * COUNT / TARGET )); printf \"\rReplicated: %d/%d [%s] %d%%\" \"\$COUNT\" \"\$TARGET\" \"\$BAR\" \"\$PERCENT\"; [ \"\$COUNT\" -ge \"\$TARGET\" ] && echo -e \"\nDone!\" && break; sleep 5; done"
    echo "=============================================="
    echo
    echo "Alternatively run following SPL on the Searchhead-Cluster to track non-replicated buckets:"
    echo
    echo "=============================================="
    echo "| dbinspect index=t_plx_tl"
    echo "| stats dc(splunk_server) AS indexer_count values(splunk_server) AS indexers values(index) AS indexes values(path) AS paths BY bucketId"
    echo "| where indexer_count = 2"
    echo "=============================================="
}
 
# Pretty header
print_header() {
    echo -e "${CYAN}${BOLD}"
    echo "=============================================="
    echo "   Splunk Hot-to-Warm & GUID Append Utility   "
    echo "=============================================="
    echo -e "${NC}"
}
 
# Main
print_header
echo -e "${YELLOW}${BOLD}WARNING:${NC} This script will ${RED}roll hot buckets to warm${NC} for selected indexes and ${RED}shut down Splunk${NC}."
read -p "$(echo -e "${YELLOW}Type '${BOLD}yes${NC}${YELLOW}' to continue: ${NC}")" confirm
[[ "$confirm" != "yes" ]] && { echo -e "${RED}Aborted.${NC}"; exit 1; }
 
declare -a selected_indexes
multi_mode=0
 
if [[ "$1" == -[mM]* || "$1" == --[mM]* ]]; then
    multi_mode=1
fi
 
while :; do
    echo -e "${GREEN}Non-clustered indexes:${NC}"
    always_exclude=(_internaldb audit _metrics _introspection _configtracker _telemetry)
    mapfile -t idx_list < <(list_nonclustered_indexes "${selected_indexes[@]}" "${always_exclude[@]}")
    if [[ ${#idx_list[@]} -eq 0 ]]; then
        mapfile -t idx_list < <(list_nonclustered_indexes_cold "${selected_indexes[@]}" "${always_exclude[@]}")
        if [[ ${#idx_list[@]} -eq 0 ]]; then
            echo -e "${YELLOW}No more non-clustered indexes found.${NC}"
            break
        fi
    fi
    for i in "${!idx_list[@]}"; do
        echo -e "${BOLD}$((i+1))${NC})${CYAN}${idx_list[$i]}${NC}"
    done
    echo -e "${YELLOW}Enter the ${BOLD}number${NC}${YELLOW} or ${BOLD}full name${NC}${YELLOW} of the index to process.${NC}"
    echo -e "${YELLOW}Enter ${BOLD}0${NC}${YELLOW} or '${BOLD}accept${NC}${YELLOW}' to proceed.${NC}"
    read -p "$(echo -e "${CYAN}Selection: ${NC}")" sel
    if [[ "$sel" == "0" || "$sel" == "accept" ]]; then
        break
    fi
    # Check if input is a number
    if [[ "$sel" =~ ^[0-9]+$ ]]; then
        idx_num=$((sel-1))
        if [[ $idx_num -ge 0 && $idx_num -lt ${#idx_list[@]} ]]; then
            selected_indexes+=("${idx_list[$idx_num]}")
            echo -e "${GREEN}Added index: ${BOLD}${idx_list[$idx_num]}${NC}"
        else
            echo -e "${RED}Invalid number. Try again.${NC}"
            continue
        fi
    else
        # Check if input matches an index name
        found=0
        for idx in "${idx_list[@]}"; do
            if [[ "$sel" == "$idx" ]]; then
                selected_indexes+=("$idx")
                echo -e "${GREEN}Added index: ${BOLD}$idx${NC}"
                found=1
                break
            fi
        done
        if [[ $found -eq 0 ]]; then
            echo -e "${RED}Invalid index name. Try again.${NC}"
            continue
        fi
    fi
    # In single mode, process immediately
    if [[ $multi_mode -eq 0 ]]; then
        break
    fi
done
 
if [[ ${#selected_indexes[@]} -eq 0 ]]; then
    echo -e "${YELLOW}No indexes selected. Exiting.${NC}"
    exit 0
fi
 
echo -e "${CYAN}Rolling hot buckets for selected indexes...${NC}"
echo -e "${CYAN}Shutting down Splunk...${NC}"
for idx in "${selected_indexes[@]}"; do
    roll_hot_buckets "$idx"
    microwave_cold "$idx"
    prevcount=$(count_legacy_buckets $idx)
    buckcount=$(($buckcount+$prevcount))
done
 
echo -e "${CYAN}Shutting down Splunk...${NC}"
run_splunk "stop"
 
guid=$(get_guid)
if [[ -z "$guid" ]]; then
    echo -e "${RED}Could not determine Splunk server GUID.${NC}"
    exit 1
fi
 
for idx in "${selected_indexes[@]}"; do
    echo -e "${CYAN}Appending GUID to buckets in index: ${BOLD}$idx${NC}"
    append_guid_to_buckets "$idx" "$guid"
    chown -R $SPLUNK_USER:$SPLUNK_GROUP "$SPLUNK_DB/$idx"
    echo -e "${GREEN}Processed index: ${BOLD}$idx${NC}"
done
 
echo -e "${GREEN}${BOLD}Processing complete.${NC}"
echo -e "${CYAN}Starting Splunk...${NC}"
run_splunk "start"
 
print_legacy_count_and_monitor_cmd $buckcount $selindex
 
echo -e "${GREEN}${BOLD}All done!${NC} 🚀"