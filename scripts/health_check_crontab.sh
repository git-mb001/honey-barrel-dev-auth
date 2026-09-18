#!/usr/bin/env bash 

# Cycle interval in seconds (override for testing: ROTATE=10 ./scripts/health_check_crontab.sh).
ROTATE="${ROTATE:-60}"

# Resolve paths from the script location so the loop also works when started
# from cron/systemd, not only from the repository root. Every cycle is published
# into reports/ so the UI can embed it as "CRONTABS STATUS" via
# /reports/view/.cron_state/health_check_crontab.log?tail=1&latest=400&refresh=60
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_DIR="${WORKSPACE_DIR:-$(cd "$HERE/.." && pwd)}"
STATE_DIR="${STATE_DIR:-$WORKSPACE_DIR/reports/.cron_state}"
REPORT_FILE="${REPORT_FILE:-$STATE_DIR/health_check_crontab.log}"

cron_status() { 
    echo "[1/3] Check cron service status"
    systemctl --no-pager status cron
}

hermes_processes() {
    echo "[2/3] Running Hermes (cron) processes"
    HERMES_PROCS="$(ps -eo pid=,stat=,etimes=,args= | awk '
    /hermes --oneshot Use only/ && $0 !~ /awk|grep/ {
        pid = $1
        stat = $2
        etimes = $3
        symbol = "-"

        if (match($0, /watchlist [A-Z0-9._-]+/)) {
            symbol = substr($0, RSTART, RLENGTH)
            sub(/^watchlist /, "", symbol)
        }

        print pid"\t"etimes"\t"stat"\t"symbol
    }
' | sort -k2,2nr)"

echo -e "\n"

if [[ -n "$HERMES_PROCS" ]]; then
    HERMES_COUNT="$(printf "%s\n" "$HERMES_PROCS" | wc -l | tr -d ' ')"
else
    HERMES_COUNT=0
fi

echo -e "Running Hermes (watchers) processes: ${HERMES_COUNT}\n"

if (( HERMES_COUNT > 0 )); then
    echo "Hermes runtime list (longest -> shortest):"
    echo "PID      ELAPSED   STAT   SYMBOL  LOG"

    while IFS=$'\t' read -r PID ETIMES STAT SYMBOL; do
        [[ -z "$PID" ]] && continue
        HOURS=$((ETIMES / 3600))
        MINUTES=$(((ETIMES % 3600) / 60))
        SECONDS=$((ETIMES % 60))
        LOG_PATH="-"
        if [[ "$SYMBOL" != "-" ]]; then
            LOG_PATH="$WORKSPACE_DIR/reports/.cron_state/cron_${SYMBOL}.log"
        fi
        printf "%-8s %02d:%02d:%02d %-6s %-7s %s\n" "$PID" "$HOURS" "$MINUTES" "$SECONDS" "$STAT" "$SYMBOL" "$LOG_PATH"
    done <<< "$HERMES_PROCS"
else
    echo "Hermes runtime list: no matching processes"
fi
}

