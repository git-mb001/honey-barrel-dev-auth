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
## Usage:
##   ./scripts/health_check_crontab.sh              # loop every 60s
##   ROTATE=5 ./scripts/health_check_crontab.sh     # faster loop (testing)
##   ONESHOT=1 ./scripts/health_check_crontab.sh    # render one cycle and exit

# Cycle interval in seconds.
ROTATE="${ROTATE:-60}"

# Resolve paths from the script location so the loop also works from cron/systemd.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_DIR="${WORKSPACE_DIR:-$(cd "$HERE/.." && pwd)}"
STATE_DIR="${STATE_DIR:-$WORKSPACE_DIR/reports/.cron_state}"
REPORT_FILE="${REPORT_FILE:-$STATE_DIR/health_check_crontab.log}"

RUNNER_SCRIPT="daily_investment_watchlist_report_generator.sh"
LINE_WIDTH=80

hr() { printf '%*s\n' "$LINE_WIDTH" '' | tr ' ' '-'; }

format_elapsed() {
    local etimes="${1:-0}"
    printf '%02d:%02d:%02d' $((etimes / 3600)) $(((etimes % 3600) / 60)) $((etimes % 60))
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
            local symbol log_path
            symbol="-"
            if [[ "$args" =~ watchlist[[:space:]]([A-Z0-9._-]+) ]]; then
                symbol="${BASH_REMATCH[1]}"
            fi
            log_path="-"
            [[ "$symbol" != "-" ]] && log_path="reports/.cron_state/cron_${symbol}.log"
            printf '%-9s %-11s %-6s %-8s %s\n' \
                "$pid" "$(format_elapsed "$etimes")" "$stat" "$symbol" "$log_path"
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
            local symbol maxpar
            symbol="$(find_ticker_for_pid "$pid")"
            maxpar="-"
            if [[ "$args" =~ MAX_PARAREL_CRONTASKS_RUN=([0-9]+) ]]; then
                maxpar="${BASH_REMATCH[1]}"
                (( maxpar > max_parallel )) && max_parallel="$maxpar"
            fi
            printf '%-9s %-11s %-6s %-9s %-8s %s\n' \
                "$pid" "$(format_elapsed "$etimes")" "$stat" "$symbol" "$maxpar" "reports/.cron_state"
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

if [[ -n "${ONESHOT:-}" ]]; then
    mkdir -p "$STATE_DIR"
    render_report | tee "${REPORT_FILE}.tmp"
    mv -f "${REPORT_FILE}.tmp" "$REPORT_FILE"
    exit 0
fi

while true; do
    clear
    mkdir -p "$STATE_DIR"
    # Publish atomically: write a temporary copy and rename it, so the UI never
    # renders a half-written cycle.
    render_report | tee "${REPORT_FILE}.tmp"
    mv -f "${REPORT_FILE}.tmp" "$REPORT_FILE"
    sleep "$ROTATE"
done

exit 0
