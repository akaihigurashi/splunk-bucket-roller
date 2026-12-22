#!/bin/bash
#
# bucket_roller.sh v1.7.0 — Splunk hot-to-warm roll + GUID bucket rename utility,
# extended with customer-deliverable proofs:
#   A) audit log of every bucket movement / change
#   B) eventcount parity snapshots (pre vs post migration)
#   C) replication proof (GUID buckets present on >= 2 indexers via cluster manager)
# v1.3.0 adds non-interactive mode (--yes / --indexes) for the app's UI launcher
# (brstart custom search command) plus a whole-run lock file.
# v1.3.1 fixes the REST search-job gate in rest_csv(): Splunk 9.4.x job JSON has
# no isReady field — the wait loop now polls isDone/isFailed, which 9.4.x returns.
# v1.3.2 moves ALL runtime files (logs, reports, lock) out of the system log
# directory into Splunk's own var tree ($SPLUNK_HOME/var/log/bucket_roller): the
# app's monitor inputs and the CSC lock probe run as the splunk user, which
# cannot always read system log dirs on hardened hosts. A non-default resolved
# log dir additionally regenerates the installed app's local/inputs.conf so
# ingestion follows it. v1.3.2 also adds an optional root-only credential file
# (/etc/bucket-roller.conf, override BUCKET_ROLLER_CONF): the UI launcher's
# `sudo -n` strips the environment, so UI-launched runs read SPLUNK_MGMT_*/CM_*
# credentials from the file instead (precedence: flags > env > file).
# v1.3.2 clicktest fixes (p1 2026-12-21): (1) the in-run replication proof now
# WAITS (bounded poll, BUCKET_ROLLER_REPLICATION_TIMEOUT/_INTERVAL) for every
# migrated bucket to be announced on >= 2 hosts instead of racing the peer's
# post-restart re-announcement; (2) roll-hot-buckets no longer depends on an
# interactive splunk CLI session — it goes over the management REST API with
# the already-resolved credentials (secret never in argv/echo/logs).
# v1.4.0 makes root OPTIONAL (customer constraint: the operator cannot sudo on
# customer indexers): EUID==0 keeps EXACTLY the historical root posture; any
# other user runs in unprivileged mode — no exit, a MODE audit line, every
# chown/ownership step downgrades to a CHOWN_WARN with the exact admin fix
# command (never aborting the run), EXCEPT an unwritable LOG_DIR (hard ERROR,
# the monitor stanzas cannot work without it). Credentials gain a second,
# splunk-writable source: $SPLUNK_HOME/var/lib/bucket-roller/credentials.conf
# (same KEY=VALUE format; precedence flags > env > /etc file > var-lib file).
# v1.4.0 also adds DETECTION-ONLY thaweddb disclosure (item D): legacy
# non-GUID bucket dirs inside <idx>/thaweddb/ are audited as a THAWEDDB_NOTE
# WARN (index + count + paths) — thaweddb is Splunk's restore path and is
# NEVER renamed/moved by this tool; detection only, silent when nothing is
# found. v1.4.0 rename-guard fix: append_guid_to_buckets skips ANY bucket dir
# whose name already contains a valid GUID (post-join, clustered buckets carry
# their own FOREIGN GUID — appending the instance GUID to them was
# double-GUID corruption); skips summarize as ONE additive GUID_SKIP audit
# row per index (shared bucket_name_has_guid() detection).
# v1.5.0 adds SESSION MODE (--session): migration + verification with ZERO
# credentials (customer hard constraint: no credential files, no password env
# vars or CLI flags in the UI flow). Every search/REST step then runs as the
# LOGGED-IN Splunk user's session — the app's brcapture/brverify custom search
# commands pipe `| dbinspect` rows (server-side, as that user) into a run file
# under $SPLUNK_HOME/var/lib/bucket-roller/runs/<run_id>.tsv (0600, splunk-
# writable) and index them via collect; this script's --session run is the
# RENAME half only: no REST, no credential resolution, no hot roll (ROLL_HOT_
# SKIPPED_SESSION audit line — hot buckets reopen on restart and new buckets
# get the peer GUID natively), the usual audited renames + stop/restart, and
# the CM replication proof skipped by design (the CM Proof view carries the
# user-session query for the CM). brverify compares PRE vs POST per bucket and
# writes PARITY_DETAIL lines in v1.4.0's exact format (legacy HOT buckets get
# a NOTE verdict — never FAIL). The v1.4.0 CLI/credential paths are UNCHANGED
# (additive only — every flag, audit shape and exit code below behaves
# byte-identically without --session).
# See README "Running without root (customer mode)" + "Session mode (zero
# credentials)".
# v1.7.0 (owner orders 2026-12-22: "I WANT ONLY ONE BUTTON, AND IT HAS TO DO
# ALL THE THINGS" + "ITS NOT TINY COSMETIC IF WHEN I USE THE BIG RED BUTTON I
# LOSE THE DATA I NEED = THE PARITY" + "PARITY DATA HAVE TO LIVE IN THE INDEX
# SO IT DOESNT MATTER IF THE APP GETS REPLACED"): the UI's ONE button is the
# session flow (capture -> detached rename -> AUTOMATIC post-restart verify
# via the bucket_roller_auto_verify saved search + brverify indexes=auto);
# parity evidence (PRE/POST eventcount rows + per-bucket verdicts) is
# INDEX-RESIDENT via collect. Full mode is CLI-only from the UI's perspective
# and REFUSES (MODE_REFUSED audit, exit 1, zero mutations) when local
# management credentials are absent — full mode would migrate + roll hot
# WITHOUT parity proofs. Credentialed CLI behaviour is byte-identical.
#
# See README.md for usage, flags, environment variables and report file locations.

VERSION="1.7.0"

# Color definitions
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Color

# Splunk locations (v1.4.0 m2: the v1.3.2 PRECEDENCE is restored — a sane
# explicit SPLUNK_HOME env WINS (must contain etc/); the location DERIVATION
# is the fallback, not the override: the app's bin/ is always
# <SPLUNK_HOME>/etc/apps/bucket_roller/bin, i.e. four levels up from the
# script dir; NO /opt/splunk hardcode: customer homes are not /opt/splunk,
# and a sudo-launched environment strips SPLUNK_HOME (env_reset) which used
# to drop the run onto the wrong default). Derivation sanity is STRICTER
# than the env's: the derived home must be absolute, never "/", and contain
# etc/apps/bucket_roller — a bare etc/ test let a shallow script path clamp
# the derivation onto "/" (which has /etc) and pass. An insane env value
# falls through to derivation, then /opt/splunk, then the honest last
# resort. SPLUNK_USER/SPLUNK_GROUP are overridable for testing (v1.4.0: the
# unprivileged run_splunk path keys off them); defaults unchanged.
BR_SELF="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
BR_SCRIPT_DIR="$(dirname "$BR_SELF")"
# br_home_sane HOME — derivation sanity: absolute, never "/", with
# etc/apps/bucket_roller (rejects the "/" clamp; see comment above).
br_home_sane() {
    local h="${1:-}"
    [[ "$h" == /* && "$h" != "/" && -d "$h/etc/apps/bucket_roller" ]]
}
BR_DERIVED_HOME="$(cd "$BR_SCRIPT_DIR/../../../.." 2>/dev/null && pwd)"
if [[ -n "${SPLUNK_HOME:-}" && -d "$SPLUNK_HOME/etc" ]]; then
    : # sane explicit env wins — v1.3.2 precedence (derivation must not
    #     override a valid SPLUNK_HOME)
elif br_home_sane "$BR_DERIVED_HOME"; then
    SPLUNK_HOME="$BR_DERIVED_HOME"
elif [[ -d /opt/splunk/etc ]]; then
    SPLUNK_HOME="/opt/splunk"
else
    SPLUNK_HOME="${SPLUNK_HOME:-/opt/splunk}" # honest last resort (documented default)
fi
SPLUNK_DB="$SPLUNK_HOME/var/lib/splunk"
SPLUNK_BIN="$SPLUNK_HOME/bin/splunk"
SPLUNK_USER="${SPLUNK_USER:-splunk}"
SPLUNK_GROUP="${SPLUNK_GROUP:-splunk}"

# Log / report locations (overridable for testing). v1.3.2: all runtime files
# live under Splunk's OWN var tree ($SPLUNK_HOME/var/log/bucket_roller), NOT the
# system log dir — the app's monitor inputs and the CSC lock probe run as the
# splunk user, which cannot always read system log dirs on hardened hosts. The
# script (root) creates the dir 0755 splunk:splunk; report files stay 0644
# inside it, the lock file 0666 (see below).
# v1.6.3: the packaged default is $SPLUNK_HOME-relative — default/inputs.conf
# monitors $SPLUNK_HOME paths, which splunkd EXPANDS per node (lab-proven on
# p1 9.4.16 at /u01/splunk, evidence 142-path-expansion-proof.txt). The old
# hard-coded /opt/splunk default was the packaged-/opt trap class on custom
# homes; self-heal regeneration now only fires for BUCKET_ROLLER_LOG_DIR
# overrides (resolved dir != this node's own var tree).
BR_DEFAULT_LOG_DIR="$SPLUNK_HOME/var/log/bucket_roller"
LOG_DIR="${BUCKET_ROLLER_LOG_DIR:-$SPLUNK_HOME/var/log/bucket_roller}"
LOG_FILE="${BUCKET_ROLLER_LOG:-$LOG_DIR/bucket_roller.log}"
AUDIT_LOG="${BUCKET_ROLLER_AUDIT_LOG:-$LOG_DIR/bucket_roller_audit.log}"
PRE_TSV="$LOG_DIR/bucket_roller_eventcount_pre.tsv"
POST_TSV="$LOG_DIR/bucket_roller_eventcount_post.tsv"
REPLICATION_TSV="$LOG_DIR/bucket_roller_replication.tsv"

# v1.5.0 session-mode run files: <run_id>.tsv per PRE capture, written by the
# brcapture custom search command (as the splunk user) and read/marked by
# bin/brverify + this script's --session rename half. Splunk-writable dir
# OUTSIDE the app dir (runtime files under etc/apps are wiped on redeploy):
# dir 0700, files 0600 (contract). Override: BUCKET_ROLLER_RUNS_DIR.
RUNS_DIR="${BUCKET_ROLLER_RUNS_DIR:-$SPLUNK_HOME/var/lib/bucket-roller/runs}"

# In-run replication wait (v1.3.2 clicktest fix): after SPLUNK_START a peer may
# not have re-announced its renamed buckets to the CM yet — a single immediate
# check races that announcement and reports a false FAIL (p1 clicktest: hosts=1
# ~19 s after start; steady-state verify later shows hosts=2). The in-run proof
# now polls until every migrated bucket shows >= 2 hosts or the timeout expires.
# Each poll attempt logs to the MAIN log ONLY — audit schema/transforms
# unchanged, exactly one final set of REPLICATION audit rows as before.
REPL_WAIT_TIMEOUT="${BUCKET_ROLLER_REPLICATION_TIMEOUT:-300}"
REPL_WAIT_INTERVAL="${BUCKET_ROLLER_REPLICATION_INTERVAL:-15}"

# Make runtime files readable for the Splunk user (which runs the app's monitor
# inputs over these files) — the script itself runs as root and umask varies.
# v1.3.2: dirs get 0755, files 0644 (root keeps write access as owner; splunk
# reads fine). Never fails the run. Call after every file/dir creation (appends
# to an existing file keep the mode).
make_readable() {
    local f
    for f in "$@"; do
        if [[ -d "$f" ]]; then
            chmod 0755 "$f" 2>/dev/null
        elif [[ -f "$f" ]]; then
            chmod 0644 "$f" 2>/dev/null
        fi
    done
    return 0
}

# Credentials / endpoints (never hardcoded). Precedence, ONE resolution point:
# explicit CLI flags > environment > /etc credential file > var-lib credential
# file. v1.3.2: the Start Migration CSC spawns this script, which STRIPS the
# environment when run via sudo — a UI-launched run therefore has no
# SPLUNK_MGMT_*/CM_* credentials unless it reads them from a file. The
# credential files are read by THIS script, so sudo's stripping is irrelevant.
# Files: KEY=VALUE lines, # comments allowed; keys exactly SPLUNK_MGMT_USER,
# SPLUNK_MGMT_PASS, CM_HOST, CM_PORT, CM_USER, CM_PASS. Parsed with grep/sed
# only (house style — no jq). Secret VALUES are never logged: the main log
# names only which SOURCE (flags/env/etc-file/var-file) supplied each
# credential group.
# v1.4.0: SECOND source for customer mode (operator cannot sudo / write /etc):
# $SPLUNK_HOME/var/lib/bucket-roller/credentials.conf — a splunk-writable
# location OUTSIDE the app dir (so it never rides CM bundles), dir mode 0700,
# file mode 0600. If the /etc file exists but is unreadable by the current
# user, that is an explicit WARNING (file + owner + mode + admin fix command)
# and resolution falls through to the var-lib file.
CRED_FILE_PATH="${BUCKET_ROLLER_CONF:-/etc/bucket-roller.conf}"
CRED_VAR_DIR="$SPLUNK_HOME/var/lib/bucket-roller"
CRED_VAR_FILE="$CRED_VAR_DIR/credentials.conf"
CRED_FILE_MODE_WARN=""   # set (to the /etc file's mode) when it is group/world-readable
CRED_VAR_MODE_WARN=""    # set (to the var-lib file's mode) when it is group/world-readable
CRED_ETC_UNREADABLE=""   # set when the /etc file exists but the current user cannot read it

# cred_file_value PATH KEY — print the file's value for KEY (last match wins),
# or nothing. grep/sed only; never fails the run.
cred_file_value() {
    local path="$1" key="$2" line
    [[ -f "$path" ]] || return 0
    line="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$path" 2>/dev/null | tail -n 1)"
    [[ -n "$line" ]] || return 0
    printf '%s\n' "$line" | sed -e "s/^[[:space:]]*${key}[[:space:]]*=//" -e 's/\r$//' -e 's/[[:space:]]*$//'
}

# load_credential_file PATH VARPREFIX — read PATH into <VARPREFIX>_<KEY> vars
# for the six known keys; unknown keys are ignored. Mode posture is checked
# separately by the caller (it knows which fix command fits which file).
# Called once per source, before the env fallbacks below.
load_credential_file() {
    local path="$1" prefix="$2" key v
    [[ -f "$path" ]] || return 0
    for key in SPLUNK_MGMT_USER SPLUNK_MGMT_PASS CM_HOST CM_PORT CM_USER CM_PASS; do
        v="$(cred_file_value "$path" "$key")"
        [[ -n "$v" ]] || continue
        printf -v "${prefix}_${key}" '%s' "$v"
    done
}

# ensure_var_cred_source — v1.4.0: make the var-lib credential source usable:
# mkdir -p the dir 0700 and create the file 0600 (comment-only template) when
# missing, so a non-root operator has a correctly-permissioned, discoverable
# place for credentials. Best effort — never fails the run.
ensure_var_cred_source() {
    [[ -d "$CRED_VAR_DIR" ]] || mkdir -p "$CRED_VAR_DIR" 2>/dev/null
    [[ -d "$CRED_VAR_DIR" ]] || return 0
    chmod 0700 "$CRED_VAR_DIR" 2>/dev/null
    if [[ ! -f "$CRED_VAR_FILE" ]]; then
        {
            echo "# bucket_roller credentials (v1.4.0 customer-mode source)."
            echo "# KEY=VALUE lines, # comments allowed. Keys:"
            echo "# SPLUNK_MGMT_USER, SPLUNK_MGMT_PASS, CM_HOST, CM_PORT, CM_USER, CM_PASS"
            echo "# Precedence: CLI flags > environment > $CRED_FILE_PATH > this file."
        } > "$CRED_VAR_FILE" 2>/dev/null
    fi
    [[ -f "$CRED_VAR_FILE" ]] && chmod 0600 "$CRED_VAR_FILE" 2>/dev/null
    return 0
}

# v1.4.0: /etc file readability check (exists but unreadable by the current
# user -> explicit WARNING at the credential-posture block below, then fall
# through to the var-lib file).
if [[ -f "$CRED_FILE_PATH" && ! -r "$CRED_FILE_PATH" ]]; then
    CRED_ETC_UNREADABLE=1
fi
load_credential_file "$CRED_FILE_PATH" CRED_FILE
m="$(stat -c '%a' "$CRED_FILE_PATH" 2>/dev/null)"
if [[ "$m" =~ ^[0-9]{3,4}$ ]] && (( 8#$m & 0077 )); then
    CRED_FILE_MODE_WARN="$m"
fi
load_credential_file "$CRED_VAR_FILE" CRED_VAR
m="$(stat -c '%a' "$CRED_VAR_FILE" 2>/dev/null)"
if [[ "$m" =~ ^[0-9]{3,4}$ ]] && (( 8#$m & 0077 )); then
    CRED_VAR_MODE_WARN="$m"
fi

# Raw-env snapshot BEFORE the folding below (CM_* keys share their name with
# the resolved vars, so after folding the raw env value is unrecoverable).
# Used ONLY by cred_detect_sources for source bookkeeping.
BR_RAW_ENV_SPLUNK_MGMT_USER="${SPLUNK_MGMT_USER-}"
BR_RAW_ENV_SPLUNK_MGMT_PASS="${SPLUNK_MGMT_PASS-}"
BR_RAW_ENV_CM_HOST="${CM_HOST-}"
BR_RAW_ENV_CM_PORT="${CM_PORT-}"
BR_RAW_ENV_CM_USER="${CM_USER-}"
BR_RAW_ENV_CM_PASS="${CM_PASS-}"

MGMT_HOST="${SPLUNK_MGMT_HOST:-localhost}"
MGMT_PORT="${SPLUNK_MGMT_PORT:-8089}"
MGMT_USER="${SPLUNK_MGMT_USER:-${CRED_FILE_SPLUNK_MGMT_USER-${CRED_VAR_SPLUNK_MGMT_USER-}}}"
MGMT_PASS="${SPLUNK_MGMT_PASS:-${CRED_FILE_SPLUNK_MGMT_PASS-${CRED_VAR_SPLUNK_MGMT_PASS-}}}"
CM_HOST="${CM_HOST:-${CRED_FILE_CM_HOST-${CRED_VAR_CM_HOST-}}}"
CM_PORT="${CM_PORT:-${CRED_FILE_CM_PORT-${CRED_VAR_CM_PORT-8089}}}"
CM_USER="${CM_USER:-${CRED_FILE_CM_USER-${CRED_VAR_CM_USER-}}}"
CM_PASS="${CM_PASS:-${CRED_FILE_CM_PASS-${CRED_VAR_CM_PASS-}}}"

# cred_detect_sources — bookkeeping ONLY (resolution above is the single
# point): record which source (flag/env/etc-file/var-file/none) supplied each
# of the six credential keys, for the main-log line. Flags have already been
# applied by parse_args, so a key whose final value differs from the
# env/file base came from a flag. Degenerate corner: a flag passing the exact
# same value as env/file is indistinguishable from that source — harmless
# (same credentials).
declare -A CRED_SRC=()
cred_detect_sources() {
    local k v fin envv filev varv base src
    for k in SPLUNK_MGMT_USER SPLUNK_MGMT_PASS CM_HOST CM_PORT CM_USER CM_PASS; do
        v="${k/SPLUNK_MGMT_/MGMT_}"
        fin="${!v}"
        # Raw env values: SPLUNK_MGMT_* survive the folding (vars are MGMT_*),
        # CM_* do NOT (same name) — hence the pre-fold snapshot. Direct reads
        # only (no indirection) so shellcheck sees the uses.
        case "$k" in
            SPLUNK_MGMT_USER) envv="$BR_RAW_ENV_SPLUNK_MGMT_USER" ;;
            SPLUNK_MGMT_PASS) envv="$BR_RAW_ENV_SPLUNK_MGMT_PASS" ;;
            CM_HOST)          envv="$BR_RAW_ENV_CM_HOST" ;;
            CM_PORT)          envv="$BR_RAW_ENV_CM_PORT" ;;
            CM_USER)          envv="$BR_RAW_ENV_CM_USER" ;;
            CM_PASS)          envv="$BR_RAW_ENV_CM_PASS" ;;
        esac
        filev="CRED_FILE_$k"
        filev="${!filev-}"
        varv="CRED_VAR_$k"
        varv="${!varv-}"
        if [[ "$k" == CM_PORT && -z "$envv" && -z "$filev" && -z "$varv" ]]; then
            base="8089"   # packaged default, not a supplied source
        else
            base="${envv:-${filev:-$varv}}"
        fi
        if [[ "$fin" != "$base" ]]; then
            src="flag"
        elif [[ -n "$envv" ]]; then
            src="env"
        elif [[ -n "$filev" ]]; then
            src="file"
        elif [[ -n "$varv" ]]; then
            src="varfile"
        else
            src="none"
        fi
        CRED_SRC["$k"]="$src"
    done
}

