#!/usr/bin/env bash
##
## (c) 2026 Honey Barrel Labs
##
## CRONTABS STATUS health check. Every cycle it publishes a report showing:
##   [1/2] background Hermes processes         (count + results table)
##   [2/2] background running script processes (count + results table)
##
## The report is printed to the terminal AND published atomically to
## reports/.cron_state/health_check_crontab.log, which the UI embeds on the
## CRONTABS STATUS page (/ui/crontabs-status.html).
##
## LOG entries in [1/2] are markdown links ([path](relative)) pointing at the
## real log file each process writes to (resolved from /proc/<pid>/fd/1), so
## the reports viewer (/reports/view/.cron_state/health_check_crontab.log)
## renders them as clickable anchors. LOG DIR in [2/2] shows the directory
## that really contains each job's log (falling back to reports/.cron_state
## when the target cannot be resolved).
##
## Usage:
##   ./scripts/health_check_crontab.sh              # loop every 60s (foreground)
##   ROTATE=5 ./scripts/health_check_crontab.sh     # faster loop (testing)
##   ONESHOT=1 ./scripts/health_check_crontab.sh    # render one cycle and exit
##   ./scripts/health_check_crontab.sh --run-now    # same as ONESHOT=1
##   ./scripts/health_check_crontab.sh --install-cron
##   ./scripts/health_check_crontab.sh --remove-cron
##   ./scripts/health_check_crontab.sh --status
##
## The foreground loop dies with its terminal, which freezes the log and leaves
## the SYSTEM STATUS page showing a stale cycle. --install-cron registers a
## single "ONESHOT every minute" entry so the log is republished every 60s even
## when nobody watches the terminal.

# Cycle interval in seconds.
ROTATE="${ROTATE:-60}"

# Resolve paths from the script location so the loop also works from cron/systemd.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="$HERE/$(basename "${BASH_SOURCE[0]}")"
ENV_WORKSPACE_DIR="${WORKSPACE_DIR:-}"
COMPUTED_WORKSPACE_DIR="$(cd "$HERE/.." && pwd)"
# WORKSPACE_DIR may be injected by the environment (shell, systemd, cron, docker).
# This script's workspace is defined by where the script itself lives, so the
# location-derived path is authoritative. An env-provided WORKSPACE_DIR is honored
# only when it matches the computed path; a stale variable still referencing the
# old repository location is ignored so reports never point at a wrong dir.
if [[ -n "$ENV_WORKSPACE_DIR" && "$ENV_WORKSPACE_DIR" == "$COMPUTED_WORKSPACE_DIR" ]]; then
    WORKSPACE_DIR="$ENV_WORKSPACE_DIR"
else
    WORKSPACE_DIR="$COMPUTED_WORKSPACE_DIR"
fi
STATE_DIR="${STATE_DIR:-$WORKSPACE_DIR/reports/.cron_state}"
REPORT_FILE="${REPORT_FILE:-$STATE_DIR/health_check_crontab.log}"

# Cron publisher (--install-cron / --remove-cron / --status).
PUBLISHER_MARKER="${PUBLISHER_MARKER:-# HB_SYSTEM_STATUS_PUBLISHER}"
PUBLISHER_SCHEDULE="${PUBLISHER_SCHEDULE:-* * * * *}"
PUBLISHER_LOG="${PUBLISHER_LOG:-$STATE_DIR/cron_health_check_crontab.log}"
PUBLISHER_LOCK="${PUBLISHER_LOCK:-$STATE_DIR/health_check_crontab.lock}"
PUBLISHER_JOB_NAME="SYSTEM STATUS publisher"

RUNNER_SCRIPT="daily_investment_watchlist_report_generator.sh"
LINE_WIDTH=80

hr() { printf '%*s\n' "$LINE_WIDTH" '' | tr ' ' '-'; }

format_elapsed() {
    local etimes="${1:-0}"
    printf '%02d:%02d:%02d' $((etimes / 3600)) $(((etimes % 3600) / 60)) $((etimes % 60))
}

# ---------------------------------------------------------------------------
# Log resolution helpers.
#
# LOG entries must point at files that really exist so the reports viewer can
# render them as clickable links. Process stdout (fd 1) is the ground truth
# for where a running job/hermes actually writes; /proc gives it to us even
# when launcher scripts move logs around (rotator job dirs, cron_* logs, ...).
# ---------------------------------------------------------------------------