hermes_crontabs() {

    echo -e "[3/3] Running Hermes (Runner script) processes\n"

    # ------------------------------------------------------------
    # Find running daily_investment_watchlist_report_generator.sh
    # processes and extract:
    #   PID
    #   elapsed time
    #   ticker/symbol
    #   MAX_PARAREL_CRONTASKS_RUN
    #
    # We intentionally parse the ORIGINAL command line here.
    # Do NOT pipe through grep/awk and then try to recover variables
    # from the shortened output.
    # ------------------------------------------------------------

    mapfile -t RUNNING_LINES < <(
        ps -eo pid=,etimes=,args= |
        awk '
            /daily_investment_watchlist_report_generator\.sh/ &&
            /--run-now/ &&
            $0 !~ /health_check_docker\.sh/ &&
            $0 !~ /awk/ &&
            $0 !~ /grep/ {

                pid    = $1
                etimes = $2

                symbol = "-"
                maxpar = "-"

                # ------------------------------------------------
                # Extract watchlist symbol
                # Examples:
                #   WATCHLIST_TICKERS="NVDA"
                #   WATCHLIST_TICKERS='\''NVDA'\''
                #   watchlist NVDA
                # ------------------------------------------------

                if (match($0, /WATCHLIST_TICKERS=[^ ]+/)) {
                    value = substr($0, RSTART, RLENGTH)
                    sub(/^WATCHLIST_TICKERS=/, "", value)

                    # Remove quotes
                    gsub(/'\''/, "", value)
                    gsub(/"/, "", value)

                    # If multiple tickers exist, display them all
                    symbol = value
                }
                else if (match($0, /watchlist [A-Z0-9._-]+/)) {
                    value = substr($0, RSTART, RLENGTH)
                    sub(/^watchlist /, "", value)
                    symbol = value
                }

                # ------------------------------------------------
                # Extract MAX_PARAREL_CRONTASKS_RUN
                # ------------------------------------------------

                if (match($0, /MAX_PARAREL_CRONTASKS_RUN=[0-9]+/)) {
                    value = substr($0, RSTART, RLENGTH)
                    sub(/^MAX_PARAREL_CRONTASKS_RUN=/, "", value)
                    maxpar = value
                }

                print pid "\t" etimes "\t" symbol "\t" maxpar
            }
        '
    )

    RUNNING_COUNT="${#RUNNING_LINES[@]}"

    echo "Running Hermes daily_investment_watchlist_report_generator.sh scripts: ${RUNNING_COUNT}"
    echo

    # ------------------------------------------------------------
    # No runners
    # ------------------------------------------------------------

    if (( RUNNING_COUNT == 0 )); then
        echo "Running watchers(symbols): none"
        echo "Maximum parallel tasks: 0"
        return 0
    fi

    # ------------------------------------------------------------
    # Determine MAX_PARAREL_CRONTASKS_RUN
    # ------------------------------------------------------------

    detected_max_parallel=0

    for line in "${RUNNING_LINES[@]}"; do

        IFS=$'\t' read -r PID ETIMES SYMBOL MAXPAR <<< "$line"

        if [[ "$MAXPAR" =~ ^[0-9]+$ ]]; then

            if (( MAXPAR > detected_max_parallel )); then
                detected_max_parallel="$MAXPAR"
            fi

        fi

    done

    if (( detected_max_parallel > 0 )); then
        MAX_PARALLEL="$detected_max_parallel"
    else
        MAX_PARALLEL=1
    fi

    # ------------------------------------------------------------
    # Display watcher symbols
    # ------------------------------------------------------------

    echo -n "Running watchers(symbols): "

    for line in "${RUNNING_LINES[@]}"; do

        IFS=$'\t' read -r PID ETIMES SYMBOL MAXPAR <<< "$line"

        if [[ "$SYMBOL" == "-" || -z "$SYMBOL" ]]; then
            echo -n "unknown(PID:${PID}), "
        else
            echo -n "${SYMBOL}, "
        fi

    done

    echo
    echo "Maximum parallel tasks: ${MAX_PARALLEL}"

    # ------------------------------------------------------------
    # Optional detailed runner list
    # ------------------------------------------------------------

    echo
    echo "Runner details:"

    printf "%-8s %-10s %-20s %-8s\n" \
        "PID" "ELAPSED" "SYMBOL" "MAXPAR"

    for line in "${RUNNING_LINES[@]}"; do

        IFS=$'\t' read -r PID ETIMES SYMBOL MAXPAR <<< "$line"

        HOURS=$((ETIMES / 3600))
        MINUTES=$(((ETIMES % 3600) / 60))
        SECONDS=$((ETIMES % 60))

        printf "%-8s %02d:%02d:%02d %-20s %-8s\n" \
            "$PID" \
            "$HOURS" \
            "$MINUTES" \
            "$SECONDS" \
            "$SYMBOL" \
            "$MAXPAR"

    done
}


# Render one full cycle. Kept as a function so the exact same text is printed to
# the terminal AND published to REPORT_FILE for the "CRONTABS STATUS" UI page.
render_report() {
    echo "Executing (every ${ROTATE}s): docker ps + hermes watchers + hermes ps crontabs (formated)..."
    echo
    cron_status
    echo -e "\n\n"
    hermes_processes
    echo -e "\n\n"
    hermes_crontabs
}

while true; do
    clear
    mkdir -p "$STATE_DIR"
    # Publish atomically: write a temporary copy and rename it, so the UI never
    # renders a half-written cycle.
    render_report | tee "${REPORT_FILE}.tmp"
    mv -f "${REPORT_FILE}.tmp" "$REPORT_FILE"
    # Rotate
    sleep ${ROTATE}
done

exit 0