# cred_source_line — the human-readable source report (names only, never
# values): one fragment per credential key, grouped mgmt / cluster-manager.
cred_source_line() {
    printf 'mgmt: SPLUNK_MGMT_USER=%s SPLUNK_MGMT_PASS=%s | cm: CM_HOST=%s CM_PORT=%s CM_USER=%s CM_PASS=%s (precedence flags>env>file>varfile>stored)' \
        "${CRED_SRC[SPLUNK_MGMT_USER]}" "${CRED_SRC[SPLUNK_MGMT_PASS]}" \
        "${CRED_SRC[CM_HOST]}" "${CRED_SRC[CM_PORT]}" \
        "${CRED_SRC[CM_USER]}" "${CRED_SRC[CM_PASS]}"
}

VERIFY_MODE=0
SESSION_MODE=0   # v1.5.0 --session: rename-only half of the zero-credential flow
WRITE_INPUTS_ONLY=0   # v1.5.0 internal: regenerate local/inputs.conf then exit (brprobe)
multi_mode=0
YES_MODE=0

# Non-interactive index selection (v1.3.0): --yes / --indexes / --index.
declare -a CLI_INDEXES=()

# Indexes that can NEVER be migrated (the interactive loop already skips them;
# --indexes validation rejects them too). Single source of truth for both.
ALWAYS_EXCLUDE=(_internaldb audit _metrics _introspection _configtracker _telemetry)

# Whole-run lock (v1.3.0): the script holds this lock (flock on fd 9) for its
# ENTIRE run, so overlapping starts are impossible; the UI launcher
# (brstart CSC) tests the same lock to refuse a second start.
# Mode 0666 so the splunk user can open it for the test without directory
# write access. Override: BUCKET_ROLLER_LOCK.
LOCK_FILE="${BUCKET_ROLLER_LOCK:-$LOG_DIR/bucket_roller.lock}"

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

# Audit one mutation: epoch|ISO-timestamp|ACTION|index|detail
# The version travels in the RUN line written at startup.
# v1.3.2 polish: an append failure is no longer silent — ONE named WARNING goes
# to the main log + console (once per run: a migration audits hundreds of
# mutations, so re-warning every failed call would be noise). Never fatal —
# migration correctness first, honest visibility only. The startup writability
# preflight (refusal before any mutation) is unchanged.
AUDIT_WARNED=0
audit() {
    local action="$1"
    local index="$2"
    local detail="${3:-}"
    if ! printf '%s|%s|%s|%s|%s\n' \
        "$(date +%s)" "$(date -Iseconds)" "$action" "$index" "$detail" \
        >> "$AUDIT_LOG" 2>/dev/null; then
        if [[ "$AUDIT_WARNED" -eq 0 ]]; then
            AUDIT_WARNED=1
            log WARNING "audit append failed ($AUDIT_LOG) — audit entries may be missing from here on; the migration itself is unaffected (this warning is emitted once per run)."
        fi
    fi
}

usage() {
    cat <<EOF
bucket_roller $VERSION — Splunk hot-to-warm roll + GUID bucket rename utility

Usage: $(basename "$0") [options]

Options:
  -m, --multi         process multiple indexes (interactive selection loop)
  --yes               non-interactive: auto-confirm the "Type yes" prompt
                      (used by the app's UI launcher; pair with --indexes)
  --indexes a,b,c     non-interactive: process exactly these indexes (comma-
                      separated); repeatable, and also accepted as --index.
                      Every name is validated (^[A-Za-z0-9_.-]+$, no leading
                      underscore, never an always-exclude index) — invalid
                      names exit 1 before anything is touched. Skips the
                      interactive selection loop entirely.
  --verify            replication-proof mode: re-runnable check that every
                      GUID bucket exists on >= 2 indexers (via cluster manager);
                      performs NO migration and asks no questions
  --session           v1.5.0 SESSION MODE (zero credentials): the rename-only
                      half of the UI flow — no REST calls, no credential
                      resolution, no hot roll (ROLL_HOT_SKIPPED_SESSION audit
                      line; hot buckets reopen on restart, new buckets get the
                      peer GUID natively), usual audited renames + splunkd
                      stop/restart, CM replication proof skipped by design.
                      PRE capture happens BEFORE the run as the logged-in user's
                      session (| brcapture ... -> run file under
                      $SPLUNK_HOME/var/lib/bucket-roller/runs/), POST verify
                      AFTER it runs AUTOMATICALLY (v1.7.0: saved search
                      bucket_roller_auto_verify, every 5 min, | brverify
                      indexes=auto; manual fallback | brverify indexes=<idx>).
                      Pair with --yes/--indexes like the UI launcher does.
                      All v1.4.0 flags/behaviour are unchanged when --session
                      is absent — EXCEPT the v1.7.0 full-mode parity guard:
                      without --session, local management credentials
                      (--mgmt-user/--mgmt-pass, SPLUNK_MGMT_* env, or the
                      credential file) are REQUIRED — full mode without them
                      refuses (MODE_REFUSED audit, exit 1, zero mutations)
                      because it would migrate + roll hot WITHOUT parity.
  --mgmt-user USER    Splunk management user for local dbinspect REST (Feature B)
                      (env: SPLUNK_MGMT_USER; host/port: SPLUNK_MGMT_HOST/SPLUNK_MGMT_PORT,
                      default localhost:8089)
  --mgmt-pass PASS    matching password (env: SPLUNK_MGMT_PASS; never hardcoded)
  --cm-host HOST      cluster-manager / search-head host for Feature C replication proof
                      (env: CM_HOST)
  --cm-port PORT      its management port (env: CM_PORT, default 8089)
  --cm-user USER      cluster-manager user (env: CM_USER)
  --cm-pass PASS      cluster-manager password (env: CM_PASS)
  -h, --help          show this help
  -V, --version       print version and exit

Environment overrides (mainly for testing):
  SPLUNK_HOME              Splunk home — v1.4.0 (m2): a sane explicit env
                           value WINS (must contain etc/ — v1.3.2 precedence;
                           the derivation never overrides a valid env).
                           Otherwise DERIVED from this script's location
                           (bin/ = <home>/etc/apps/bucket_roller/bin, four
                           levels up; derivation sanity: absolute, not "/",
                           must contain etc/apps/bucket_roller); /opt/splunk
                           is the standard-install last resort.
  BUCKET_ROLLER_LOG_DIR    directory for all log/report files
                           (default $SPLUNK_HOME/var/log/bucket_roller)
  BUCKET_ROLLER_LOG        main log file path
  BUCKET_ROLLER_AUDIT_LOG  audit log file path
  BUCKET_ROLLER_LOCK       whole-run lock file path (default <log dir>/bucket_roller.lock)
  BUCKET_ROLLER_CONF       credential file path (default /etc/bucket-roller.conf;
                           root-owned 0600 KEY=VALUE file — keys SPLUNK_MGMT_USER,
                           SPLUNK_MGMT_PASS, CM_HOST, CM_PORT, CM_USER, CM_PASS;
                           precedence flags > env > file > varfile). v1.4.0 adds a
                           second source: $SPLUNK_HOME/var/lib/bucket-roller/
                           credentials.conf (splunk-writable, same format — the
                           customer-mode credential location when /etc is not
                           writable by the operator)
  BUCKET_ROLLER_REPLICATION_TIMEOUT
                           max seconds the in-run replication proof waits for
                           every migrated bucket to be announced on >= 2 hosts
                           after Splunk starts (default 300)
  BUCKET_ROLLER_REPLICATION_INTERVAL
                           seconds between in-run replication wait polls
                           (default 15)
  BUCKET_ROLLER_RUNS_DIR   v1.5.0 session-mode run-file directory (default
                           $SPLUNK_HOME/var/lib/bucket-roller/runs — dir 0700,
                           run files 0600; written by the brcapture custom
                           search command, read/marked by brverify and the
                           --session rename half)

Exit codes: 0 success (or PENDING), 1 error (incl. aborted at prompt,
invalid --indexes name, or another run holding the lock),
2 eventcount parity FAIL (after everything else completed; all report
files are still written).
EOF
}

validate_cli_indexes() {
    # Validate every --indexes/--index name BEFORE anything is touched
    # (called right after parsing, before log files are created):
    #   - must match ^[A-Za-z0-9_.-]+$
    #   - no leading underscore (reserved for Splunk internal indexes)
    #   - never a member of the always-exclude set
    local idx ex
    for idx in "${CLI_INDEXES[@]}"; do
        # v1.3.1 (review MINOR): explicit empty-name rejection (e.g. 'a,,b');
        # the character-class check below would also catch it, with a clearer message.
        if [[ -z "$idx" ]]; then
            echo "ERROR: empty index name in the --indexes/--index list — every comma-separated name must be non-empty." >&2
            return 1
        fi
        if [[ ! "$idx" =~ ^[A-Za-z0-9_.-]+$ ]]; then
            echo "ERROR: invalid index name '$idx' — allowed characters: letters, digits, underscore, dot, hyphen (and no leading underscore)." >&2
            return 1
        fi
        if [[ "$idx" == _* ]]; then
            echo "ERROR: invalid index name '$idx' — leading underscore is reserved for Splunk internal indexes." >&2
            return 1
        fi
        for ex in "${ALWAYS_EXCLUDE[@]}"; do
            if [[ "$idx" == "$ex" ]]; then
                echo "ERROR: index '$idx' is in the always-exclude set and can never be migrated." >&2
                return 1
            fi
        done
    done
    return 0
}

# write_inputs_override — v1.3.2 self-healing local override, v1.5.0 EXTRACTED
# into a SHARED function so the ingestion probe (brprobe, via the internal
# --write-inputs-only flag) and this script's normal run use ONE copy of the
# generation logic (no divergent duplicate — contract). default/inputs.conf
# monitors the packaged default path ($BR_DEFAULT_LOG_DIR). Whenever the
# RESOLVED log dir ($LOG_DIR) differs — custom SPLUNK_HOME, or a
# BUCKET_ROLLER_LOG_DIR override (hardened hosts, mounted volumes, the
# /u01/splunk peer case) — regenerate the installed app's local/inputs.conf
# with the same 8 monitor stanzas pointed at the resolved dir, so ingestion follows
# the tool with no manual edit. Idempotent (v1.6.3): byte-identical content
# SKIPS the write (mtime preserved — no false monitor_runtime WARN);
# root mode keeps it root-owned 0644, unprivileged mode creates it
# splunk-owned 0644 (v1.4.0 — noted in the log line about the override).
# When the resolved dir IS the packaged default, nothing is written — and a
# stale tool-generated local/inputs.conf from an earlier run with a different
# dir is REMOVED (self-heal symmetry, verifier MINOR A).
# Returns 1 ONLY on a conf-write failure (the normal-run caller exits 1; the
# probe caller propagates the rc). Stale-removal failure is a named ERROR, not
# fatal. Depends on globals set before call time: LOG_DIR, BR_DEFAULT_LOG_DIR,
# VERSION, IS_ROOT, SPLUNK_USER, SPLUNK_GROUP, log().
write_inputs_override() {
    local BR_LOCAL_INPUTS="$SPLUNK_HOME/etc/apps/bucket_roller/local/inputs.conf"
    if [[ "$LOG_DIR" != "$BR_DEFAULT_LOG_DIR" ]]; then
        mkdir -p "$(dirname "$BR_LOCAL_INPUTS")" 2>/dev/null
        # v1.6.3 IDEMPOTENT SELF-HEAL: generate the content FIRST, compare
        # with the existing file, and SKIP the write when byte-identical —
        # preserves mtime so the probe's monitor_runtime mtime-vs-splunkd-
        # start heuristic only WARNs when the config genuinely changed
        # (pre-v1.6.3 every probe run rewrote the file -> false WARN after
        # every restart).
        local br_content
        br_content="$(
            echo "# GENERATED by bin/bucket_roller.sh v$VERSION — tool-managed, do not edit."
            echo "# Regenerated when changed (byte-identical writes are skipped, mtime"
            echo "# preserved — v1.6.3). The resolved log dir differs from the packaged"
            echo "# default ($BR_DEFAULT_LOG_DIR). Mirrors default/inputs.conf with paths"
            echo "# derived from the resolved log dir: $LOG_DIR"
            echo ""
            for br_pair in \
                "bucket_roller.log|bucket_roller:log" \
                "bucket_roller_audit.log|bucket_roller:audit" \
                "bucket_roller_eventcount_pre.tsv|bucket_roller:eventcount" \
                "bucket_roller_eventcount_post.tsv|bucket_roller:eventcount" \
                "bucket_roller_replication.tsv|bucket_roller:replication" \
                "bucket_roller_cm_replication.tsv|bucket_roller:replication" \
                "bucket_roller_cm_counter.tsv|bucket_roller:cm_counter" \
                "bucket_roller_cm_counter_all.tsv|bucket_roller:cm_counter_all"; do
                echo "[monitor://$LOG_DIR/${br_pair%%|*}]"
                echo "index = bucket_roller"
                echo "sourcetype = ${br_pair##*|}"
                echo ""
            done
        )"
        if [[ -f "$BR_LOCAL_INPUTS" ]] && [[ "$(cat "$BR_LOCAL_INPUTS" 2>/dev/null)" == "$br_content" ]]; then
            log INFO "local/inputs.conf unchanged (byte-identical) — write skipped, mtime preserved ($BR_LOCAL_INPUTS)"
            return 0
        fi
        printf '%s\n' "$br_content" > "$BR_LOCAL_INPUTS" 2>/dev/null || {
            echo "ERROR: Cannot write $BR_LOCAL_INPUTS" >&2
            return 1
        }
        # v1.4.0: root mode keeps root:root (today's posture); unprivileged mode
        # cannot chown root — the override is created $SPLUNK_USER-owned 0644
        # instead (same content, same 8 monitor stanzas); the downgrade is noted in the
        # same log line about the override.
        if [[ $IS_ROOT -eq 1 ]]; then
            chown root:root "$BR_LOCAL_INPUTS" 2>/dev/null
        else
            chown "$SPLUNK_USER:$SPLUNK_GROUP" "$BR_LOCAL_INPUTS" 2>/dev/null
            log INFO "Generated tool-managed local override $BR_LOCAL_INPUTS (resolved log dir differs from the packaged default $BR_DEFAULT_LOG_DIR) — root-posture DOWNGRADE: unprivileged mode creates it ${SPLUNK_USER}:${SPLUNK_GROUP}-owned 0644 instead of root:root. Admin fix for the root posture: sudo chown root:root $BR_LOCAL_INPUTS"
        fi
        chmod 0644 "$BR_LOCAL_INPUTS" 2>/dev/null
    else
        # Reverted to the packaged default: a leftover tool-generated override
        # would keep monitoring the abandoned dir. Remove it and note it in the
        # MAIN log only (no new audit action type — audit schema/transforms
        # unchanged).
        if [[ -f "$BR_LOCAL_INPUTS" ]]; then
            if rm -f "$BR_LOCAL_INPUTS"; then
                log INFO "Removed stale $BR_LOCAL_INPUTS (tool-generated local override): the resolved log dir matches the packaged default ($BR_DEFAULT_LOG_DIR)."
            else
                echo "ERROR: Cannot remove stale $BR_LOCAL_INPUTS — monitor inputs may keep pointing at the abandoned log dir." >&2
            fi
        fi
    fi
    return 0
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -V|--version)
                echo "bucket_roller $VERSION"
                exit 0
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            --verify)
                VERIFY_MODE=1
                shift
                ;;
            # v1.5.0 session mode: the rename-only half of the zero-credential
            # flow (the UI launcher spawns this with --session when the user
            # picked "session mode"; CLI users pass it explicitly). No REST,
            # no credential resolution, no hot roll, no CM proof — see usage().
            --session)
                SESSION_MODE=1
                shift
                ;;
            # v1.5.0 INTERNAL (ingestion probe): regenerate (or remove) the
            # tool-managed local/inputs.conf through the EXACT shared generation
            # path a real run uses, then exit — no lock, no migration, no REST,
            # no credential handling. The brprobe CSC calls this to prove/repair
            # the audit-ingestion path before the first migration run. Not part
            # of the public CLI surface (undocumented in usage() on purpose).
            --write-inputs-only)
                WRITE_INPUTS_ONLY=1
                shift
                ;;
            --yes)
                YES_MODE=1
                shift
                ;;
            # --indexes a,b,c / --index a (repeatable; comma-separated and/or
            # repeated). Values are collected here, validated after parsing
            # (before any log/file side effect — bad input mutates nothing).
            --indexes|--index)
                [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 1; }
                # v1.3.1 (review MINOR): an empty value used to collect zero names
                # and fall through to the interactive flow — refuse instead.
                [[ -n "$2" ]] || { echo "ERROR: $1 requires a non-empty, comma-separated list of index names" >&2; exit 1; }
                local _p
                IFS=',' read -r -a _idx_parts <<< "$2"
                for _p in "${_idx_parts[@]}"; do CLI_INDEXES+=("$_p"); done
                shift 2
                ;;
            --indexes=*|--index=*)
                # v1.3.1 (review MINOR): same empty-value refusal for the =-form.
                [[ -n "${1#*=}" ]] || { echo "ERROR: ${1%%=*} requires a non-empty, comma-separated list of index names" >&2; exit 1; }
                local _p
                IFS=',' read -r -a _idx_parts <<< "${1#*=}"
                for _p in "${_idx_parts[@]}"; do CLI_INDEXES+=("$_p"); done
                shift
                ;;
            --mgmt-user)
                [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 1; }
                MGMT_USER="$2"; shift 2
                ;;
            --mgmt-user=*)
                MGMT_USER="${1#*=}"; shift
                ;;
            --mgmt-pass)
                [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 1; }
                MGMT_PASS="$2"; shift 2
                ;;
            --mgmt-pass=*)
                MGMT_PASS="${1#*=}"; shift
                ;;
            --cm-host)
                [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 1; }
                CM_HOST="$2"; shift 2
                ;;
            --cm-host=*)
                CM_HOST="${1#*=}"; shift
                ;;
            --cm-port)
                [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 1; }
                CM_PORT="$2"; shift 2
                ;;
            --cm-port=*)
                CM_PORT="${1#*=}"; shift
                ;;
            --cm-user)
                [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 1; }
                CM_USER="$2"; shift 2
                ;;
            --cm-user=*)
                CM_USER="${1#*=}"; shift
                ;;
            --cm-pass)
                [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 1; }
                CM_PASS="$2"; shift 2
                ;;
            --cm-pass=*)
                CM_PASS="${1#*=}"; shift
                ;;
            # multi-mode: keep the original lenient matching (-m, -mm, --multi, ...)
            # for any arg starting with -m/-M that is not a known flag above.
            -[mM]*|--[mM]*)
                multi_mode=1
                shift
                ;;
            -*)
                echo "ERROR: unknown option: $1" >&2
                usage >&2
                exit 1
                ;;
            *)
                shift
                ;;
        esac
    done
}