# Prints the absolute path a process writes to on stdout (fd 1). Succeeds only
# for real file paths (terminals, pipes and sockets are rejected).
proc_stdout_file() {
    local pid="$1" target
    target="$(readlink "/proc/$pid/fd/1" 2>/dev/null)" || return 1
    target="${target% (deleted)}"
    [[ "$target" == /* ]] || return 1
    [[ "$target" == /dev/* ]] && return 1
    printf '%s' "$target"
}

# Workspace-relative path (plain display form).
rel_to_workspace() {
    local abs="$1"
    case "$abs" in
        "$WORKSPACE_DIR"/*) printf '%s' "${abs#"$WORKSPACE_DIR"/}" ;;
        *) printf '%s' "$abs" ;;
    esac
}

# Path relative to the report file's own directory, so /reports/view renders
# the entry as a working anchor (links resolve against the directory holding
# health_check_crontab.log).
rel_to_report() {
    local abs="$1"
    if command -v realpath >/dev/null 2>&1; then
        realpath --relative-to="$STATE_DIR" "$abs" 2>/dev/null && return 0
    fi
    case "$abs" in
        "$STATE_DIR"/*) printf '%s' "${abs#"$STATE_DIR"/}" ;;
        *) printf '%s' "$abs" ;;
    esac
}

# Markdown link "[path](relative)" when the log lives under reports/ (the only
# files the reports viewer can serve); plain path otherwise.
log_link() {
    local abs="$1" reports_root
    reports_root="$(dirname "$STATE_DIR")"
    if [[ -f "$abs" && "$abs" == "$reports_root"/* ]]; then
        printf '[%s](%s)' "$(rel_to_workspace "$abs")" "$(rel_to_report "$abs")"
    else
        rel_to_workspace "$abs"
    fi
}

# ---------------------------------------------------------------------------
# Process snapshot (one ps call per cycle).
# A running cron job appears as several processes (timeout -> env -> bash ->
# docker -> python). Counting only the outer `timeout` wrapper yields exactly
# one row per background job and keeps the ticker / max-parallel arguments
# available in the command line.
# ---------------------------------------------------------------------------
declare -A PS_ARGS=()
declare -A PS_PPID=()
declare -A PS_STAT=()
declare -A PS_ETIMES=()

load_process_snapshot() {
    PS_ARGS=()
    PS_PPID=()
    PS_STAT=()
    PS_ETIMES=()

    local pid ppid stat etimes args
    while read -r pid ppid stat etimes args; do
        [[ -z "$pid" ]] && continue
        PS_PPID["$pid"]="$ppid"
        PS_STAT["$pid"]="$stat"
        PS_ETIMES["$pid"]="$etimes"
        PS_ARGS["$pid"]="$args"
    done < <(ps -eo pid=,ppid=,stat=,etimes=,args= 2>/dev/null)
}

# One row per background job: the outer `timeout` wrapper only.
job_rows() {
    local pattern="$1" pid
    for pid in "${!PS_ARGS[@]}"; do
        [[ "${PS_ARGS[$pid]}" == timeout\ * ]] || continue
        [[ "${PS_ARGS[$pid]}" == *"$pattern"* ]] || continue
        printf '%s %s %s %s\n' "$pid" "${PS_ETIMES[$pid]:-0}" "${PS_STAT[$pid]:--}" "${PS_ARGS[$pid]}"
    done | sort -k2,2nr
}

# The ticker is not exported on the runner wrapper, so read it from one of the
# job's own Hermes children ("watchlist SYMBOL"), walking the ppid chain up to
# the wrapper pid.
find_ticker_for_pid() {
    local target="$1" pid cur hops sym
    for pid in "${!PS_ARGS[@]}"; do
        if [[ "${PS_ARGS[$pid]}" =~ watchlist[[:space:]]([A-Z0-9._-]+) ]]; then
            sym="${BASH_REMATCH[1]}"
            cur="$pid"
            hops=0
            while [[ -n "${PS_PPID[$cur]:-}" && "${PS_PPID[$cur]}" != "0" && $hops -lt 12 ]]; do
                if [[ "${PS_PPID[$cur]}" == "$target" ]]; then
                    printf '%s' "$sym"
                    return 0
                fi
                cur="${PS_PPID[$cur]}"
                ((hops++))
            done
        fi
    done
    printf '%s' "-"
    return 0
}

cron_service_line() {
    if command -v systemctl >/dev/null 2>&1; then
        local state since
        state="$(systemctl is-active cron 2>/dev/null || true)"
        since="$(systemctl show cron -p ActiveEnterTimestamp --value 2>/dev/null || true)"
        printf '%s' "${state:-unknown}${since:+ since ${since}}"
    else
        printf '%s' "systemctl not available"
    fi
}

# ---------------------------------------------------------------------------
# [1/2] Background Hermes processes
# ---------------------------------------------------------------------------
hermes_background_processes() {
    local rows count
    rows="$(job_rows "hermes --oneshot")"
    count=0
    [[ -n "$rows" ]] && count="$(printf '%s\n' "$rows" | grep -c .)"

    printf '[1/2] BACKGROUND HERMES PROCESSES'
    printf '%*s' $((LINE_WIDTH - 32 - ${#count} - 8)) '' | tr ' ' '.'
    printf ' count: %s\n' "$count"
    hr

    if (( count > 0 )); then
        printf '%-9s %-11s %-6s %-8s %s\n' "PID" "ELAPSED" "STAT" "SYMBOL" "LOG"
        hr
        while read -r pid etimes stat args; do
            [[ -z "$pid" ]] && continue
            local symbol log_cell log_abs
            symbol="-"
            if [[ "$args" =~ watchlist[[:space:]]([A-Z0-9._-]+) ]]; then
                symbol="${BASH_REMATCH[1]}"
            fi
            # Link to the real log this process writes to (stdout target),
            # so the reports viewer renders it as a clickable anchor.
            log_cell="-"
            if log_abs="$(proc_stdout_file "$pid")"; then
                log_cell="$(log_link "$log_abs")"
            fi
            printf '%-9s %-11s %-6s %-8s %s\n' \
                "$pid" "$(format_elapsed "$etimes")" "$stat" "$symbol" "$log_cell"
        done <<< "$rows"
    else
        printf 'no background hermes processes are running\n'
    fi

    printf 'SUMMARY HERMES_BG_COUNT=%s\n' "$count"
}

# ---------------------------------------------------------------------------
# [2/2] Background running scripts
# ---------------------------------------------------------------------------
running_script_processes() {
    local rows count
    rows="$(job_rows "$RUNNER_SCRIPT")"
    count=0
    [[ -n "$rows" ]] && count="$(printf '%s\n' "$rows" | grep -c .)"

    printf '[2/2] BACKGROUND RUNNING SCRIPT (%s)\n' "$RUNNER_SCRIPT"
    printf '%*s' $((LINE_WIDTH - ${#count} - 8)) '' | tr ' ' '.'
    printf ' count: %s\n' "$count"
    hr

    local max_parallel=0
    if (( count > 0 )); then
        printf '%-9s %-11s %-6s %-9s %-8s %s\n' "PID" "ELAPSED" "STAT" "SYMBOL" "MAXPAR" "LOG DIR"
        hr
        while read -r pid etimes stat args; do
            [[ -z "$pid" ]] && continue
            local symbol maxpar log_dir log_abs
            symbol="$(find_ticker_for_pid "$pid")"
            maxpar="-"
            if [[ "$args" =~ MAX_PARAREL_CRONTASKS_RUN=([0-9]+) ]]; then
                maxpar="${BASH_REMATCH[1]}"
                (( maxpar > max_parallel )) && max_parallel="$maxpar"
            fi
            # Real directory holding this job's log (stdout target). Rotator
            # jobs write to .../watchlist_rotator_30tickers/running/<job>/,
            # cron-launcher jobs to reports/.cron_state itself.
            log_dir="$(rel_to_workspace "$STATE_DIR")"
            if log_abs="$(proc_stdout_file "$pid")"; then
                log_dir="$(rel_to_workspace "$(dirname "$log_abs")")"
            fi
            printf '%-9s %-11s %-6s %-9s %-8s %s\n' \
                "$pid" "$(format_elapsed "$etimes")" "$stat" "$symbol" "$maxpar" "$log_dir"
        done <<< "$rows"
    else
        printf 'no background running scripts\n'
    fi

    printf 'SUMMARY RUNNING_SCRIPT_COUNT=%s\n' "$count"
    printf 'SUMMARY MAX_PARALLEL_TASKS=%s\n' "$max_parallel"
}

# ---------------------------------------------------------------------------
# Rendering / loop
# ---------------------------------------------------------------------------
render_report() {
    printf '===============================================================================\n'
    printf ' CRONTABS STATUS  -  health_check_crontab.sh\n'
    printf ' host: %s   time: %s   rotate: %ss\n' "$(hostname)" "$(date '+%Y-%m-%d %H:%M:%S')" "$ROTATE"
    printf ' cron.service: %s\n' "$(cron_service_line)"
    printf '===============================================================================\n'
    printf '\n'

    load_process_snapshot

    hermes_background_processes
    printf '\n\n'
    running_script_processes

    printf '\n'
    printf 'SUMMARY CRON_SERVICE=%s\n' "$(systemctl is-active cron 2>/dev/null || echo unknown)"
    printf 'SUMMARY WORKSPACE_DIR=%s\n' "$WORKSPACE_DIR"
    printf 'SUMMARY GENERATED_AT=%s\n' "$(date -Iseconds)"
}

# ---------------------------------------------------------------------------
# Publishing
# ---------------------------------------------------------------------------

# Render one cycle and publish it atomically (temp file + rename), so a reader
# never sees a half-written cycle. STDOUT is kept for the interactive loop; cron
# runs redirect it into PUBLISHER_LOG.
publish_cycle() {
    mkdir -p "$STATE_DIR"
    if [[ "${QUIET:-}" == "1" ]]; then
        render_report > "${REPORT_FILE}.tmp"
    else
        render_report | tee "${REPORT_FILE}.tmp"
    fi
    mv -f "${REPORT_FILE}.tmp" "$REPORT_FILE"
}

usage() {
    cat <<EOF
Usage: $(basename "$0") [--run-now|--install-cron|--remove-cron|--status|--help]

  (no args)      Loop forever, publishing one cycle every \${ROTATE:-60}s.
  --run-now      Publish a single cycle and exit (same as ONESHOT=1).
  --install-cron Install/update the user crontab entry that publishes one
                 cycle every minute, so SYSTEM STATUS stays fresh.
  --remove-cron  Remove that crontab entry.
  --status       Show the installed entry, the log mtime and the last cycle.
EOF
}

publisher_cron_line() {
    printf '%s flock -n %q -c %q >>%q 2>&1 %s' \
        "$PUBLISHER_SCHEDULE" \
        "$PUBLISHER_LOCK" \
        "QUIET=1 $SCRIPT_PATH --run-now" \
        "$PUBLISHER_LOG" \
        "$PUBLISHER_MARKER"
}

install_cron() {
    if ! command -v crontab >/dev/null 2>&1; then
        echo "crontab command not found" >&2
        return 2
    fi

    local tmp
    tmp="$(mktemp)"
    # Idempotent: drop any previous entry carrying our marker, then append.
    crontab -l 2>/dev/null | grep -Fv "$PUBLISHER_MARKER" > "$tmp" || true
    printf '%s\n' "$(publisher_cron_line)" >> "$tmp"
    crontab "$tmp"
    rm -f "$tmp"

    echo "installed_crontab=$(publisher_cron_line)"
    echo "Install the crontab snapshot exporter too, so the UI shows this entry:"
    echo "  ./scripts/export_crontab_snapshots.sh --run-now"
}

remove_cron() {
    if ! command -v crontab >/dev/null 2>&1; then
        echo "crontab command not found" >&2
        return 2
    fi

    local tmp
    tmp="$(mktemp)"
    crontab -l 2>/dev/null | grep -Fv "$PUBLISHER_MARKER" > "$tmp" || true
    crontab "$tmp"
    rm -f "$tmp"
    echo "removed_crontab_entries_for=$PUBLISHER_JOB_NAME"
}

status() {
    local generated="" age="never" mtime=""
    if [[ -f "$REPORT_FILE" ]]; then
        generated="$(grep -m1 '^SUMMARY GENERATED_AT=' "$REPORT_FILE" 2>/dev/null | cut -d= -f2- || true)"
        mtime="$(date -r "$REPORT_FILE" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)"
        local age_seconds
        age_seconds=$(( $(date +%s) - $(stat -c %Y "$REPORT_FILE" 2>/dev/null || date +%s) ))
        if (( age_seconds > ROTATE * 2 )); then
            age="STALE (${age_seconds}s old, expected <= $((ROTATE * 2))s)"
        else
            age="fresh (${age_seconds}s old)"
        fi
    fi

    echo "Report file: $REPORT_FILE"
    echo "Report mtime: ${mtime:--}"
    echo "Last cycle: ${generated:--}"
    echo "Freshness: $age"
    echo "Schedule: $PUBLISHER_SCHEDULE"
    echo "Publisher log: $PUBLISHER_LOG"
    echo "Publisher lock: $PUBLISHER_LOCK"
    echo "Matching crontab entries:"
    (crontab -l 2>/dev/null || true) | grep -F "$PUBLISHER_MARKER" || echo "(none)"
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
case "${1:-}" in
    --run-now)
        publish_cycle
        exit 0
        ;;
    --install-cron)
        install_cron
        exit $?
        ;;
    --remove-cron)
        remove_cron
        exit $?
        ;;
    --status)
        status
        exit 0
        ;;
    --help|-h)
        usage
        exit 0
        ;;
    "")
        ;;
    *)
        echo "Unknown option: $1" >&2
        usage >&2
        exit 1
        ;;
esac

# Backwards-compatible single-cycle mode.
if [[ -n "${ONESHOT:-}" ]]; then
    publish_cycle
    exit 0
fi

while true; do
    clear
    publish_cycle
    sleep "$ROTATE"
done

exit 0
