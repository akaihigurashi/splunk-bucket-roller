#!/usr/bin/env bash
# br-splunk-home.sh - SHARED Splunk base-dir resolution (v3.0.3).
#
# ONE implementation, sourced - never executed directly (same pattern as
# br-cluster-guard.sh). Sourced by: bin/bucket-roller (CLI), bin/
# bucket-roller-worker, bin/bucket_roller_setup, and read by br_api.py (which
# shells out to it for the guard subprocess). Reason (user defect): the app
# must NOT assume /opt/splunk - a wrong/empty home makes the cluster guard's
# conf scan + btool signal look in the wrong place and land on "unknown"
# even on a genuinely clustered instance.
#
# Precedence (each candidate VALIDATED: etc/instance.cfg + bin/splunk):
#   1. explicit override argument (flag/config - caller's decision)
#   2. env BUCKET_ROLLER_SPLUNK_HOME
#   3. env SPLUNK_HOME
#   4. APP-RELATIVE: <app dir>/../../.. (correct for ANY install location;
#      the app lives in <home>/etc/apps/bucket_roller)
#   5. running splunkd: /proc/<pid>/exe
#   6. /opt/splunk
#   7. /opt/splunkforwarder
#   8. $HOME/splunk
# Invalid candidates are skipped, not fatal. Nothing validated => rc 1 with
# the tried-list on stderr (never a silent guess).

# br_validate_splunk_home DIR -> 0 when DIR looks like a Splunk base dir.
br_validate_splunk_home() {
    local d="$1"
    [[ -n "$d" && -f "$d/etc/instance.cfg" && -x "$d/bin/splunk" ]]
}

# br_splunkd_owner -> echoes "<user> <group>" of the RUNNING splunkd process;
# rc 1 when no splunkd is found (callers fall back, never guess). v3.0.4
# corporate-defect fix: deployments where the Splunk service user is NOT
# literally "splunk" (e.g. "rcas" on 9.4.16 clusters) need the REAL process
# owner for su/chown/stray logic - same discovery basis as the /proc/<pid>/exe
# candidate in br_resolve_splunk_home below.
br_splunkd_owner() {
    local pid user group
    # v3.0.4: the process name is "splunkd" (lowercase). A case-sensitive
    # `pgrep -f Splunkd` NEVER matches the real process (the corporate-user's
    # 9.4.16 log read "no running Splunkd process found" while Splunk was up)
    # - one shared discovery, lowercase, never a capital-S guess.
    pid="$(pgrep -x splunkd 2>/dev/null | head -1 || true)"   # rc 1 when none
    [[ -n "$pid" ]] || return 1
    user="$(ps -o user= -p "$pid" 2>/dev/null | tr -d '[:space:]')"
    [[ -n "$user" ]] || return 1
    group="$(ps -o group= -p "$pid" 2>/dev/null | tr -d '[:space:]')"
    [[ -n "$group" ]] || group="$user"
    printf '%s %s\n' "$user" "$group"
    return 0
}

# br_app_relative_splunk_home -> "<home>" derived from the APP dir: the app
# lives in <home>/etc/apps/<app>, so home = <app dir>/../../.. Correct for ANY
# install location. Prefers the caller-set APP_ROOT (CLI/worker/enqueue set it
# from their own script path); falls back to THIS file's location.
br_app_relative_splunk_home() {
    local approot="${APP_ROOT:-}"
    if [[ -z "$approot" ]]; then
        approot="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd -P)" || return 1
    fi
    [[ -n "$approot" ]] || return 1
    (cd "$approot/../../.." 2>/dev/null && pwd -P) || return 1
}

# br_resolve_splunk_home [OVERRIDE] -> echoes "<dir><TAB><source>"; rc 1 +
# empty stdout when nothing validates (stderr lists what was tried).
br_resolve_splunk_home() {
    local override="${1:-}" cand src tried="" pid binpath home
    local -a cands=()
    if [[ -n "$override" ]]; then cands+=("$override|explicit override"); fi
    if [[ -n "${BUCKET_ROLLER_SPLUNK_HOME:-}" ]]; then cands+=("$BUCKET_ROLLER_SPLUNK_HOME|env BUCKET_ROLLER_SPLUNK_HOME"); fi
    if [[ -n "${SPLUNK_HOME:-}" ]]; then cands+=("$SPLUNK_HOME|env SPLUNK_HOME"); fi
    if home="$(br_app_relative_splunk_home)"; then
        cands+=("$home|app-relative (script location)")
    fi
    pid="$(pgrep -x splunkd 2>/dev/null | head -1 || true)"   # rc 1 when none: not an error
    if [[ -n "$pid" ]]; then
        binpath="$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)"
        if [[ -n "$binpath" ]]; then
            cand="$(dirname "$(dirname "$binpath")")"
            cands+=("$cand|running splunkd process /proc/$pid/exe")
        fi
    fi
    cands+=("/opt/splunk|default /opt/splunk")
    cands+=("/opt/splunkforwarder|default /opt/splunkforwarder")
    if [[ -n "${HOME:-}" ]]; then cands+=("$HOME/splunk|default \$HOME/splunk"); fi
    for cand in "${cands[@]}"; do
        src="${cand#*|}"; cand="${cand%%|*}"
        if [[ -n "$cand" ]]; then
            cand="$(readlink -f "$cand" 2>/dev/null || printf '%s' "$cand")"
            tried+="  - ${cand} (${src})"$'\n'
            if br_validate_splunk_home "$cand"; then
                printf '%s\t%s\n' "$cand" "$src"
                return 0
            fi
        else
            tried+="  - (empty candidate) (${src})"$'\n'
        fi
    done
    printf 'br_resolve_splunk_home: no valid Splunk base dir (need etc/instance.cfg + bin/splunk). Tried:\n%s\n' "$tried" >&2
    return 1
}