parse_args "$@"

# v1.5.0 INTERNAL ingestion-probe mode (brprobe): regenerate (or remove, when
# the resolved dir IS the packaged default) the tool-managed local/inputs.conf
# through the EXACT shared generation path a real run uses (write_inputs_
# override — one copy, no divergent duplicate), then exit. NO lock, NO
# migration, NO REST, NO credential handling — this is a diagnostic the probe
# runs BEFORE the first migration to prove/repair the audit-ingestion path.
# Minimal setup so the function's log()/chown() work; LOG_DIR/BR_DEFAULT_LOG_
# DIR/VERSION/SPLUNK_USER/SPLUNK_GROUP are already resolved at the top.
if [[ $WRITE_INPUTS_ONLY -eq 1 ]]; then
    IS_ROOT=0; [[ $EUID -eq 0 ]] && IS_ROOT=1
    RUN_USER="$(id -un 2>/dev/null || echo "uid=$EUID")"
    mkdir -p "$LOG_DIR" 2>/dev/null
    touch "$LOG_FILE" 2>/dev/null || true
    write_inputs_override
    exit $?
fi

# v1.4.0 (unprivileged): ensure the var-lib credential source exists (dir 0700 +
# file 0600 template) — AFTER arg parsing so --version/--help stay side-effect-
# free. Best effort; never fails the run (the /etc source keeps working
# regardless). v1.5.0: SKIPPED in session mode — the zero-credential flow must
# not create/touch credential sources at all (additive: full mode unchanged).
# v1.4.0 M3 (root byte-identity): SKIPPED in root mode — creating/chmoding
# $SPLUNK_HOME/var/lib/bucket-roller/credentials.conf is a filesystem side
# effect the root posture must not carry (root keeps EXACTLY the v1.3.2
# footprint; the var-lib source is the customer-mode convenience). The file
# is still READ as a credential source in both modes (load_credential_file).
if [[ $EUID -ne 0 && $SESSION_MODE -eq 0 ]]; then
    ensure_var_cred_source
fi

# v1.3.2: record credential sources once, after flags are applied (resolution
# itself already happened at the env/file fallbacks above — single point).
cred_detect_sources

# v1.3.0: reject bad --indexes/--index names immediately — before any log
# file is created or anything else is touched (bad input mutates nothing).
if [[ ${#CLI_INDEXES[@]} -gt 0 ]]; then
    validate_cli_indexes || exit 1
fi

# v1.4.0 (unprivileged): an EXISTING log dir that the current user cannot
# write is a hard refusal — the app's monitor stanzas cannot index from it.
# Checked BEFORE the generic writability preflight so the message names the
# exact admin fix command (root-posture style).
if [[ $EUID -ne 0 && -e "$LOG_DIR" && ! -w "$LOG_DIR" ]]; then
    echo "ERROR: log dir $LOG_DIR exists but is NOT writable by $(id -un 2>/dev/null || echo "uid=$EUID") — the app's monitor stanzas cannot index from it and this run cannot continue. Admin fix: sudo chown $SPLUNK_USER:$SPLUNK_GROUP $LOG_DIR && sudo chmod 0755 $LOG_DIR — or re-run this script as root (root posture fixes ownership on every start)." >&2
    exit 1
fi

# v1.3.2 (verifier MINOR B): startup writability PREFLIGHT — before ANY
# mkdir/mutation and before lock acquisition, every resolved output path's
# nearest existing ancestor must be writable. Without it, a read-only log
# location with overridden LOG/AUDIT paths would fail the TSV/replication
# redirects mid-run (no set -e) and finish WITHOUT report files. Honest
# refusal: ERROR naming the offending path, exit 1, zero mutations.
preflight_writable() {
    local p d
    for p in "$@"; do
        d="$p"
        while [[ ! -e "$d" && "$d" != "/" ]]; do
            d="$(dirname "$d")"
        done
        if [[ ! -w "$d" ]]; then
            echo "ERROR: output path not writable: $p (nearest existing ancestor: $d) — refusing to start; check permissions / the mount (read-only fs?)." >&2
            exit 1
        fi
    done
    return 0
}
preflight_writable \
    "$LOG_DIR" \
    "$(dirname "$LOG_FILE")" \
    "$(dirname "$AUDIT_LOG")" \
    "$(dirname "$PRE_TSV")" \
    "$(dirname "$POST_TSV")" \
    "$(dirname "$REPLICATION_TSV")" \
    "$(dirname "$LOCK_FILE")"

# Ensure log file directory exists (after arg parsing so --version/--help work unprivileged)
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
touch "$LOG_FILE" 2>/dev/null || {
    echo "ERROR: Cannot write to $LOG_FILE" >&2
    exit 1
}
make_readable "$LOG_FILE"

# v1.3.2/v1.4.0: credential posture + source report (main log only; source
# NAMES, never secret values). A group/world-readable credential file is a
# WARNING, not a refusal — the run keeps working. v1.5.0: SKIPPED in session
# mode — the zero-credential flow resolves/uses NO credentials and says so
# instead (additive: full mode byte-identical).
if [[ $SESSION_MODE -eq 1 ]]; then
    log INFO "Session mode (--session): no credentials used or required — every search/REST step runs as the logged-in Splunk user's session (brcapture PRE capture / brverify POST verify); this run is the rename half only."
else
    if [[ -n "$CRED_ETC_UNREADABLE" ]]; then
        log WARNING "Credential file $CRED_FILE_PATH exists but is NOT readable by user $(id -un 2>/dev/null || echo "uid=$EUID") (owner $(stat -c '%U' "$CRED_FILE_PATH" 2>/dev/null || echo '?'), mode $(stat -c '%a' "$CRED_FILE_PATH" 2>/dev/null || echo '?')) — falling through to the var-lib source $CRED_VAR_FILE. Admin fix: sudo chown $SPLUNK_USER:$SPLUNK_GROUP $CRED_FILE_PATH && sudo chmod 0644 $CRED_FILE_PATH (or move the keys to $CRED_VAR_FILE, splunk-owned 0600)."
    fi
    if [[ -n "$CRED_FILE_MODE_WARN" ]]; then
        log WARNING "Credential file $CRED_FILE_PATH is group/world-readable (mode $CRED_FILE_MODE_WARN) — required posture: root-owned 0600. Fix with: chmod 0600 $CRED_FILE_PATH (the run continues)."
    fi
    if [[ -n "$CRED_VAR_MODE_WARN" ]]; then
        log WARNING "Credential file $CRED_VAR_FILE is group/world-readable (mode $CRED_VAR_MODE_WARN) — required posture: splunk-owned 0600. Fix with: chmod 0600 $CRED_VAR_FILE (the run continues)."
    fi
    log INFO "Credential sources: $(cred_source_line)"
fi

# v1.4.0: ROOT-OPTIONAL (customer constraint: the operator cannot sudo on
# customer indexers). EUID==0 -> EXACTLY the historical root posture (every
# chown/ownership step runs as before). Any other user -> unprivileged mode:
# NO exit; startup INFO + a MODE audit line (emitted right after the RUN line
# so the timeline views — boundary = latest RUN, epoch >= run_epoch — render
# it); every ownership step downgrades to CHOWN_WARN + WARNING naming the
# exact admin fix command, never aborting the run — EXCEPT LOG_DIR (hard
# ERROR below: the app's monitor stanzas cannot work without it).
IS_ROOT=0
RUN_USER="$(id -un 2>/dev/null || echo "uid=$EUID")"
if [[ $EUID -eq 0 ]]; then
    IS_ROOT=1
else
    # (The hard refusal for an existing non-writable LOG_DIR in unprivileged
    # mode fires earlier — right after index validation — so the message names
    # the admin fix command instead of the generic preflight one.)
    log INFO "running unprivileged as ${RUN_USER}; root-posture steps downgrade (ownership fixes become CHOWN_WARN with the admin fix command — see README 'Running without root (customer mode)')"
fi

# v1.3.2: runtime dir under Splunk's own var tree — owned by splunk:splunk,
# mode 0755, so the splunk user can read the report files (app monitor inputs)
# and open the lock file (CSC probe) by construction. root creates/fixes it on
# every start; report files inside stay 0644 (make_readable), lock 0666.
# v1.4.0: ownership PRE-CHECK — already splunk-owned -> skip (debug log);
# root -> today's chown; unprivileged + wrong owner -> CHOWN_WARN + WARNING
# with the exact admin fix command, then CONTINUE (the hard refusal for an
# existing non-writable LOG_DIR already fired above).
mkdir -p "$LOG_DIR" 2>/dev/null
# BR_STARTUP_CHOWN_WARN carries the audit detail for an unprivileged LOG_DIR
# owner mismatch; it is audited right AFTER the RUN line (both modes) so the
# timeline views (boundary = latest RUN, epoch >= run_epoch) always render it.
BR_STARTUP_CHOWN_WARN=""
if [[ $IS_ROOT -eq 1 ]]; then
    # v1.4.0 M3 (root byte-identity): v1.3.2 posture — the chown runs
    # UNCONDITIONALLY on every start (no already-correct pre-check; the
    # ownership guarantee is by construction, not by inspection).
    chown "$SPLUNK_USER:$SPLUNK_GROUP" "$LOG_DIR" 2>/dev/null
elif [[ "$(stat -c '%U:%G' "$LOG_DIR" 2>/dev/null)" == "$SPLUNK_USER:$SPLUNK_GROUP" ]]; then
    log DEBUG "LOG_DIR $LOG_DIR already owned by $SPLUNK_USER:$SPLUNK_GROUP — chown skipped"
else
    log WARNING "unprivileged: $LOG_DIR is not owned by $SPLUNK_USER:$SPLUNK_GROUP (owner $(stat -c '%U:%G' "$LOG_DIR" 2>/dev/null || echo '?')) — root-posture step downgraded. Admin fix: sudo chown $SPLUNK_USER:$SPLUNK_GROUP $LOG_DIR"
    BR_STARTUP_CHOWN_WARN="unprivileged: $LOG_DIR owner $(stat -c '%U:%G' "$LOG_DIR" 2>/dev/null || echo '?') != $SPLUNK_USER:$SPLUNK_GROUP — admin fix: sudo chown $SPLUNK_USER:$SPLUNK_GROUP $LOG_DIR"
fi
make_readable "$LOG_DIR"

# v1.3.2 self-healing local override: default/inputs.conf monitors the packaged
# default path ($BR_DEFAULT_LOG_DIR). Whenever the RESOLVED log dir differs
# (custom SPLUNK_HOME, or a BUCKET_ROLLER_LOG_DIR override — e.g. hardened
# hosts, mounted volumes), regenerate the installed app's local/inputs.conf
# with the same 8 monitor stanzas pointed at the resolved dir, so ingestion follows
# the tool with no manual edit. Idempotent (v1.6.3): byte-identical content
# SKIPS the write (mtime preserved — no false monitor_runtime WARN);
# root mode keeps it root-owned 0644, unprivileged mode creates it
# splunk-owned 0644 (v1.4.0 — noted in the log line about the override).
# When the resolved dir IS the packaged default, nothing is
# written — and a stale tool-generated local/inputs.conf from an earlier run
# with a different dir is REMOVED (self-heal symmetry, verifier MINOR A).
# v1.5.0: the generation logic lives in the SHARED function write_inputs_
# override() (defined above, near parse_args) — ONE copy, used by BOTH this
# normal run AND the --write-inputs-only ingestion-probe path (brprobe), so
# the probe can never drift from what a real run writes. A write failure is
# fatal here exactly as before (exit 1); the probe path propagates the rc.
write_inputs_override || exit 1

# Audit log setup (Feature A). Fail hard like the main log if unwritable.
mkdir -p "$(dirname "$AUDIT_LOG")" 2>/dev/null
touch "$AUDIT_LOG" 2>/dev/null || {
    echo "ERROR: Cannot write to $AUDIT_LOG" >&2
    exit 1
}
make_readable "$AUDIT_LOG"

# ----------------------------------------------------------------------------
# Whole-run lock (v1.3.0). Held via fd 9 for the ENTIRE run (any exit path
# releases it). The UI launcher (brstart CSC) tests this same
# lock to refuse overlapping starts; the flock below is the authority.
# Mode 0666 so the splunk user can open the file for its test without
# directory write access. Refusing to start here preserves exit-code 1.
# ----------------------------------------------------------------------------
if ! command -v flock >/dev/null 2>&1; then
    echo "ERROR: flock (util-linux) is required for the whole-run lock but was not found." >&2
    exit 1
fi
# v1.3.2: an explicit BUCKET_ROLLER_LOCK override may point at a not-yet-existing
# directory — create it like the log/audit dirs above (default lives in $LOG_DIR,
# already created).
mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null
if ! exec 9>"$LOCK_FILE"; then
    echo "ERROR: Cannot open lock file $LOCK_FILE" >&2
    exit 1
fi
chmod 0666 "$LOCK_FILE" 2>/dev/null
if ! flock -n 9; then
    echo -e "${RED}${BOLD}Another bucket_roller run is in progress${NC} (lock: ${YELLOW}$LOCK_FILE${NC}). Refusing to start — one run at a time." >&2
    exit 1
fi

# Run a Splunk command as the splunk user.
# v1.3.1 (review MAJOR): close the lock fd (9) inside EVERY child before the
# command runs. bash cannot mark `exec 9>"$LOCK_FILE"` CLOEXEC, so a
# daemonized grandchild — splunkd via `splunk start` through su — would inherit
# fd 9 and keep the flock held after this script exits, refusing every later
# run (CLI + UI launcher) until splunkd restarts. `exec 9>&-` is a no-op when
# fd 9 is already closed (bash + dash verified rc=0), so prepending it is safe
# on every path (stop, start, _internal calls); the parent keeps its lock.
# v1.4.0: root mode keeps today's `su - splunk` posture EXACTLY. Unprivileged
# mode: when we ARE the splunk user the commands run directly (su would demand
# a password there); any other unprivileged user keeps the su path (which
# fails honestly — such a user cannot drive splunkd without root).
run_splunk() {
    if [[ $IS_ROOT -eq 0 && "$RUN_USER" == "$SPLUNK_USER" ]]; then
        bash -c "exec 9>&-; $SPLUNK_BIN $*"
    else
        su - "$SPLUNK_USER" -c "exec 9>&-; $SPLUNK_BIN $*"
    fi
}

# Get Splunk server GUID from instance.cfg
get_guid() {
    grep -E '^[[:space:]]*guid[[:space:]]*=' "$SPLUNK_HOME/etc/instance.cfg" | awk -F= '{print $2}' | tr -d '[:space:]'
}

# ----------------------------------------------------------------------------
# v1.5.0 SESSION MODE helpers — session run-file discovery/marking.
#
# The run files live in $RUNS_DIR (default $SPLUNK_HOME/var/lib/bucket-roller/
# runs; dir 0700, files 0600) and are written by the brcapture custom search
# command as the logged-in user's session. Layout (lockstep with
# bin/bucket_roller_capture.py + bin/bucket_roller_verify.py):
#   line 1: # bucket_roller session run v<ver> run_id=<R> phase=PRE indexes=<csv> created=<iso> captured_indexes=<csv>
#           (captured_indexes = indexes that actually contributed PRE rows — v1.6.3 truncation-incident marker)
#   line 2: # index<TAB>bucketId<TAB>eventCount<TAB>creationTime<TAB>localId<TAB>bucketState<TAB>pre_legacy<TAB>dirName
#   data:   8-column TSV rows (the v1.4.0 eventcount layout)
#   markers appended as comment lines: "# phase=RENAMED <iso> ..." (this
#   script's --session run), "# phase=VERIFIED <iso> ..." (brverify — the run
#   is then COMPLETE and discovery skips it).
# ----------------------------------------------------------------------------

# session_runs_dir_ensure — best-effort mkdir 0700 + ownership fix for the
# runs dir (root mode chowns to splunk like LOG_DIR; unprivileged wrong-owner
# downgrades to CHOWN_WARN — never fatal: the rename itself does not depend on
# the runs dir, only the RENAMED marker does).
session_runs_dir_ensure() {
    if [[ ! -d "$RUNS_DIR" ]]; then
        mkdir -p "$RUNS_DIR" 2>/dev/null
    fi
    [[ -d "$RUNS_DIR" ]] || return 1
    chmod 0700 "$RUNS_DIR" 2>/dev/null
    if [[ $IS_ROOT -eq 1 ]]; then
        chown "$SPLUNK_USER:$SPLUNK_GROUP" "$RUNS_DIR" 2>/dev/null
    elif [[ "$(stat -c '%U:%G' "$RUNS_DIR" 2>/dev/null)" != "$SPLUNK_USER:$SPLUNK_GROUP" ]]; then
        log WARNING "session mode: $RUNS_DIR is not owned by $SPLUNK_USER:$SPLUNK_GROUP (owner $(stat -c '%U:%G' "$RUNS_DIR" 2>/dev/null || echo '?')) — RENAMED markers may not be writable. Admin fix: sudo chown $SPLUNK_USER:$SPLUNK_GROUP $RUNS_DIR"
    fi
    return 0
}

# session_run_header_indexes FILE — print the header's indexes=<csv> (empty
# when FILE is not a session run file).
session_run_header_indexes() {
    sed -n 's/^# bucket_roller session run [^ ]* run_id=[^ ]* phase=[^ ]* indexes=\([^ ]*\) created=.*/\1/p' "$1" 2>/dev/null | head -1
}

# session_run_zero_row_indexes FILE — print the header-requested indexes that
# contributed ZERO PRE data rows to FILE (v1.6.3 truncation-incident guard:
# the old maxinputs=5000 cap silently truncated the dbinspect pipeline, so a
# requested index could end up with no PRE rows while the filesystem-per-index
# rename still touched it). Empty output = every requested index has rows.
session_run_zero_row_indexes() {
    local f="$1" hdr idx
    hdr="$(session_run_header_indexes "$f")"
    [[ -n "$hdr" ]] || return 0
    local IFS=','
    for idx in $hdr; do
        [[ -n "$idx" ]] || continue
        if ! awk -F'\t' -v i="$idx" '!/^#/ && $1==i {found=1; exit} END{exit !found}' "$f" 2>/dev/null; then
            printf '%s\n' "$idx"
        fi
    done
    return 0
}

# session_run_is_incomplete FILE — rc 0 when FILE is a session run file
# WITHOUT a VERIFIED marker (incomplete = discoverable).
session_run_is_incomplete() {
    local f="$1"
    [[ -f "$f" ]] || return 1
    head -1 "$f" 2>/dev/null | grep -q '^# bucket_roller session run ' || return 1
    ! grep -q '^# phase=VERIFIED' "$f" 2>/dev/null
}

# session_mark_run FILE PHASE DETAIL — append a phase marker comment line
# (best effort; rc non-zero when the file is not writable).
session_mark_run() {
    local f="$1" phase="$2" detail="${3:-}"
    printf '# phase=%s %s by=bucket_roller.sh v%s pid=%d%s\n' \
        "$phase" "$(date -Iseconds)" "$VERSION" "$$" "${detail:+ $detail}" \
        >> "$f" 2>/dev/null
}

# session_discover_runs INDEX — print the paths of the INCOMPLETE session run
# files carrying rows for INDEX (run-id lexicographic order — run_<UTCts>[_N]
# names sort naturally; marking order is cosmetic). Used by the --session
# rename half to mark the runs it follows; brverify (python) carries its own
# copy of this discovery for the verify side.
session_discover_runs() {
    local idx="$1" f hdr
    [[ -d "$RUNS_DIR" ]] || return 0
    for f in "$RUNS_DIR"/*.tsv; do
        [[ -f "$f" ]] || continue
        session_run_is_incomplete "$f" || continue
        hdr="$(session_run_header_indexes "$f")"
        [[ -n "$hdr" ]] || continue
        case ",$hdr," in
            *",$idx,"*) printf '%s\n' "$f" ;;
        esac
    done
    return 0
}

# bucket_name_has_guid NAME — rc 0 when NAME contains a valid GUID ANYWHERE.
# Single source of truth for legacy detection, shared by the list functions
# below and the rename loop in append_guid_to_buckets (v1.4.0 rename-guard
# fix). Regex = the exact one list_nonclustered_indexes has always used
# inline: [0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-
# [0-9A-Fa-f]{12} (grep -E — same engine as the original inline check).
# Post-join semantics: a LEGACY bucket dir carries NO GUID anywhere in its
# name; CLUSTERED buckets always carry one (their own foreign GUID or the
# instance GUID) — so "contains a GUID" is exactly the skip test that
# protects foreign-GUID cluster buckets from rename. Idempotency: a bucket
# this tool renames ends with the instance GUID -> contains a GUID -> is
# skipped on every re-run.
bucket_name_has_guid() {
    printf '%s' "$1" | grep -Eq '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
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
                    # Legacy = no valid GUID anywhere in the dir name (shared
                    # helper — same regex as before, now one source of truth).
                    if ! bucket_name_has_guid "$bucket_name"; then
                        found=1
                        break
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
                    # Legacy = no valid GUID anywhere in the dir name (shared
                    # helper — same regex as before, now one source of truth).
                    if ! bucket_name_has_guid "$bucket_name"; then
                        found=1
                        break
                    fi
                    ;;
            esac
        done
        if [ "$found" -eq 1 ]; then
            printf "%s\n" "$idx"
        fi
    done
}

# rest_curl USER PASS URL [curl args...] — authenticated REST call with the
# secret kept out of argv/echo/logs (v1.3.2 hard constraint). The basic-auth
# credential is base64-encoded into an Authorization header fed to curl via
# --config - (STDIN): no temp file, no `curl -u user:pass` argv exposure. The
# base64 alphabet is config-file-safe for any credential content (spaces,
# quotes, backslashes included). Preemptive basic auth: splunkd answers an
# unauthenticated request with 401 + WWW-Authenticate: Basic (live-probed on
# p1 9.4.16) and accepts the header on first contact. curl's own exit code is
# the function's return code; curl's stdout passes through.
rest_curl() {
    local user="$1" pass="$2" url="$3" b64
    shift 3
    command -v curl >/dev/null 2>&1 || { echo "rest: curl not available" >&2; return 1; }
    b64=$(printf '%s' "${user}:${pass}" | base64 | tr -d '\n')
    printf 'header = "Authorization: Basic %s"\n' "$b64" |
        curl -sk --config - "$@" "$url"
}

# rest_roll_hot INDEX — POST the local management REST endpoint that rolls an
# index's hot buckets to warm. v1.3.2 FIX (p1 clicktest 2026-12-21, fresh-host
# critical): this used to run `splunk _internal call /data/indexes/<i>/
# roll-hot-buckets` as the splunk user — that CLI form needs an interactive
# splunk session, which a fresh host does not have and EVERY splunkd restart
# invalidates (clicktest runs 1-2 logged ROLL_HOT_ERROR for exactly this
# reason; the run continued, renames/parity still passed). The REST form is
# session-independent and uses the ALREADY-RESOLVED management credentials
# (flags > env > credential file — the script's single resolution point).
# Endpoint evidence (live probe, p1 Splunk 9.4.16): the top-level
# /data/indexes/<i>/roll-hot-buckets path is NOT served (405/404); the endpoint
# is POST /services/data/indexes/<i>/roll-hot-buckets (401 + Basic challenge
# when unauthenticated). Returns: 0 = HTTP 200; 3 = no management credentials
# (caller names them honestly); other non-zero = transport failure (curl rc)
# or HTTP != 200 (diagnostic on stderr, never the secret).
rest_roll_hot() {
    local index="$1" code crc b64
    if [[ -z "$MGMT_USER" || -z "$MGMT_PASS" ]]; then
        echo "rest: no management credentials (set SPLUNK_MGMT_USER/SPLUNK_MGMT_PASS or --mgmt-user/--mgmt-pass, or the credential file)" >&2
        return 3
    fi
    command -v curl >/dev/null 2>&1 || { echo "rest: curl not available" >&2; return 1; }
    b64=$(printf '%s' "${MGMT_USER}:${MGMT_PASS}" | base64 | tr -d '\n')
    code=$(printf 'header = "Authorization: Basic %s"\n' "$b64" |
        curl -sk --config - --max-time 30 -X POST -o /dev/null -w '%{http_code}' \
            "https://${MGMT_HOST}:${MGMT_PORT}/services/data/indexes/${index}/roll-hot-buckets" 2>/dev/null)
    crc=$?
    if [[ $crc -ne 0 ]]; then
        echo "rest: roll-hot-buckets transport failure (curl rc=$crc)" >&2
        return "$crc"
    fi
    if [[ "$code" != "200" ]]; then
        echo "rest: roll-hot-buckets returned HTTP $code (endpoint/auth problem?)" >&2
        return 1
    fi
    return 0
}

# Roll hot buckets to warm (v1.3.2: REST, not the session-bound splunk CLI —
# see rest_roll_hot). Audit action types unchanged (ROLL_HOT / ROLL_HOT_ERROR);
# the detail now names the endpoint actually called.
roll_hot_buckets() {
    local index="$1"
    local rc
    selindex="$1"
    singlePath="$SPLUNK_DB/$index/db "
    findIdxPath+=$singlePath
    if rest_roll_hot "$index"; then
        audit ROLL_HOT "$index" "REST POST /services/data/indexes/$index/roll-hot-buckets"
    else
        rc=$?
        if [[ $rc -eq 3 ]]; then
            log ERROR "roll-hot-buckets SKIPPED for index $index: no management credentials (set SPLUNK_MGMT_USER/SPLUNK_MGMT_PASS or --mgmt-user/--mgmt-pass, or put them in the credential file) — hot buckets were NOT rolled"
            audit ROLL_HOT_ERROR "$index" "REST POST /services/data/indexes/$index/roll-hot-buckets FAILED no-credentials (hot buckets not rolled)"
        else
            log ERROR "roll-hot-buckets REST call FAILED for index $index (rc=$rc)"
            audit ROLL_HOT_ERROR "$index" "REST POST /services/data/indexes/$index/roll-hot-buckets FAILED rc=$rc"
        fi
    fi
    echo "Rolling Bucket $1..."
    sleep 4
}


# Append GUID to buckets
# v1.4.0 rename-guard fix (post-join data-corruption bug): the skip test used
# to be "name does NOT end with _<instance-guid>" — a new CLUSTER bucket (dir
# name carrying its OWN foreign GUID, e.g. rb_..._486EDD01-... after the
# indexer joined a cluster) did not match that test, so the instance GUID got
# APPENDED to it: double-GUID corruption. The skip test is now "name CONTAINS
# a valid GUID anywhere" (bucket_name_has_guid — the same detection the list
# functions use; clustered buckets always carry one). Idempotency preserved:
# a bucket this loop renames ends with the instance GUID -> contains a GUID
# -> skipped on every re-run. Skips stay quiet per bucket: at most ONE
# additive summary audit row per index (GUID_SKIP, with the count) — never
# per-bucket spam. Existing audit shapes (GUID_RENAME / GUID_RENAME_ERROR)
# are byte-identical.
append_guid_to_buckets() {
    local index="$1"
    local guid="$2"
    local idx_path="$SPLUNK_DB/$index/db"
    local rc
    local skipped=0
    shopt -s nullglob
    for bucket in "$idx_path"/*; do
        [[ ! -d "$bucket" ]] && continue
        bucket_name=$(basename "$bucket")
        # Only operate on db_*, rb_*, tb_* (not hot buckets)
        if [[ "$bucket_name" == db_* || "$bucket_name" == rb_* || "$bucket_name" == tb_* ]]; then
            # Skip anything that already carries a valid GUID ANYWHERE in the
            # name (clustered / foreign-GUID buckets — never append; this is
            # also what makes re-runs idempotent).
            if bucket_name_has_guid "$bucket_name"; then
                skipped=$((skipped + 1))
            elif mv "$bucket" "${bucket}_$guid"; then
                audit GUID_RENAME "$index" "$bucket_name -> ${bucket_name}_$guid"
            else
                rc=$?
                log ERROR "rename FAILED: $idx_path/$bucket_name -> ${bucket_name}_$guid (rc=$rc)"
                audit GUID_RENAME_ERROR "$index" "mv FAILED: $bucket_name -> ${bucket_name}_$guid rc=$rc"
            fi
        fi
    done
    shopt -u nullglob
    if [[ $skipped -gt 0 ]]; then
        audit GUID_SKIP "$index" "skipped=$skipped bucket dir(s) already carry a GUID (clustered/foreign) — left untouched"
    fi
}

# Detection-only thaweddb disclosure (v1.4.0 item D). <index>/thaweddb/ is
# Splunk's restore path for archived/frozen buckets: thawed data is exempt
# from the aging scheme, does not count against the license, and is NOT
# replicated in a cluster. The migration deliberately does NOT touch it —
# renaming mid-run is riskier than the db/colddb path (manifest references,
# per-peer semantics) — so this pass RENAMES/MOVES/CHMODS NOTHING. It only
# DETECTS legacy (non-GUID-suffixed) bucket dirs and discloses them honestly:
# ONE audit WARN per index (action THAWEDDB_NOTE; index in the target_index
# field, count + path list in the detail, list capped at 5 entries like the
# parity missing-detail) + a paired main-log WARNING. Zero found (the normal
# case — thaweddb is usually empty) -> completely silent. Bucket prefixes and
# the suffix convention are the ones append_guid_to_buckets uses (db_*/rb_*/
# tb_*, migrated iff the name ends with the instance GUID from get_guid).
# Read-only: safe in both privilege modes; missing/empty/unreadable thaweddb
# never errors or crashes the run.
detect_thaweddb_legacy() {
    local index="$1" guid="$2"
    local thawed_dir="$SPLUNK_DB/$index/thaweddb"
    local bucket bucket_name count=0 shown=0 shown_paths=""
    # Defensive: without an instance GUID legacy-ness cannot be judged. (The
    # main flow exits 1 on an empty GUID before this pass is ever reached.)
    [[ -n "$guid" ]] || return 0
    [[ -d "$thawed_dir" ]] || return 0
    if [[ ! -r "$thawed_dir" ]]; then
        log DEBUG "thaweddb detection for index $index skipped: $thawed_dir exists but is not readable by $(id -un 2>/dev/null || echo "uid=$EUID") — detection-only pass, nothing renamed"
        return 0
    fi
    shopt -s nullglob
    for bucket in "$thawed_dir"/*; do
        [[ -d "$bucket" ]] || continue
        bucket_name=$(basename "$bucket")
        case "$bucket_name" in
            db_*|rb_*|tb_*)
                # Same suffix convention as append_guid_to_buckets: a bucket is
                # migrated iff its name ends with the instance GUID.
                [[ "$bucket_name" == *"_${guid}" ]] && continue
                count=$((count + 1))
                if [[ $shown -lt 5 ]]; then
                    shown_paths="${shown_paths:+$shown_paths }$thawed_dir/$bucket_name"
                    shown=$((shown + 1))
                fi
                ;;
        esac
    done
    shopt -u nullglob
    if [[ $count -gt 0 ]]; then
        local detail="count=$count legacy non-GUID bucket dir(s) in $thawed_dir paths=[$shown_paths]"
        if [[ $count -gt $shown ]]; then
            detail="$detail ...+$((count - shown)) more"
        fi
        detail="$detail — detection-only: thaweddb is Splunk's restore path (NOT renamed, NOT moved by this tool)"
        log WARNING "index $index: $count legacy non-GUID bucket dir(s) found in $thawed_dir — thaweddb is deliberately NOT migrated (Splunk's restore path); detection-only note audited as THAWEDDB_NOTE."
        audit THAWEDDB_NOTE "$index" "$detail"
    fi
    return 0
}

# Microwave cold buckets (explicit loop so every move is audited; behavior
# identical to the original `find ... -exec mv`: db_* dirs from colddb that do
# NOT already end in a GUID are moved into db/)
microwave_cold() {
    local index="$1"
    local guid="$2"
    local idx_cold_path="$SPLUNK_DB/$index/colddb"
    local idx_path="$SPLUNK_DB/$index/db"
    local rc

    shopt -s nullglob
    for bucket in "$idx_cold_path"/db_*; do
        [[ -d "$bucket" ]] || continue
        bucket_name=$(basename "$bucket")
        # Skip buckets whose name already ends in a GUID (same filter as the
        # original find: ! -regex '.*/db_.*_<guid>$')
        if [[ "$bucket_name" =~ ^db_.*_[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
            continue
        fi
        if mv "$bucket" "$idx_path/"; then
            audit COLD_TO_WARM "$index" "$bucket_name -> $idx_path/$bucket_name"
        else
            rc=$?
            log ERROR "cold-to-warm move FAILED: $idx_cold_path/$bucket_name -> $idx_path/ (rc=$rc)"
            audit COLD_TO_WARM_ERROR "$index" "mv FAILED: $bucket_name -> $idx_path/ rc=$rc"
        fi
    done
    shopt -u nullglob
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
    echo "Alternatively run following SPL on the Searchhead-Cluster to review this run's proofs (all of them land in index=bucket_roller — sourcetypes bucket_roller:audit, bucket_roller:eventcount and bucket_roller:replication):"
    echo
    echo "=============================================="
    echo "index=bucket_roller sourcetype=bucket_roller:replication"
    echo "| stats count by rp_guid rp_verdict"
    echo "=============================================="
}

# Pretty header
print_header() {
    echo -e "${CYAN}${BOLD}"
    echo "=============================================="
    echo "   Splunk Hot-to-Warm & GUID Append Utility   "
    echo "   version $VERSION"
    echo "=============================================="
    echo -e "${NC}"
}

# ----------------------------------------------------------------------------
# Feature B — eventcount parity via dbinspect over REST (localhost by default)
# ----------------------------------------------------------------------------

# json_field FIELD JSON — print the scalar value of "FIELD": ... from JSON text
# (bare number or quoted string; empty when the key is absent). Search-job polling
# must not assume jq; Splunk 9.4.x job JSON exposes isDone/isFailed/isFinalized/
# dispatchState — there is NO isReady field on 9.4.x (lab-verified on 9.4.16:
# zero occurrences in /services/search/jobs/<sid> responses).
json_field() {
    printf '%s' "$2" | tr ',' '\n' | grep -m1 "\"$1\"[[:space:]]*:" |
        sed 's/^[^:]*:[[:space:]]*//' |
        sed 's/^"\([^"]*\)".*/\1/; t; s/[,}[:space:]]*$//'
}

# rest_csv SPL host port user pass
# Runs an async search job and prints the results as CSV (header + rows).
# Returns non-zero on any failure; prints nothing on success-only path.
rest_csv() {
    local spl="$1" host="$2" port="$3" user="$4" pass="$5"
    local base="https://${host}:${port}"
    local resp sid tries=0

    command -v curl >/dev/null 2>&1 || { echo "rest: curl not available" >&2; return 1; }

    # v1.3.2: credentials go through rest_curl (base64 Authorization header via
    # curl --config - from stdin) — the secret never appears in argv/echo/logs.
    resp=$(rest_curl "$user" "$pass" "${base}/services/search/jobs" \
        --max-time 30 \
        --data-urlencode "search=${spl}" \
        --data-urlencode "earliest_time=0" \
        --data-urlencode "output_mode=json" 2>/dev/null) || return 1

    # Extract sid from JSON ("sid":"...") or XML (<sid>...</sid>) response
    sid=$(printf '%s' "$resp" | grep -o '"sid"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    if [[ -z "$sid" ]]; then
        sid=$(printf '%s' "$resp" | grep -o '<sid>[^<]*</sid>' | head -1 | sed 's/<[^>]*>//g')
    fi
    if [[ -z "$sid" ]]; then
        echo "rest: no sid in response (auth/endpoint problem?)" >&2
        return 1
    fi

    # Wait for the job to FINISH: poll isDone and bail out early on isFailed.
    # 9.4.x returns JSON booleans ("isDone":true / "isFailed":false; older
    # releases used 1/0 — accept both). (The pre-1.3.1 gate polled isReady,
    # which 9.4.x does not have, so every query burned the full budget and
    # returned ERROR. Note: isFinalized stays false even after
    # dispatchState=DONE on 9.4.16 — the completion signal is isDone.)
    # Budget: the loop polls at most ready_tries+1 = 31 times (ready_tries 1s
    # sleeps between polls). Worst case per poll = curl hitting its 5s max-time,
    # so the hard ceiling per query = 31*5s curl + 30*1s sleep = ~185s — exactly
    # what the timeout message spells out (the pre-round-2 formula said ~180s,
    # off by the 31st poll). In practice dbinspect jobs finish in <2s on the lab
    # cluster, so a full verify typically completes in well under a minute; the
    # ceiling only binds when the CM itself stops answering. The timeout message
    # reports MEASURED elapsed time next to the ceiling (measured: ~31s/pair when
    # curl answers fast — 31 fast polls dominated by the 1s sleeps).
    local ready_tries=30 ready_to=5 job_json is_done is_failed t0 elapsed
    t0=$(date +%s)
    while :; do
        job_json=$(rest_curl "$user" "$pass" "${base}/services/search/jobs/${sid}?output_mode=json" \
            --max-time "$ready_to" 2>/dev/null)
        is_done=$(json_field isDone "$job_json")
        is_failed=$(json_field isFailed "$job_json")
        if [[ "$is_failed" == "1" || "$is_failed" == "true" ]]; then
            echo "rest: search job $sid failed (isFailed)" >&2
            return 1
        fi
        if [[ "$is_done" == "1" || "$is_done" == "true" ]]; then
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -gt $ready_tries ]]; then
            elapsed=$(( $(date +%s) - t0 ))
            echo "rest: search job $sid not finished within ${elapsed}s (hard budget ~$(( (ready_tries + 1) * ready_to + ready_tries ))s)" >&2
            return 1
        fi
        sleep 1
    done

    rest_curl "$user" "$pass" "${base}/services/search/jobs/${sid}/results?output_mode=csv&count=50000" \
        --max-time 30 2>/dev/null
}

# take_eventcount_snapshot LABEL OUTFILE
# Writes per-bucket rows plus a TOTAL line. Without credentials: PENDING rows,
# never a crash.
# Row format (tab-delimited), v1.4.0 ADDITIVE extension of the v1.3.x layout:
#   index<TAB>bucketId<TAB>eventCount            (first three columns UNCHANGED)
#   ... <TAB>creationTime<TAB>localId<TAB>bucketState   (new in v1.4.0)
#   ... <TAB>pre_legacy                          (new in v1.4.0 — 7th column)
#     PRE rows: 1 = the bucket dir name carried NO valid GUID anywhere at PRE
#     time (legacy — exactly what the run renames), 0 = it already carried one
#     (clustered: foreign or instance GUID). POST rows: BLANK (trailing tab,
#     empty field) — the flag is a PRE-time property only. Column contract
#     pinned with the parity view: transforms.conf br-extract-eventcount-row
#     tolerates blank/absent trailing groups; TOTAL/PENDING row shapes are
#     UNCHANGED (byte-identical to v1.4.0 tip).
#
# pre_legacy detection source — DECIDED WITH EVIDENCE (fixture t2 tests BOTH
# shapes): the dbinspect `path` field (the bucket dir path splunkd itself
# reports), basename-checked against the shared GUID regex. Chosen over a
# filesystem listing of $SPLUNK_DB/<idx>/db at snapshot time because:
#   (1) per-row consistency — the flag rides the SAME dbinspect row as the
#       counts; a separate filesystem walk could race splunkd's own bucket
#       operations between query and listing;
#   (2) no fragile name<->row matching — a listing would have to join dir
#       names to rows via localId/startEpoch, and dir-name epoch ordering
#       varies by prefix (p1 orders end-then-start — see the localId note
#       below); the path field IS the dir name;
#   (3) proven on p1 9.4.16 — the replication feature already queries `path`
#       in production shape (rc_query_rows: table bucketId path splunk_server;
#       clicktest evidence commit 61763e3, 113 PASS verdicts).
# dbinspect covers db/ AND colddb/ locations — the flag is about the NAME,
# not the location. Degenerate corner: a row whose path field is empty/
# absent cannot be judged -> flagged 1 (legacy): the conservative direction
# (a false legacy inclusion can only over-scope parity; a false exclusion
# would hide real bucket loss).
#
# v1.4.0 (Item C) — per-bucket identity for SCOPED parity. Empirical evidence
# (live p1, Splunk 9.4.16, dbinspect via REST):
#   - bucketId = <index>~<localId>~<guId>. The guId segment is the bucket
#     directory's GUID suffix, which append_guid_to_buckets CHANGES (it renames
#     db_*/rb_*/tb_* by appending _<guid>) — so bucketId is NOT stable across a
#     run, and (creationTime, localId) is the stable pair instead.
#   - localId = the 3rd numeric component of the bucket directory name
#     (db_<end>_<start>_<localId>[_<guid>]; p1 orders end-then-start) and equals
#     bucketId's 2nd segment — extracted here via bucketId (API-level field,
#     prefix-agnostic: db_/rb_/tb_/hot_v1_ all agree).
#   - creationTime = dbinspect startEpoch (authoritative; the directory name
#     carries it too but with end/start ordering that varies by prefix).
#   - state: hot|warm|cold. Hot buckets keep ingesting until roll-hot, so the
#     comparison (and the parity view) scopes them OUT.
take_eventcount_snapshot() {
    local label="$1" outfile="$2"
    local idx spl out rc grand idx_sum scoped_grand scoped_n
    local -a pending_idx=()

    {
        printf '# bucket_roller %s eventcount snapshot v%s %s\n' "$label" "$VERSION" "$(date -Iseconds)"
        printf '# index\tbucketId\teventCount\tcreationTime\tlocalId\tbucketState\tpre_legacy\tdirName\n'
    } > "$outfile"
    # All later writes are appends (mode preserved), so one chmod covers the file.
    make_readable "$outfile"

    if [[ -z "$MGMT_USER" || -z "$MGMT_PASS" ]]; then
        {
            printf '# PENDING: no credentials — set SPLUNK_MGMT_USER/SPLUNK_MGMT_PASS or use --mgmt-user/--mgmt-pass\n'
            printf 'PENDING\t-\t-\t-\t-\t-\n'
        } >> "$outfile"
        audit SNAPSHOT "$label" "PENDING no-credentials"
        return 2
    fi

    grand=0; scoped_grand=0; scoped_n=0
    for idx in "${selected_indexes[@]}"; do
        # One dbinspect per index; localId extracted from bucketId's 2nd segment
        # (see function header). CSV columns: bucketId,startEpoch,local,eventCount,state,path
        spl="| dbinspect index=${idx} | eval local=replace(bucketId,\"^[^~]+~([0-9]+)~.*\",\"\\\\1\") | table bucketId,startEpoch,local,eventCount,state,path"
        out=$(rest_csv "$spl" "$MGMT_HOST" "$MGMT_PORT" "$MGMT_USER" "$MGMT_PASS")
        rc=$?
        if [[ $rc -ne 0 || -z "$out" ]]; then
            echo -e "${YELLOW}eventcount ${label}: dbinspect query failed for index ${BOLD}${idx}${NC}${YELLOW} — recording PENDING${NC}"
            printf '%s\tPENDING\t-\t-\t-\t-\n' "$idx" >> "$outfile"
            pending_idx+=("$idx")
            audit SNAPSHOT "$label" "index=$idx PENDING query-failed"
            continue
        fi
        # The awk below emits per-bucket rows plus a trailing TOTAL_IDX marker;
        # split them: rows into the file, sums into the totals. Scoped sums skip
        # hot/active buckets (their counts are still in flux until roll-hot —
        # unchanged v1.4.0 SNAPSHOT-audit semantics; the PARITY comparison adds
        # the legacy-only scope on top of this, see compare_eventcount_snapshots).
        # 7th column pre_legacy: 1/0 on PRE rows from the dbinspect path field
        # (basename carries NO valid GUID anywhere -> legacy), BLANK on POST
        # rows. 8th column dirName (v1.4.0 PARITY_DETAIL): the path basename —
        # the bucket directory name Splunk reported at THAT snapshot (PRE: the
        # legacy name; POST: the renamed name). EMPTY when the query returned no
        # path (PARITY_DETAIL then falls back to bucketId identity for that row).
        # The GUID pattern is written WITHOUT {n,m} intervals (single-char
        # class concatenation) so every awk dialect parses it (mawk <1.3.4 has
        # no interval support; the shipped tool must not depend on one).
        idx_sum=$(printf '%s\n' "$out" | awk -F, -v idx_var="$idx" -v lab="$label" '
            function guid_in(s,   h) {
                h = "[0-9A-Fa-f]"
                return (s ~ h h h h h h h h "-" h h h h "-" h h h h "-" h h h h "-" h h h h h h h h h h h h)
            }
            NR>1 {
                gsub(/"/, "", $1); gsub(/"/, "", $2); gsub(/"/, "", $3); gsub(/"/, "", $4); gsub(/"/, "", $5); gsub(/"/, "", $6)
                if ($4 ~ /^[0-9]+$/) {
                    np = split($6, pp, "/")
                    dn = (np > 0) ? pp[np] : ""
                    pl = (dn == "" || !guid_in(dn)) ? 1 : 0
                    plf = (lab == "PRE") ? pl : ""
                    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", idx_var, $1, $4, $2, $3, $5, plf, dn
                    s += $4
                    if ($5 != "hot" && $5 != "active") { sc += $4; sn++ }
                }
            } END { printf "TOTAL_IDX\t%d\t%d\t%d\n", s+0, sc+0, sn+0 }')
        printf '%s\n' "$idx_sum" | grep -v '^TOTAL_IDX' >> "$outfile"
        grand=$((grand + $(printf '%s\n' "$idx_sum" | sed -n 's/^TOTAL_IDX\t\([0-9]*\)\t.*/\1/p')))
        scoped_grand=$((scoped_grand + $(printf '%s\n' "$idx_sum" | sed -n 's/^TOTAL_IDX\t[0-9]*\t\([0-9]*\)\t.*/\1/p')))
        scoped_n=$((scoped_n + $(printf '%s\n' "$idx_sum" | sed -n 's/^TOTAL_IDX\t[0-9]*\t[0-9]*\t\([0-9]*\)/\1/p')))
    done

    printf 'TOTAL\t-\t%d\t-\t-\t-\n' "$grand" >> "$outfile"
    audit SNAPSHOT "$label" "indexes=${#selected_indexes[@]} total=$grand scoped=$scoped_grand scoped_buckets=$scoped_n pending=${#pending_idx[@]}"
    return 0
}

# compare_eventcount_snapshots -> sets PARITY_FAIL=1 on a TRUE mismatch; sets
# PARITY_PENDING=1 when the comparison is partial (some index PENDING).
# Console summary + audit entries.
#
# v1.4.0 (Item C) — SCOPED parity, sound on live indexes: the comparison is
# restricted to LEGACY buckets at PRE time, matched POST by
# (creationTime, localId):
#   - scope = PRE rows with pre_legacy=1 AND not hot/active. The legacy-only
#     half is the user's core requirement: the run renames EXACTLY the bucket
#     dirs that carried no GUID at PRE — new-cluster warm/cold buckets at PRE
#     (pre_legacy=0) are NOT migrated, so they are OUT of scope; including
#     them would false-FAIL as "missing" whenever one rolls between the two
#     snapshots. The hot/active half is unchanged: those keep ingesting until
#     roll-hot, so a PRE-vs-POST difference there is expected growth, not loss.
#   - POST matching stays on (creationTime, localId) and iteration is
#     PRE-keys-only: NEW POST buckets (no PRE counterpart) never enter the
#     comparison — incoming events land in fresh buckets between the two
#     snapshots; that is what makes parity sound while the index is live.
#   - a scoped PRE bucket MISSING at POST is a hard FAIL with detail (the
#     migration must never drop a bucket); count mismatches are FAIL too
#     (strict equality on the scoped totals).
#   - bucketId is deliberately NOT the match key: GUID_RENAME rewrites it
#     (guId segment); (creationTime, localId) survives every rename/move.
#   - console: the per-index totals line is KEPT, plus ONE additive line per
#     index — legacy=N matched=N mismatched=N missing=N (per-bucket pairwise
#     view; missing-detail cap unchanged at 5 + "...+N more"). Existing audit
#     row shapes (PARITY per-index, PARITY TOTAL, SNAPSHOT) stay byte-identical.
#   - v1.4.0 AUDIT addition — PARITY_DETAIL: ONE audit-only line per compared
#     legacy bucket (the customer ask: the legacy dir name + its eventcount vs
#     the renamed dir name + its eventcount + the verdict), emitted per index
#     right BEFORE that index's aggregate PARITY row, sorted by localId. SAME
#     scope + join as above (legacy-at-PRE, hot/active out, PRE-keys-only);
#     PENDING-side indexes emit NOTHING (their POST side is unknown — never
#     guess MISSING). Dir names come from the snapshots' dirName column (the
#     dbinspect path basename recorded at each snapshot — the REAL dir names
#     Splunk reported, no reconstruction); rows without it (pre-v1.4.0 /
#     path-less) fall back to "<bucketId> (creationTime=<C>, localId=<L>)".
#     Console output is UNCHANGED by this addition (audit is the record).
#
# Pending-awareness (unchanged): a failed dbinspect query silently drops that
# index's events from one side's snapshot, so whenever ANY index is PENDING the
# grand comparison is restricted to indexes present-and-numeric on BOTH sides.
# If no index remains comparable, parity is reported PENDING (not FAIL).
compare_eventcount_snapshots() {
    local pre_file="$PRE_TSV" post_file="$POST_TSV"
    local mismatch=0
    local any_pending=0 pending_n=0 comp_n=0 comp_pre=0 comp_post=0
    local g_pre=0 g_post=0
    local per_index idx p q missn missdetail buckets legn matn mismn
    local parity_detail didx dline

    echo -e "${CYAN}Comparing eventcount snapshots (pre vs post — scoped to LEGACY buckets at PRE)...${NC}"

    # Per-index view from both snapshot files. For every index: the scoped PRE
    # total, the POST total of buckets MATCHED by (creationTime, localId), the
    # count of scoped PRE buckets missing at POST, the pairwise counts
    # (legacy / matched / mismatched), the scoped bucket count, and the
    # missing-bucket identity detail LAST (empty detail must not collapse
    # fields under IFS=tab read). PENDING rows (query failed / no data) mark
    # the index non-comparable. Output columns:
    #   idx<TAB>pre<TAB>post<TAB>missing_n<TAB>legacy_n<TAB>matched_n<TAB>mismatched_n<TAB>scoped_buckets<TAB>missing_detail
    per_index=$(awk -F'\t' '
        FNR == 1 { fi++ }
        $1 != "index" && $1 != "PENDING" && $1 !~ /^#/ && $1 != "TOTAL" {
            if ($2 == "PENDING" || $3 == "-") { pend[$1] = 1; next }
            if ($3 !~ /^[0-9]+$/) next
            if (NF >= 6) {
                if ($4 !~ /^[0-9]+$/ || $5 !~ /^[0-9]+$/) next
                ct = $4; lc = $5; st = $6
                # 7th column pre_legacy (v1.4.0): 1 = legacy at PRE (in scope),
                # 0 = already GUIDed (clustered — out of scope). A row without
                # the column (pre-v1.4.0 snapshot) defaults to 1 — the v1.4.0
                # tip semantics, and what the parity view does for null
                # ec_pre_legacy.
                pl = (NF >= 7) ? $7 : "1"
            } else if ($4 == "" && $5 == "") {
                ct = "-"; lc = "-"; st = ""; pl = "1"   # pre-v1.4.0 3-column row: per-index identity
            } else {
                next
            }
            key = $1 "|" ct "|" lc
            idxs[$1] = 1
            if (fi == 1) {
                # LEGACY-only scope: pre_legacy=1 AND not hot/active. New-
                # cluster buckets (pre_legacy=0) are never renamed by the run
                # and must not false-FAIL when they roll between snapshots.
                if (pl == "1" && st != "hot" && st != "active") {
                    pre_s[key] += $3; pre_sc[$1] += $3; pre_n[$1]++
                }
            } else {
                post_s[key] += $3
            }
        }
        END {
            for (i in pend) idxs[i] = 1
            n = 0
            for (i in idxs) list[++n] = i
            for (a = 1; a <= n; a++) for (b = a + 1; b <= n; b++) if (list[a] > list[b]) { t = list[a]; list[a] = list[b]; list[b] = t }
            for (a = 1; a <= n; a++) {
                i = list[a]
                if (i in pend) { printf "%s\tPENDING\t-\t-\t-\t-\t-\t-\t-\n", i; continue }
                sc_pre = (i in pre_sc) ? pre_sc[i] : 0
                sc_post = 0; missn = 0; miss = ""; matn = 0; mismn = 0
                for (k in pre_s) {
                    split(k, ka, "|")
                    if (ka[1] != i) continue
                    if (k in post_s) {
                        sc_post += post_s[k]
                        # pairwise verdict per legacy bucket (console line)
                        if (post_s[k] == pre_s[k]) matn++; else mismn++
                    } else {
                        missn++
                        if (missn <= 5) miss = miss (miss == "" ? "" : ", ") ka[2] "/" ka[3]
                    }
                }
                if (missn > 5) miss = miss ", ...+" (missn - 5) " more"
                printf "%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\n", i, sc_pre, sc_post, missn, (i in pre_n) ? pre_n[i] : 0, matn, mismn, (i in pre_n) ? pre_n[i] : 0, miss
            }
        }
    ' "$pre_file" "$post_file")

    # PARITY_DETAIL pass (v1.4.0 audit addition): ONE line per compared legacy
    # bucket, tab-separated <index><TAB><detail>, indexes in the same sorted
    # order as the aggregate pass and — within an index — sorted by localId
    # (numeric, then creationTime). Scoping + join mirror the aggregate awk
    # EXACTLY (same guards, same legacy/hot-active filter, same PRE-keys-only
    # iteration, same pend exclusion), so the detail verdicts can never
    # disagree with the legacy/matched/mismatched/missing tallies. Counts are
    # the per-key SUMS pre_s/post_s — identical to what the aggregate compares.
    # Detail shapes:
    #   MATCH/MISMATCH: <pre-label> eventcount=<N> -> <post-label> eventcount=<N> verdict=<V>
    #   MISSING:        <pre-label> eventcount=<N> -> (absent at POST) verdict=MISSING
    # Labels: the dirName column when present; else the fallback identity
    #   <bucketId> (creationTime=<C>, localId=<L>).
    parity_detail=$(awk -F'\t' '
        FNR == 1 { fi++ }
        $1 != "index" && $1 != "PENDING" && $1 !~ /^#/ && $1 != "TOTAL" {
            if ($2 == "PENDING" || $3 == "-") { pend[$1] = 1; next }
            if ($3 !~ /^[0-9]+$/) next
            if (NF >= 6) {
                if ($4 !~ /^[0-9]+$/ || $5 !~ /^[0-9]+$/) next
                ct = $4; lc = $5; st = $6
                pl = (NF >= 7) ? $7 : "1"
                dn = (NF >= 8) ? $8 : ""
            } else if ($4 == "" && $5 == "") {
                ct = "-"; lc = "-"; st = ""; pl = "1"; dn = ""
            } else {
                next
            }
            key = $1 "|" ct "|" lc
            idxs[$1] = 1
            if (fi == 1) {
                # LEGACY-only scope + hot/active exclusion: identical to the
                # aggregate pass above. Labels come from the FIRST row of a
                # key; counts accumulate per key (duplicate keys degenerate —
                # localId is unique per index in practice).
                if (pl == "1" && st != "hot" && st != "active") {
                    if (!(key in pre_seen)) {
                        pre_seen[key] = 1
                        pre_bid[key] = $2; pre_ct[key] = ct; pre_lc[key] = lc; pre_dn[key] = dn
                    }
                    pre_s[key] += $3
                }
            } else {
                post_s[key] += $3
                if (!(key in post_seen)) {
                    post_seen[key] = 1
                    post_bid[key] = $2; post_dn[key] = dn
                }
            }
        }
        END {
            for (i in pend) idxs[i] = 1
            n = 0
            for (i in idxs) list[++n] = i
            for (a = 1; a <= n; a++) for (b = a + 1; b <= n; b++) if (list[a] > list[b]) { t = list[a]; list[a] = list[b]; list[b] = t }
            for (a = 1; a <= n; a++) {
                i = list[a]
                if (i in pend) continue
                m = 0
                for (k in pre_s) {
                    split(k, ka, "|")
                    if (ka[1] != i) continue
                    kk[++m] = k
                }
                # sort by localId numeric, then creationTime numeric (distinct
                # keys within one index cannot tie on both — key = idx|ct|lc)
                for (c = 1; c <= m; c++) for (d = c + 1; d <= m; d++) {
                    split(kk[c], za, "|"); split(kk[d], zb, "|")
                    if (za[3] + 0 > zb[3] + 0 || (za[3] + 0 == zb[3] + 0 && za[2] + 0 > zb[2] + 0)) { t = kk[c]; kk[c] = kk[d]; kk[d] = t }
                }
                for (c = 1; c <= m; c++) {
                    k = kk[c]
                    split(k, ka, "|")
                    if (pre_dn[k] != "") prelab = pre_dn[k]
                    else prelab = pre_bid[k] " (creationTime=" pre_ct[k] ", localId=" pre_lc[k] ")"
                    if (!(k in post_s)) {
                        printf "%s\t%s eventcount=%d -> (absent at POST) verdict=MISSING\n", i, prelab, pre_s[k]
                        continue
                    }
                    if (post_dn[k] != "") postlab = post_dn[k]
                    else postlab = post_bid[k] " (creationTime=" ka[2] ", localId=" ka[3] ")"
                    if (post_s[k] == pre_s[k]) verdict = "MATCH"
                    else verdict = "MISMATCH"
                    printf "%s\t%s eventcount=%d -> %s eventcount=%d verdict=%s\n", i, prelab, pre_s[k], postlab, post_s[k], verdict
                }
            }
        }
    ' "$pre_file" "$post_file")

    echo "=============================================="
    printf "%-24s %14s %15s  %s\n" "INDEX" "PRE (scoped)" "POST (matched)" "RESULT"
    while IFS=$'\t' read -r idx p q missn legn matn mismn buckets missdetail; do
        [[ -z "$idx" ]] && continue
        if [[ "$p" == "PENDING" ]]; then
            any_pending=1
            pending_n=$((pending_n + 1))
            printf "%-24s %14s %15s  ${YELLOW}%s${NC}\n" "$idx" "-" "-" "PENDING"
            audit PARITY "$idx" "PRE=- POST=- PENDING"
            continue
        fi
        g_pre=$((g_pre + p))
        g_post=$((g_post + q))
        # PARITY_DETAIL (v1.4.0): this index's per-bucket audit lines — emitted
        # BEFORE the aggregate PARITY row below (detail then summary). Audit-
        # only; nothing new on console. PENDING indexes never reach here (the
        # detail pass skips them too).
        while IFS=$'\t' read -r didx dline; do
            [[ "$didx" == "$idx" ]] && audit PARITY_DETAIL "$didx" "$dline"
        done <<< "$parity_detail"
        if [[ "$missn" -gt 0 ]]; then
            printf "%-24s %14s %15s  ${RED}%s${NC}\n" "$idx" "$p" "$q" "FAIL (missing $missn)"
            echo -e "  ${RED}scoped PRE bucket(s) missing at POST (creationTime/localId):${NC} $missdetail"
            audit PARITY "$idx" "PRE=$p POST=$q FAIL missing=$missn detail=$missdetail"
            mismatch=1
        elif [[ "$p" == "$q" ]]; then
            printf "%-24s %14s %15s  ${GREEN}%s${NC}\n" "$idx" "$p" "$q" "PASS"
            audit PARITY "$idx" "PRE=$p POST=$q PASS buckets=$buckets"
        else
            printf "%-24s %14s %15s  ${RED}%s${NC}\n" "$idx" "$p" "$q" "FAIL"
            audit PARITY "$idx" "PRE=$p POST=$q FAIL delta=$((q - p))"
            mismatch=1
        fi
        # ONE additive console line per index: the per-bucket pairwise view.
        # Console-only — the per-bucket AUDIT record is the PARITY_DETAIL pass
        # above (emitted before each index's aggregate row); existing audit
        # shapes stay byte-identical.
        printf "  legacy=%d matched=%d mismatched=%d missing=%d\n" "$legn" "$matn" "$mismn" "$missn"
    done <<< "$per_index"

    if [[ $any_pending -eq 1 ]]; then
        # PENDING on at least one side: compare only indexes numeric on BOTH sides.
        while IFS=$'\t' read -r idx p q _rest; do
            [[ -z "$idx" ]] && continue
            [[ "$p" == "PENDING" || "$q" == "PENDING" ]] && continue
            comp_n=$((comp_n + 1))
            comp_pre=$((comp_pre + p))
            comp_post=$((comp_post + q))
        done <<< "$per_index"
        if [[ $comp_n -eq 0 ]]; then
            # Nothing comparable left — parity is PENDING, never FAIL.
            printf "%-24s %14s %15s  ${YELLOW}%s${NC}\n" "GRAND TOTAL" "-" "-" "PENDING (no comparable indexes)"
            audit PARITY TOTAL "PRE=- POST=- PENDING no-comparable-indexes pending=$pending_n"
            PARITY_PENDING=1
        elif [[ $comp_pre -eq $comp_post ]]; then
            printf "%-24s %14s %15s  ${GREEN}%s${NC}\n" "GRAND TOTAL (partial)" "$comp_pre" "$comp_post" "PASS"
            audit PARITY TOTAL "PARTIAL comparable=$comp_n pending=$pending_n PRE=$comp_pre POST=$comp_post PASS"
            PARITY_PENDING=1
        else
            printf "%-24s %14s %15s  ${RED}%s${NC}\n" "GRAND TOTAL (partial)" "$comp_pre" "$comp_post" "FAIL"
            audit PARITY TOTAL "PARTIAL comparable=$comp_n pending=$pending_n PRE=$comp_pre POST=$comp_post FAIL"
            mismatch=1
        fi
    else
        if [[ "$g_pre" == "$g_post" ]]; then
            printf "%-24s %14s %15s  ${GREEN}%s${NC}\n" "GRAND TOTAL (scoped)" "$g_pre" "$g_post" "PASS"
        else
            printf "%-24s %14s %15s  ${RED}%s${NC}\n" "GRAND TOTAL (scoped)" "$g_pre" "$g_post" "FAIL"
            mismatch=1
        fi
    fi
    echo "=============================================="

    if [[ $mismatch -eq 1 ]]; then
        PARITY_FAIL=1
        echo -e "${RED}${BOLD}EVENTCOUNT PARITY: FAIL${NC} — scoped pre/post totals differ (or buckets went missing). Report files: $pre_file, $post_file"
    elif [[ $PARITY_PENDING -eq 1 ]]; then
        echo -e "${YELLOW}${BOLD}EVENTCOUNT PARITY: PENDING${NC} — $pending_n index(es) not comparable (query failure); grand comparison restricted to comparable indexes. Report files: $pre_file, $post_file"
    else
        audit PARITY TOTAL "PRE=$g_pre POST=$g_post PASS"
        echo -e "${GREEN}${BOLD}EVENTCOUNT PARITY: PASS${NC} — scoped grand total ${g_pre} events preserved across migrated buckets."
    fi
}

# ----------------------------------------------------------------------------
# Feature C — replication proof via cluster-manager dbinspect
# ----------------------------------------------------------------------------

cm_configured() {
    [[ -n "$CM_HOST" && -n "$CM_USER" && -n "$CM_PASS" ]]
}

# v1.6.2 UNIFICATION (owner complaint 2026-12-22: "pending — cluster manager
# not configured" while a CM Setup credential WAS stored): the v1.4.0
# env/flags channel and the v1.6 app-stored credential were two channels,
# one blind to the other. When env/flags/file creds are absent, resolve the
# STORED credential through the SAME Splunk-encrypted source the poller
# uses: cm_replication_poll.py --resolve-for-shell reads app-local then
# system-local passwords.conf and decrypts IN MEMORY via
# splunk.clilib.cli_common.decrypt(setEnv=True) (ciphertext via env, never
# argv). The plaintext travels ONLY on the stdout pipe into these
# UNEXPORTED shell variables — never env, never a process argv (rest_curl
# already feeds curl via --config - stdin), never a log. Sets CRED_SRC
# provenance to "stored". Returns 1 silently when nothing is stored.
resolve_stored_cm() {
    local helper out
    helper="$SPLUNK_HOME/etc/apps/bucket_roller/bin/cm_replication_poll.py"
    [[ -f "$helper" ]] || return 1
    local -a py
    if [[ -x "$SPLUNK_HOME/bin/splunk" ]]; then
        py=("$SPLUNK_HOME/bin/splunk" cmd python3)
    elif [[ -x "$SPLUNK_HOME/bin/python3" ]]; then
        py=("$SPLUNK_HOME/bin/python3")
    else
        return 1
    fi
    out=$(SPLUNK_HOME="$SPLUNK_HOME" SPLUNK_DB="${SPLUNK_DB:-$SPLUNK_HOME/var/lib/splunk}" \
        LD_LIBRARY_PATH="$SPLUNK_HOME/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        "${py[@]}" "$helper" --resolve-for-shell 2>/dev/null) || return 1
    [[ -n "$out" ]] || return 1
    CM_HOST=$(printf '%s\n' "$out" | sed -n '1p')
    CM_PORT=$(printf '%s\n' "$out" | sed -n '2p')
    CM_USER=$(printf '%s\n' "$out" | sed -n '3p')
    CM_PASS=$(printf '%s\n' "$out" | sed -n '4p')
    [[ -n "$CM_HOST" && -n "$CM_PORT" && -n "$CM_USER" && -n "$CM_PASS" ]] || return 1
    CRED_SRC[CM_HOST]="stored"
    CRED_SRC[CM_PORT]="stored"
    CRED_SRC[CM_USER]="stored"
    CRED_SRC[CM_PASS]="stored"
    log INFO "CM credential resolved from the app's encrypted store (CM Setup): ${CM_USER}@${CM_HOST}:${CM_PORT}"
    return 0
}

write_pending_replication() {
    # $1 = reason detail
    # v1.6.4: scope provenance token on every line (rp_scope=frozen) — the
    # proof panels filter on it; pre-1.6.4 rows can never render there.
    {
        printf '# bucket_roller replication proof v%s %s scope=frozen\n' "$VERSION" "$(date -Iseconds)"
        printf '# index\tguid\tbucketId\thosts\thost_list\tverdict\tscope\trun_id\n'
        printf '# PENDING: %s scope=frozen\n' "$1"
    } > "$REPLICATION_TSV"
    make_readable "$REPLICATION_TSV"
    audit REPLICATION - "PENDING $1"
}

# rc_query_rows IDX GUID — ONE dbinspect query against the CM for one
# (index, GUID) pair, row extraction ONLY (no TSV/audit writes — callers
# decide when and what gets reported; used by both the single-shot verify
# check and the in-run bounded wait). Sets globals:
#   RC_Q_STATUS = ok | norows | error
#   RC_Q_ROWS   = one line per GUID-suffixed bucket:
#                 bucketId<TAB>hosts<TAB>host_list<TAB>verdict
rc_query_rows() {
    local idx="$1" guid="$2" spl out rc
    RC_Q_STATUS="ok"
    RC_Q_ROWS=""
    spl="| dbinspect index=${idx} | table bucketId path splunk_server"
    out=$(rest_csv "$spl" "$CM_HOST" "$CM_PORT" "$CM_USER" "$CM_PASS")
    rc=$?
    if [[ $rc -ne 0 ]]; then
        RC_Q_STATUS="error"
        return 1
    fi
    if [[ -z "$out" ]]; then
        # Query SUCCEEDED with 0 rows: Splunk 9.4.x returns an empty CSV body
        # (HTTP 200, 0 bytes) for e.g. internal indexes dbinspect cannot
        # enumerate ("No matching fields exist"). That is "nothing to check",
        # not a failure — pre-1.3.1 this conflated with rc!=0 and wrote a
        # bogus ERROR row (lab: _internaldb/audit/defaultdb pairs).
        RC_Q_STATUS="norows"
        return 0
    fi
    RC_Q_ROWS=$(printf '%s\n' "$out" | awk -F, -v guid="$guid" '
        NR == 1 { next }
        {
            gsub(/"/, "", $1); gsub(/"/, "", $2); gsub(/"/, "", $3)
            bid = $1; path = $2; srv = $3
            # bucket dir name = basename of path; match on bucketId or dir name
            np = split(path, pp, "/")
            dirname = pp[np]
            if (dirname == "" ) dirname = bid
            if (dirname !~ ("_" guid "$") && bid !~ ("_" guid "$")) next
            if (!(bid in seen)) { seen[bid] = 1; order[++k] = bid }
            if (!(bid SUBSEP srv in srvseen)) { srvseen[bid, srv] = 1; cnt[bid]++; hosts[bid] = (hosts[bid] == "" ? srv : hosts[bid] " " srv) }
        }
        END {
            for (j = 1; j <= k; j++) {
                b = order[j]
                v = (cnt[b] >= 2) ? "PASS" : "FAIL"
                printf "%s\t%d\t%s\t%s\n", b, cnt[b], hosts[b], v
            }
        }')
    return 0
}

# write_replication_report WAITED_S ATTEMPTS — writes the replication TSV rows
# + audit entries EXACTLY ONCE per check from the RC_ROWS_* parallel arrays
# (filled by rc_query_rows; the wait loop keeps the LAST poll's data). Audit
# schema and action types UNCHANGED: per-bucket REPLICATION_CHECK rows, then
# exactly one REPLICATION SUMMARY line whose detail ALWAYS names the
# waited/interval/attempts bookkeeping next to the counts (a fast first-poll
# PASS reads waited=0s attempts=1 — correct and informative).
write_replication_report() {
    local waited="${1:-0}" attempts="${2:-1}"
    local i n=${#RC_ROWS_IDX[@]}
    local idx guid bid cnt hlist verdict
    RC_REPORT_TOTAL=0
    RC_REPORT_PASS=0
    RC_REPORT_FAIL=0

    {
        printf '# bucket_roller replication proof v%s %s scope=frozen\n' "$VERSION" "$(date -Iseconds)"
        printf '# index\tguid\tbucketId\thosts\thost_list\tverdict\tscope\trun_id\n'
    } > "$REPLICATION_TSV"
    make_readable "$REPLICATION_TSV"

    for ((i = 0; i < n; i++)); do
        idx="${RC_ROWS_IDX[$i]}"
        guid="${RC_ROWS_GUID[$i]}"
        case "${RC_ROWS_STATUS[$i]}" in
            error)
                printf '%s\t%s\t-\t-\t-\tERROR\tfrozen\t-\n' "$idx" "$guid" >> "$REPLICATION_TSV"
                audit REPLICATION_CHECK "$idx" "guid=$guid ERROR dbinspect-failed"
                RC_REPORT_FAIL=$((RC_REPORT_FAIL + 1))
                continue
                ;;
            norows)
                audit REPLICATION_CHECK "$idx" "guid=$guid no-rows-on-cm"
                continue
                ;;
        esac
        if [[ -z "${RC_ROWS_DATA[$i]}" ]]; then
            audit REPLICATION_CHECK "$idx" "guid=$guid no-buckets-on-cm"
            continue
        fi
        while IFS=$'\t' read -r bid cnt hlist verdict; do
            [[ -z "$bid" ]] && continue
            RC_REPORT_TOTAL=$((RC_REPORT_TOTAL + 1))
            printf '%s\t%s\t%s\t%s\t%s\t%s\tfrozen\t-\n' "$idx" "$guid" "$bid" "$cnt" "$hlist" "$verdict" >> "$REPLICATION_TSV"
            audit REPLICATION_CHECK "$idx" "guid=$guid bucket=$bid hosts=$cnt list=[$hlist] $verdict"
            if [[ "$verdict" == "PASS" ]]; then
                RC_REPORT_PASS=$((RC_REPORT_PASS + 1))
            else
                RC_REPORT_FAIL=$((RC_REPORT_FAIL + 1))
            fi
        done <<< "${RC_ROWS_DATA[$i]}"
    done

    {
        printf '# summary\tchecked=%d\tpass=%d\tfail=%d\tscope=frozen\n' "$RC_REPORT_TOTAL" "$RC_REPORT_PASS" "$RC_REPORT_FAIL"
    } >> "$REPLICATION_TSV"
    # v1.3.2 polish: the waited/interval/attempts detail is ALWAYS shown — a
    # first-poll PASS (cluster already announced, elapsed=0) correctly reports
    # waited=0s attempts=1; gating it on waited>0 silently dropped the detail.
    audit REPLICATION SUMMARY "checked=$RC_REPORT_TOTAL pass=$RC_REPORT_PASS fail=$RC_REPORT_FAIL waited=${waited}s interval=${REPL_WAIT_INTERVAL}s attempts=$attempts"
}

# run_replication_check — single-shot proof (--verify mode): uses
# RC_INDEXES/RC_GUIDS parallel arrays, writes REPLICATION_TSV + audit entries
# (via write_replication_report), console summary. Sets RC_ALL_PASS.
run_replication_check() {
    local i n=${#RC_INDEXES[@]}
    local idx guid base rc bid cnt hlist verdict
    local pass=0 fail=0 total=0

    base="https://${CM_HOST}:${CM_PORT}"

    # Reachability probe first (any HTTP answer = reachable)
    rc=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "${base}/services/server/info" 2>/dev/null)
    if [[ -z "$rc" || "$rc" == "000" ]]; then
        write_pending_replication "cluster manager ${CM_HOST}:${CM_PORT} not reachable"
        echo -e "${YELLOW}Replication proof: cluster manager ${CM_HOST}:${CM_PORT} not reachable — PENDING report written to $REPLICATION_TSV${NC}"
        return 1
    fi

    echo -e "${CYAN}Replication proof: checking GUID buckets against cluster manager ${CM_HOST}:${CM_PORT}...${NC}"

    RC_ROWS_IDX=()
    RC_ROWS_GUID=()
    RC_ROWS_STATUS=()
    RC_ROWS_DATA=()
    for ((i = 0; i < n; i++)); do
        idx="${RC_INDEXES[$i]}"
        guid="${RC_GUIDS[$i]}"
        rc_query_rows "$idx" "$guid"
        RC_ROWS_IDX+=("$idx")
        RC_ROWS_GUID+=("$guid")
        RC_ROWS_STATUS+=("$RC_Q_STATUS")
        RC_ROWS_DATA+=("$RC_Q_ROWS")
        case "$RC_Q_STATUS" in
            error)
                echo -e "${RED}Replication proof: dbinspect failed for index ${BOLD}${idx}${NC}${RED} on CM${NC}"
                ;;
            norows)
                echo -e "${YELLOW}Replication proof: dbinspect returned no rows for index ${BOLD}${idx}${NC}${YELLOW} on CM — nothing to check${NC}"
                ;;
            ok)
                if [[ -z "$RC_Q_ROWS" ]]; then
                    echo -e "${YELLOW}Replication proof: no GUID-suffixed buckets found for index ${BOLD}${idx}${NC}${YELLOW} on CM — nothing to check${NC}"
                else
                    while IFS=$'\t' read -r bid cnt hlist verdict; do
                        [[ -z "$bid" ]] && continue
                        if [[ "$verdict" == "PASS" ]]; then
                            echo -e "  ${GREEN}PASS${NC} ${idx} ${bid} — on ${cnt} indexer(s): ${hlist}"
                        else
                            echo -e "  ${RED}FAIL${NC} ${idx} ${bid} — on only ${cnt} indexer(s): ${hlist}"
                        fi
                    done <<< "$RC_Q_ROWS"
                fi
                ;;
        esac
    done

    write_replication_report 0
    # Verdict counts come from the SAME data the report/audit was written from
    # (write_replication_report sets RC_REPORT_*), so console and audit cannot
    # diverge.
    total=$RC_REPORT_TOTAL; pass=$RC_REPORT_PASS; fail=$RC_REPORT_FAIL

    if [[ $total -eq 0 && $fail -eq 0 ]]; then
        # CM reachable, queries fine, but no GUID buckets to check — not a FAIL.
        echo -e "${YELLOW}${BOLD}Replication proof: nothing to check${NC} — no GUID buckets found on ${CM_HOST}:${CM_PORT}. Report: $REPLICATION_TSV"
        return 0
    fi
    if [[ $fail -eq 0 && $total -gt 0 ]]; then
        echo -e "${GREEN}${BOLD}Replication proof: PASS${NC} — all $total GUID buckets present on >= 2 indexers. Report: $REPLICATION_TSV"
        return 0
    fi
    echo -e "${RED}${BOLD}Replication proof: FAIL${NC} — $fail of $total checked buckets are not on >= 2 indexers. Report: $REPLICATION_TSV"
    return 1
}

# run_replication_check_wait — the IN-RUN replication proof (v1.3.2 bounded
# poll). After SPLUNK_START a peer may not have re-announced its renamed
# buckets to the CM yet; the pre-fix single-shot check raced that
# announcement and reported every migrated bucket as hosts=1 FAIL (p1
# clicktest 2026-12-21: SUMMARY checked=24 pass=0 fail=24 ~19 s after start;
# a verify run minutes later showed the same buckets at hosts=2 PASS). This
# function re-queries the CM every REPL_WAIT_INTERVAL seconds until EVERY
# migrated bucket shows >= 2 hosts, or REPL_WAIT_TIMEOUT expires (env
# overrides: BUCKET_ROLLER_REPLICATION_TIMEOUT / BUCKET_ROLLER_REPLICATION_
# INTERVAL; defaults 300 s / 15 s). Poll discipline: each attempt logs to the
# MAIN log ONLY — zero audit lines while waiting. When the wait ends (pass or
# timeout) the usual TSV + audit rows are written EXACTLY ONCE from the last
# poll's data (write_replication_report); the verdict is honest: PASS at >= 2
# hosts, else FAIL naming the hosts seen (per-bucket rows) + the elapsed wait
# (SUMMARY detail). The reachability probe behaves exactly like the single-
# shot check: an unreachable CM stays an honest PENDING, not a poll.
run_replication_check_wait() {
    local i n=${#RC_INDEXES[@]}
    local attempt=0 t0 elapsed all_ready ready total rc bid cnt hlist verdict
    declare -a RC_ROWS_IDX=() RC_ROWS_GUID=() RC_ROWS_STATUS=() RC_ROWS_DATA=()

    rc=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "https://${CM_HOST}:${CM_PORT}/services/server/info" 2>/dev/null)
    if [[ -z "$rc" || "$rc" == "000" ]]; then
        write_pending_replication "cluster manager ${CM_HOST}:${CM_PORT} not reachable"
        echo -e "${YELLOW}Replication proof: cluster manager ${CM_HOST}:${CM_PORT} not reachable — PENDING report written to $REPLICATION_TSV${NC}"
        return 1
    fi

    echo -e "${CYAN}Replication proof: waiting for the cluster to announce the migrated buckets (bounded wait ${REPL_WAIT_TIMEOUT}s, poll every ${REPL_WAIT_INTERVAL}s)...${NC}"
    t0=$(date +%s)
    while :; do
        attempt=$((attempt + 1))
        elapsed=$(( $(date +%s) - t0 ))
        RC_ROWS_IDX=()
        RC_ROWS_GUID=()
        RC_ROWS_STATUS=()
        RC_ROWS_DATA=()
        all_ready=1
        ready=0
        total=0
        for ((i = 0; i < n; i++)); do
            rc_query_rows "${RC_INDEXES[$i]}" "${RC_GUIDS[$i]}"
            RC_ROWS_IDX+=("${RC_INDEXES[$i]}")
            RC_ROWS_GUID+=("${RC_GUIDS[$i]}")
            RC_ROWS_STATUS+=("$RC_Q_STATUS")
            RC_ROWS_DATA+=("$RC_Q_ROWS")
            # A pair is ready only when its GUID buckets are all present AND
            # every one of them is on >= 2 hosts. norows/error/empty = the
            # peer has not (re-)announced yet — keep waiting, bounded by the
            # timeout below.
            if [[ "$RC_Q_STATUS" != "ok" || -z "$RC_Q_ROWS" ]]; then
                all_ready=0
                continue
            fi
            while IFS=$'\t' read -r bid cnt hlist verdict; do
                [[ -z "$bid" ]] && continue
                total=$((total + 1))
                if [[ "$cnt" -ge 2 ]]; then
                    ready=$((ready + 1))
                else
                    all_ready=0
                fi
            done <<< "$RC_Q_ROWS"
        done
        # Recompute elapsed AFTER the queries (an attempt can take a while when
        # the CM is slow/erroring — the timeout check and the log line must use
        # the post-query elapsed, not a stale pre-query value).
        elapsed=$(( $(date +%s) - t0 ))
        # Exactly ONE main-log line per attempt — never an audit line.
        log INFO "Replication wait: poll ${attempt} — ${ready}/${total} migrated bucket(s) on >= 2 hosts (elapsed ${elapsed}s of ${REPL_WAIT_TIMEOUT}s)"
        if [[ $all_ready -eq 1 && $total -gt 0 ]]; then
            break
        fi
        if [[ $elapsed -ge "$REPL_WAIT_TIMEOUT" ]]; then
            break
        fi
        sleep "$REPL_WAIT_INTERVAL"
    done

    elapsed=$(( $(date +%s) - t0 ))
    write_replication_report "$elapsed" "$attempt"
    if [[ $RC_REPORT_TOTAL -gt 0 && $all_ready -eq 1 ]]; then
        echo -e "${GREEN}${BOLD}Replication proof: PASS${NC} — all $RC_REPORT_TOTAL migrated bucket(s) announced on >= 2 indexers after ${elapsed}s (polls: ${attempt}). Report: $REPLICATION_TSV"
        log INFO "Replication proof PASS after the bounded wait: ${RC_REPORT_PASS}/${RC_REPORT_TOTAL} buckets on >= 2 hosts (elapsed ${elapsed}s, polls ${attempt})."
        return 0
    fi
    if [[ $RC_REPORT_TOTAL -eq 0 && $RC_REPORT_FAIL -eq 0 ]]; then
        # Waited the full window, but the CM never enumerated a single GUID
        # bucket for the migrated indexes (no-rows / no-buckets rows) — same
        # honest "nothing to check" semantics as the single-shot check.
        echo -e "${YELLOW}${BOLD}Replication proof: nothing to check${NC} after the bounded wait (${elapsed}s, polls: ${attempt}) — the CM enumerated no GUID buckets for the migrated indexes. Report: $REPLICATION_TSV"
        log WARNING "Replication proof: the CM enumerated no GUID buckets for the migrated indexes within ${REPL_WAIT_TIMEOUT}s (elapsed ${elapsed}s, polls ${attempt}) — see $REPLICATION_TSV."
        return 0
    fi
    echo -e "${RED}${BOLD}Replication proof: FAIL${NC} — not every migrated bucket reached >= 2 hosts within ${elapsed}s (polls: ${attempt}); hosts seen per bucket: $REPLICATION_TSV + audit REPLICATION_CHECK rows."
    log WARNING "Replication proof FAIL after the bounded wait: ${RC_REPORT_PASS}/${RC_REPORT_TOTAL} buckets on >= 2 hosts within ${REPL_WAIT_TIMEOUT}s (elapsed ${elapsed}s, polls ${attempt}) — the cluster had not announced every migrated bucket to the CM in time. Hosts seen per bucket: $REPLICATION_TSV + audit REPLICATION_CHECK rows."
    return 1
}

# Collect (index, guid) pairs of locally GUID-renamed buckets for --verify mode
collect_guid_pairs() {
    RC_INDEXES=()
    RC_GUIDS=()
    local idx_path idx bucket bucket_name guid found_g
    for idx_path in "$SPLUNK_DB"/*; do
        [[ -d "$idx_path/db" ]] || continue
        idx=$(basename "$idx_path")
        for bucket in "$idx_path"/db/*; do
            [[ -d "$bucket" ]] || continue
            bucket_name=$(basename "$bucket")
            case "$bucket_name" in
                db_*|rb_*|tb_*)
                    guid="${bucket_name##*_}"
                    if [[ "$guid" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
                        # one entry per (index, guid)
                        found_g=0
                        local j
                        for j in "${!RC_INDEXES[@]}"; do
                            if [[ "${RC_INDEXES[$j]}" == "$idx" && "${RC_GUIDS[$j]}" == "$guid" ]]; then
                                found_g=1; break
                            fi
                        done
                        [[ $found_g -eq 0 ]] && { RC_INDEXES+=("$idx"); RC_GUIDS+=("$guid"); }
                    fi
                    ;;
            esac
        done
    done
}

run_verify_mode() {
    print_header

    if [[ ! -d "$SPLUNK_DB" ]]; then
        echo -e "${RED}SPLUNK_DB not found: $SPLUNK_DB${NC}"
        exit 1
    fi

    collect_guid_pairs
    if [[ ${#RC_INDEXES[@]} -eq 0 ]]; then
        echo -e "${YELLOW}No GUID-suffixed buckets found under $SPLUNK_DB — nothing to verify.${NC}"
        exit 0
    fi

    echo -e "${CYAN}Verifying replication for ${#RC_INDEXES[@]} (index, GUID) pair(s)...${NC}"

    if ! cm_configured && ! resolve_stored_cm; then
        write_pending_replication "cluster manager not configured — save a credential in the app's CM Setup view (session-mode nodes: the automatic poller fills this view)"
        echo -e "${YELLOW}Replication proof: cluster manager not configured — save a credential in the app's CM Setup view. PENDING report written to $REPLICATION_TSV${NC}"
        exit 1
    fi

    run_replication_check
    exit $?
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------

# v1.4.0: the RUN line stays FIRST and its detail format is UNCHANGED (the
# overview view parses version=/mode= out of it). Unprivileged runs add the
# MODE audit line right after it — plus any startup CHOWN_WARN (LOG_DIR owner
# mismatch, captured above) — so all three land at/after run_epoch and the
# timeline views render them. Root mode: byte-identical to today (RUN only).
if [[ $VERIFY_MODE -eq 1 ]]; then
    # v1.5.0: --session is the rename half of the flow; verification there is
    # brverify's job (user-session search). Refuse the combination honestly
    # instead of running a credential-based verify inside a session run.
    if [[ $SESSION_MODE -eq 1 ]]; then
        echo "ERROR: --session and --verify do not combine — session-mode verification is | brverify indexes=<csv> (the POST half, run as the logged-in user's session after the restart)." >&2
        exit 1
    fi
    audit RUN - "version=$VERSION mode=verify pid=$$"
    if [[ $IS_ROOT -eq 0 ]]; then
        audit MODE - "unprivileged user=$RUN_USER"
        [[ -n "$BR_STARTUP_CHOWN_WARN" ]] && audit CHOWN_WARN - "$BR_STARTUP_CHOWN_WARN"
    fi
    run_verify_mode
fi

# v1.5.0: session runs carry mode=session in the RUN line (the overview view's
# version=/mode= parse is unchanged — same detail shape, new mode value).
if [[ $SESSION_MODE -eq 1 ]]; then
    audit RUN - "version=$VERSION mode=session pid=$$"
else
    audit RUN - "version=$VERSION mode=migrate pid=$$"
fi
if [[ $IS_ROOT -eq 0 ]]; then
    audit MODE - "unprivileged user=$RUN_USER"
    [[ -n "$BR_STARTUP_CHOWN_WARN" ]] && audit CHOWN_WARN - "$BR_STARTUP_CHOWN_WARN"
fi

# v1.7.0 FULL-MODE PARITY GUARD (owner safety demand: "ITS NOT TINY COSMETIC
# IF WHEN I USE THE BIG RED BUTTON I LOSE THE DATA I NEED = THE PARITY").
# Full mode's parity comes ONLY from management-credential REST snapshots;
# without LOCAL mgmt credentials the run would migrate + roll hot with NO
# parity proofs — silent loss of the deliverable. REFUSE before any
# rename/roll/stop (the RUN line above is already audited, so the timeline
# views render this refusal); audit MODE_REFUSED with the honest reason.
# Session mode (--session) and --verify-only are out of scope; the app-stored
# CM credential does NOT count for local parity. With credentials present
# this block is a no-op — credentialed CLI behaviour byte-identical.
if [[ $SESSION_MODE -eq 0 && $VERIFY_MODE -eq 0 && ( -z "$MGMT_USER" || -z "$MGMT_PASS" ) ]]; then
    audit MODE_REFUSED - "full mode parity requires management credentials; in zero-credential posture use the session flow (Capture PRE + Verify) for parity proofs — full mode would migrate without parity"
    log ERROR "MODE_REFUSED: full mode parity requires management credentials (SPLUNK_MGMT_USER/SPLUNK_MGMT_PASS env, --mgmt-user/--mgmt-pass flags, or the credential file) — in zero-credential posture use the session flow (the UI's one button: capture, rename, automatic verify; or --session + | brcapture / | brverify). Nothing was renamed, no hot bucket was rolled, Splunk was not stopped."
    echo -e "${RED}${BOLD}MODE_REFUSED:${NC} full mode parity requires management credentials; in zero-credential posture use the session flow (Capture PRE + Verify) for parity proofs — full mode would migrate without parity." >&2
    exit 1
fi

print_header
if [[ $SESSION_MODE -eq 1 ]]; then
    echo -e "${YELLOW}${BOLD}WARNING:${NC} Session mode: this run will ${RED}shut down Splunk${NC} while it renames the legacy bucket directories (no hot roll, no REST, no credentials — see the --session help). The detached run survives the restart by design."
else
    echo -e "${YELLOW}${BOLD}WARNING:${NC} This script will ${RED}roll hot buckets to warm${NC} for selected indexes and ${RED}shut down Splunk${NC}."
fi
# v1.3.1 TTY guard: the prompt + selection loop below read stdin; with non-TTY
# stdin the loop EOF-spins (read rc=1 → continue, no break). Refuse honestly
# instead — unless a non-interactive path was requested (--yes / --indexes, as
# the CSC launcher always does) or stdin is a TTY.
if [[ ! -t 0 && $YES_MODE -eq 0 && ${#CLI_INDEXES[@]} -eq 0 ]]; then
    echo "ERROR: interactive index selection requires a TTY — pass --indexes=index1,index2 (with --yes for non-interactive) and re-run." >&2
    exit 2
fi
# v1.3.0 non-interactive mode: --yes auto-confirms the prompt; --indexes /
# --index replaces the interactive selection loop. With neither flag the
# original UX (prompt + selection loop) is unchanged.
if [[ $YES_MODE -eq 1 ]]; then
    echo -e "${CYAN}--yes: auto-confirming the migration prompt (non-interactive mode).${NC}"
else
    read -p "$(echo -e "${YELLOW}Type '${BOLD}yes${NC}${YELLOW}' to continue: ${NC}")" confirm
    [[ "$confirm" != "yes" ]] && { echo -e "${RED}Aborted.${NC}"; exit 1; }
fi

declare -a selected_indexes

if [[ ${#CLI_INDEXES[@]} -gt 0 ]]; then
    # ------------------------------------------------------------------------
    # v1.3.0 non-interactive selection (--indexes / --index): the interactive
    # loop in the else branch is skipped entirely. Names were validated at
    # parse time (validate_cli_indexes — bad names never got this far);
    # dedupe here, first-seen order preserved.
    # ------------------------------------------------------------------------
    for idx in "${CLI_INDEXES[@]}"; do
        dup=0
        for s in "${selected_indexes[@]}"; do
            [[ "$s" == "$idx" ]] && { dup=1; break; }
        done
        [[ $dup -eq 0 ]] && selected_indexes+=("$idx")
    done
    echo -e "${CYAN}Non-interactive mode (--indexes): ${#selected_indexes[@]} index(es) selected:${NC}"
    for idx in "${selected_indexes[@]}"; do
        echo -e "  ${BOLD}${idx}${NC}"
    done
else
    while :; do
        echo -e "${GREEN}Non-clustered indexes:${NC}"
        mapfile -t idx_list < <(list_nonclustered_indexes "${selected_indexes[@]}" "${ALWAYS_EXCLUDE[@]}")
    if [[ ${#idx_list[@]} -eq 0 ]]; then
        mapfile -t idx_list < <(list_nonclustered_indexes_cold "${selected_indexes[@]}" "${ALWAYS_EXCLUDE[@]}")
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
fi

if [[ ${#selected_indexes[@]} -eq 0 ]]; then
    echo -e "${YELLOW}No indexes selected. Exiting.${NC}"
    exit 0
fi

# Feature B (pre): snapshot eventcounts while Splunk is still up.
# v1.5.0 session mode: NO credential snapshot here — the PRE side already
# lives in the brcapture run file (captured as the logged-in user's session,
# BEFORE this run). The rename half discovers those runs per index, marks
# them RENAMED and audits the link (SESSION_RUN); brverify compares later.
if [[ $SESSION_MODE -eq 1 ]]; then
    session_runs_dir_ensure || log WARNING "session mode: runs dir $RUNS_DIR not usable — RENAMED markers will be skipped (the rename itself is unaffected)"
    for idx in "${selected_indexes[@]}"; do
        found_runs="$(session_discover_runs "$idx")"
        if [[ -z "$found_runs" ]]; then
            log WARNING "session mode: no incomplete session run for index $idx in $RUNS_DIR — brverify will have nothing to compare for it (capture the PRE side first: | brcapture indexes=$idx, or the Start Migration view's session-mode flow)."
            audit SESSION_RUN "$idx" "no-pre-run found in $RUNS_DIR — verify will compare nothing for this index"
            continue
        fi
        while IFS= read -r rf; do
            [[ -n "$rf" ]] || continue
            rid="$(sed -n 's/^# bucket_roller session run [^ ]* run_id=\([^ ]*\) .*/\1/p' "$rf" | head -1)"
            # v1.6.3 partial-capture early warning: requested indexes with 0
            # PRE rows in this run file (truncation incident) — the rename
            # proceeds (filesystem truth), but brverify will FAIL the run
            # (partial-capture), never PASS on a captured subset.
            zero_idx="$(session_run_zero_row_indexes "$rf")"
            if [[ -n "$zero_idx" ]]; then
                while IFS= read -r zidx; do
                    [[ -n "$zidx" ]] || continue
                    log WARNING "session mode: run $rid requested index $zidx but it contributed 0 PRE rows (empty index or input truncation) — brverify will verdict FAIL (partial-capture) for it; the rename still follows filesystem truth."
                    audit SESSION_CAPTURE_WARN "$zidx" "run_id=$rid index $zidx contributed 0 PRE rows (empty index or input truncation) — partial-capture; brverify verdict FAIL, never PASS on a captured subset"
                done <<< "$zero_idx"
            fi
            if session_mark_run "$rf" "RENAMED" "indexes-follow=$idx"; then
                audit SESSION_RUN "$idx" "run_id=$rid path=$rf marked RENAMED (session rename follows this PRE capture)"
            else
                audit SESSION_RUN "$idx" "run_id=$rid path=$rf MARKER-FAILED (file not writable by $(id -un 2>/dev/null || echo "uid=$EUID")) — rename proceeds regardless"
                log WARNING "session mode: could not append the RENAMED marker to $rf — the run file may not be writable; the rename proceeds regardless."
            fi
        done <<< "$found_runs"
    done
else
    if [[ -n "$MGMT_USER" && -n "$MGMT_PASS" ]]; then
        log INFO "Capturing eventcount PRE snapshot via dbinspect on ${MGMT_HOST}:${MGMT_PORT}..."
    else
        log INFO "No management credentials — eventcount PRE snapshot will be PENDING (set SPLUNK_MGMT_USER/SPLUNK_MGMT_PASS or --mgmt-user/--mgmt-pass)."
    fi
    take_eventcount_snapshot PRE "$PRE_TSV"
fi

echo -e "${CYAN}Rolling hot buckets for selected indexes...${NC}"
echo -e "${CYAN}Shutting down Splunk...${NC}"
for idx in "${selected_indexes[@]}"; do
    if [[ $SESSION_MODE -eq 1 ]]; then
        # v1.5.0: session mode NEVER rolls hot (that REST call needs mgmt
        # credentials — the zero-credential flow has none). The audited
        # rationale (contract): hot buckets are left as-is — they reopen on
        # restart; new buckets get the peer GUID natively from the cluster
        # machinery; brverify gives legacy HOT buckets a NOTE verdict (their
        # counts may legitimately grow until the splunkd stop — never FAIL).
        audit ROLL_HOT_SKIPPED_SESSION "$idx" "session mode never rolls hot — hot buckets reopen on splunkd restart, new buckets get the peer GUID natively; brverify verdict for legacy HOT buckets = NOTE (pre/post/delta, never FAIL)"
        echo -e "  ${YELLOW}session mode: hot buckets NOT rolled (ROLL_HOT_SKIPPED_SESSION audited)${NC}"
    else
        roll_hot_buckets "$idx"
    fi
    microwave_cold "$idx"
    prevcount=$(count_legacy_buckets $idx)
    buckcount=$(($buckcount+$prevcount))
done

echo -e "${CYAN}Shutting down Splunk...${NC}"
# v1.4.0 M4(b): the instance GUID is resolved BEFORE the shutdown — reading
# etc/instance.cfg needs no splunkd, and a failure must never leave Splunk
# stopped (the old order exited 1 AFTER stop with the rename loop skipped,
# stranding the server down). Zero mutations have happened to buckets at this
# point; Splunk keeps running.
guid=$(get_guid)
if [[ -z "$guid" ]]; then
    echo -e "${RED}Could not determine Splunk server GUID ($SPLUNK_HOME/etc/instance.cfg) — aborting BEFORE the Splunk shutdown: nothing was renamed, Splunk keeps running.${NC}"
    audit SPLUNK_GUID_ERROR - "instance.cfg guid unreadable/empty ($SPLUNK_HOME/etc/instance.cfg) — aborted before stop, zero mutations"
    exit 1
fi

# v1.4.0 M4(a)+(c): the stop rc is checked BEFORE ANY bucket mutation — the
# rename/chown loop runs in the splunkd-down window, and renaming buckets
# under a RUNNING splunkd is the data-corruption risk this gate exists to
# kill. Unprivileged runs where RUN_USER != SPLUNK_USER drive Splunk through
# `su - <user>`, which fails without root; that failure surfaces here as a
# non-zero rc and aborts BEFORE the rename loop instead of execution
# continuing into it (the old behavior). On failure: clear error, ONE
# additive SPLUNK_STOP_ERROR audit row, a best-effort `splunk start` to
# restore service (harmless "already running" if splunkd never went down),
# exit 1. SPLUNK_STOP's line format is unchanged; emission is now success-only
# (v1.3.x emitted it unconditionally after run_splunk stop — part of the bug
# M4 kills).
run_splunk "stop"
stop_rc=$?
if [[ $stop_rc -ne 0 ]]; then
    echo -e "${RED}Splunk stop FAILED (rc=$stop_rc) — aborting BEFORE any bucket mutation: no bucket was renamed, no ownership step ran.${NC}"
    if [[ $IS_ROOT -eq 0 && "$RUN_USER" != "$SPLUNK_USER" ]]; then
        echo -e "${RED}This run is unprivileged as $RUN_USER and drives Splunk as $SPLUNK_USER via 'su - $SPLUNK_USER' — that path needs root (or run the tool as $SPLUNK_USER / root).${NC}"
    fi
    audit SPLUNK_STOP_ERROR - "run_splunk stop rc=$stop_rc — aborted before rename (zero mutations)"
    # Best-effort service restore: if splunkd actually went down mid-stop,
    # start it back up; if it is still running, the start attempt fails
    # harmlessly and we log that honestly either way.
    if run_splunk "start"; then
        log INFO "stop failed (rc=$stop_rc) but the best-effort 'splunk start' succeeded — service restored; migration aborted with zero bucket mutations."
        audit SPLUNK_START - "run_splunk start (best-effort restore after failed stop)"
    else
        log ERROR "stop failed (rc=$stop_rc) AND the best-effort 'splunk start' failed — check splunkd state on this host manually; migration aborted with zero bucket mutations."
        audit SPLUNK_STOP_ERROR - "best-effort splunk start after failed stop ALSO failed — manual check required"
    fi
    exit 1
fi
audit SPLUNK_STOP - "run_splunk stop"

for idx in "${selected_indexes[@]}"; do
    # v1.4.0 (item D): detection-only thaweddb disclosure at the enumeration
    # point — read-only, never mutates thawed buckets (see function header).
    detect_thaweddb_legacy "$idx" "$guid"
    echo -e "${CYAN}Appending GUID to buckets in index: ${BOLD}$idx${NC}"
    append_guid_to_buckets "$idx" "$guid"
    # v1.4.0 M3 (root byte-identity): ROOT restores the v1.3.2 posture
    # EXACTLY — the ownership step runs UNCONDITIONALLY (recursive
    # normalization guaranteed on every run) and a CHOWN audit line is
    # emitted per index per run EVEN WHEN the owner is already correct
    # (no already-correct pre-check skip; CHOWN_ERROR on failure).
    # Unprivileged keeps the v1.4.0 conditional behavior: skip when already
    # splunk-owned (debug log); wrong owner -> CHOWN_WARN + WARNING naming
    # the exact admin fix command, then CONTINUE — a WARN never aborts the
    # run (Splunk keeps running with current ownership; the rename/parity/
    # replication proofs are unaffected).
    if [[ $IS_ROOT -eq 1 ]]; then
        if chown -R "$SPLUNK_USER:$SPLUNK_GROUP" "$SPLUNK_DB/$idx"; then
            audit CHOWN "$idx" "-R $SPLUNK_USER:$SPLUNK_GROUP $SPLUNK_DB/$idx"
        else
            rc=$?
            log ERROR "chown FAILED: -R $SPLUNK_USER:$SPLUNK_GROUP $SPLUNK_DB/$idx (rc=$rc)"
            audit CHOWN_ERROR "$idx" "chown -R $SPLUNK_USER:$SPLUNK_GROUP $SPLUNK_DB/$idx FAILED rc=$rc"
        fi
    elif [[ "$(stat -c '%U:%G' "$SPLUNK_DB/$idx" 2>/dev/null)" == "$SPLUNK_USER:$SPLUNK_GROUP" ]]; then
        log DEBUG "index dir $SPLUNK_DB/$idx already owned by $SPLUNK_USER:$SPLUNK_GROUP — chown -R skipped"
    else
        cur_owner="$(stat -c '%U:%G' "$SPLUNK_DB/$idx" 2>/dev/null || echo '?')"
        log WARNING "unprivileged: $SPLUNK_DB/$idx is not owned by $SPLUNK_USER:$SPLUNK_GROUP (owner $cur_owner) — root-posture step downgraded; the run CONTINUES. Admin fix: sudo chown -R $SPLUNK_USER:$SPLUNK_GROUP $SPLUNK_DB/$idx"
        audit CHOWN_WARN "$idx" "unprivileged: owner $cur_owner != $SPLUNK_USER:$SPLUNK_GROUP — admin fix: sudo chown -R $SPLUNK_USER:$SPLUNK_GROUP $SPLUNK_DB/$idx"
    fi
    echo -e "${GREEN}Processed index: ${BOLD}$idx${NC}"
done

echo -e "${GREEN}${BOLD}Processing complete.${NC}"
echo -e "${CYAN}Starting Splunk...${NC}"
run_splunk "start"
audit SPLUNK_START - "run_splunk start"

PARITY_FAIL=0
PARITY_PENDING=0

# Feature B (post): snapshot again once Splunk is back up, then compare.
# v1.5.0 session mode: NO credential snapshots here — the POST side is
# captured as the logged-in user's session AFTER this run (| brverify pipes
# the POST dbinspect rows in, reads the PRE rows from the run file, writes
# the PARITY_DETAIL / PARITY / SESSION_VERIFY audit lines). This run's job
# ends at "splunkd is back up".
if [[ $SESSION_MODE -eq 1 ]]; then
    echo -e "${CYAN}Session mode: splunkd is back up — the POST verify runs AUTOMATICALLY (saved search bucket_roller_auto_verify, every 5 min: | brverify indexes=auto). Watch the Start Migration view / Parity view; manual fallback:${NC}"
    echo -e "${CYAN}  | dbinspect index=<idx> | eval local=replace(bucketId,\"^[^~]+~([0-9]+)~.*\",\"\\\\1\") | eval rec_index=mvindex(split(bucketId,\"~\"),0) | table rec_index,bucketId,startEpoch,local,eventCount,state,path | brverify indexes=<idx>${NC}  (same zero-credential channel; the canonical tail collects the proofs into index=bucket_roller — see README 'Session mode')."
else
    if [[ -n "$MGMT_USER" && -n "$MGMT_PASS" ]]; then
        # Wait for splunkd to answer on the management port (any HTTP response = up).
        # Worst case per try = curl (<=5s) + sleep 2; 60 tries -> bounded at ~420s.
        ready=0
        tries=0
        post_tries=60; post_to=5; post_sleep=2
        while :; do
            code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time "$post_to" "https://${MGMT_HOST}:${MGMT_PORT}/services/server/info" 2>/dev/null)
            if [[ -n "$code" && "$code" != "000" ]]; then
                ready=1
                break
            fi
            tries=$((tries + 1))
            if [[ $tries -gt $post_tries ]]; then
                echo -e "${YELLOW}Splunk not reachable on ${MGMT_HOST}:${MGMT_PORT} within ~$(( (post_to + post_sleep) * post_tries ))s — eventcount POST snapshot will be PENDING.${NC}"
                break
            fi
            sleep "$post_sleep"
        done
        if [[ $ready -eq 1 ]]; then
            log INFO "Splunk is up — capturing eventcount POST snapshot..."
        fi
        take_eventcount_snapshot POST "$POST_TSV"
        # (snapshot returns 2 only on missing credentials, which is gated above —
        #  comparison always runs here; partial-pending handling lives inside
        #  compare_eventcount_snapshots, which sets PARITY_PENDING itself.)
        compare_eventcount_snapshots
    else
        take_eventcount_snapshot POST "$POST_TSV"
        PARITY_PENDING=1
    fi
fi

# Feature C: replication proof (never fails the migration run). v1.3.2: the
# IN-RUN check waits (bounded poll) for the cluster to announce the renamed
# buckets instead of racing the post-restart re-announcement — see
# run_replication_check_wait. v1.5.0 session mode: SKIPPED BY DESIGN — the
# proof needs the cluster-manager view (credentials or the CM session); the
# audit line names the user-session path (the app's CM Proof view carries the
# exact query to run on the CM in the operator's own session).
if [[ $SESSION_MODE -eq 1 ]]; then
    audit REPLICATION - "SKIPPED session-mode — replication proof needs the cluster-manager view; run the CM Proof query (app view 'CM Proof') on the CM in your own session"
    echo -e "${YELLOW}Session mode: replication proof SKIPPED by design (no CM credentials in this flow) — see the app's CM Proof view for the user-session query to run on the cluster manager.${NC}"
elif cm_configured || resolve_stored_cm; then
    RC_INDEXES=("${selected_indexes[@]}")
    RC_GUIDS=()
    local_i=0
    while [[ $local_i -lt ${#selected_indexes[@]} ]]; do
        RC_GUIDS+=("$guid")
        local_i=$((local_i + 1))
    done
    run_replication_check_wait || true
else
    write_pending_replication "cluster manager not configured — save a credential in the app's CM Setup view (session-mode nodes: the automatic poller fills this view)"
fi

print_legacy_count_and_monitor_cmd $buckcount $selindex

# Exit code 2 only after everything else completed (report files all written)
if [[ $PARITY_FAIL -eq 1 ]]; then
    echo -e "${RED}${BOLD}EVENTCOUNT PARITY FAIL — migration completed but eventcount totals differ (exit 2).${NC}"
    exit 2
fi
if [[ $PARITY_PENDING -eq 1 ]]; then
    log INFO "Eventcount parity PENDING (no credentials or query failure) — see $PRE_TSV / $POST_TSV."
fi

echo -e "${GREEN}${BOLD}All done — bucket_roller v$VERSION.${NC}"
