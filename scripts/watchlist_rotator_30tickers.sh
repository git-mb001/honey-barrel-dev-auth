#!/usr/bin/env bash
#
# =============================================================================
# WATCHLIST ROTATOR v2.1.1
# =============================================================================
# (c) 2026 Honey Barrel Labs
#
# PURPOSE
# -------
# Persistent FIFO scheduler for the 30-ticker investment watchlist.
# The script is intended to be executed by cron every 3 minutes and to start
# the existing report generator one ticker at a time in persistent rotation.
#
# GENERATOR
# ---------
#   /home/me/git-repo/honey-barrel-finale/workspace/scripts/
#   daily_investment_watchlist_report_generator.sh
#
# HARD GUARANTEES / INVARIANTS
# ----------------------------
# 1. ROTATION IS STATE-BASED, NOT CLOCK-BASED.
#    The next ticker is read from a persistent index. The wall clock is used
#    only to decide whether the current cron invocation is inside the trading
#    window.
#
# 2. NO SUCCESSFUL ENQUEUE = NO ROTATION ADVANCE.
#    The persistent rotation pointer is advanced only after a NEW queue record
#    has been successfully written. A failed filesystem write therefore cannot
#    silently consume a ticker.
#
# 3. CRASH-SAFE ROTATION COMMIT.
#    A persistent transaction marker records the selected index/ticker before
#    queue insertion. If the process dies between queue insertion and pointer
#    commit, the next invocation repairs the transaction before doing anything
#    else. This prevents a selected ticker from being lost or selected twice
#    because of a normal process crash/restart.
#
# 4. SINGLE STATE OWNER.
#    flock protects all queue/rotation state mutations. Concurrent cron
#    invocations cannot modify the scheduler state simultaneously.
#
# 5. FIFO ORDER.
#    New rotation jobs are appended to queue.tsv and are started from its head.
#    Retries are appended to the tail and DO NOT consume a new rotation slot.
#
# 6. HARD PARALLELISM LIMIT.
#    This rotator starts at most MAX_PARAREL_CRONTASKS_RUN=5 jobs at once.
#    The generator is also configured with the same limit as an additional
#    defensive layer.
#
# 7. RETRIES DO NOT CHANGE ROTATION.
#    A failed report may be retried up to MAX_RETRIES times, but the retry is
#    the same logical job and does not advance the 30-ticker rotation.
#
# 8. DUPLICATE JOB PROTECTION.
#    A job ID cannot be inserted if it already exists in QUEUED, RUNNING, DONE
#    or FAILED state. Rotation jobs also carry a unique timestamp including
#    seconds plus PID, while the persistent index prevents a ticker from being
#    selected twice in the same rotation cycle.
#
# 9. PERSISTENT STATE.
#    Queue, rotation index, transaction marker and job state live on disk and
#    survive normal script restarts and Ubuntu reboots.
#
# 10. ROTATION ORDER IS EXACTLY:
#       NVDA TSLA AAPL META AMD PLTR INTC MSFT GOOGL GOOG
#       SMCI MU NFLX AMZN MRVL TTD CSCO CRWD PYPL SOFI
#       OPEN PATH NOK NU AAL ZBAO ZCMD CHAI AEHL FFAI
#    After FFAI, the next ticker is NVDA.
#
# 30 TICKERS x 3 MINUTES
# ----------------------
# 30 tickers * 3 minutes = 90 minutes for one complete scheduling cycle.
# This is a HARD scheduling cadence, not a guarantee that all 30 reports will
# finish within 90 minutes. Report execution time, retries and the 5-job limit
# can extend the time until all reports are completed.
#
# TRADING WINDOW
# --------------
#   START: 15:30 inclusive
#   END:   21:45 exclusive
#
# Therefore an invocation at 21:45 does NOT enqueue a new rotation ticker.
#
# RECOMMENDED CRON
# ----------------
# If cron should invoke this script every 3 minutes only inside 15:30-21:42:
#
#   30-59/3 15 * * 1-5 /path/to/watchlist_rotator_30tickers_v2.1.sh
#   */3 16-20 * * 1-5 /path/to/watchlist_rotator_30tickers_v2.1.sh
#   0-42/3 21 * * 1-5 /path/to/watchlist_rotator_30tickers_v2.1.sh
#
# If 21:45 should also invoke the script, use 0-45/3 for the last line;
# the script itself will still reject 21:45 because END is exclusive.
#
# IMPORTANT DESIGN NOTE
# ---------------------
# v2.1.1 HOTFIX: WORKER MUST NOT INHERIT THE GLOBAL FLOCK FD
# -----------------------------------------------------------
# The rotator holds the global flock on file descriptor 9. Background worker
# processes MUST close FD 9 before starting the report generator. If a worker
# inherits FD 9, the parent rotator can exit while the lock remains held by the
# worker for up to RUN_TIMEOUT_SECONDS, causing subsequent cron invocations to
# block for LOCK_WAIT_SECONDS and potentially miss rotation ticks.
#
# The worker therefore executes `exec 9>&-` before invoking the generator.
# This does NOT remove scheduler serialization: the parent rotator keeps FD 9
# open until its invocation exits. It only prevents child workers from owning
# the scheduler lock.
#
# The script deliberately does NOT infer a ticker from the current minute.
# If cron is delayed, skipped, or temporarily blocked by flock, the next
# invocation continues with the next persistent ticker. No ticker is skipped
# merely because the clock moved forward.
# =============================================================================

set -u
set -o pipefail

###############################################################################
# CONFIGURATION
###############################################################################

WORKSPACE="/home/me/git-repo/honey-barrel-finale/workspace"
SCRIPT="$WORKSPACE/scripts/daily_investment_watchlist_report_generator.sh"
STATE_DIR="$WORKSPACE/reports/.cron_state/watchlist_rotator_30tickers"

QUEUE_FILE="$STATE_DIR/queue.tsv"
LOCK_FILE="$STATE_DIR/rotator.lock"
MAIN_LOG="$STATE_DIR/watchlist_rotator.log"
ROTATION_INDEX_FILE="$STATE_DIR/rotation_index"
ROTATION_PENDING_FILE="$STATE_DIR/rotation_pending"

RUNNING_DIR="$STATE_DIR/running"
DONE_DIR="$STATE_DIR/done"
FAILED_DIR="$STATE_DIR/failed"

LOCK_WAIT_SECONDS=5
MAX_PARAREL_CRONTASKS_RUN=5
RUN_TIMEOUT_SECONDS=1800
MAX_RETRIES=3

START_HOUR=15
START_MINUTE=30
END_HOUR=21
END_MINUTE=45

TICKERS=(
    NVDA TSLA AAPL META AMD PLTR INTC MSFT GOOGL GOOG
    SMCI MU NFLX AMZN MRVL TTD CSCO CRWD PYPL SOFI
    OPEN PATH NOK NU AAL ZBAO ZCMD CHAI AEHL FFAI
)

GENERATOR_ENV=(
    "LOCK_WAIT_SECONDS=5"
    "MAX_PARAREL_CRONTASKS_RUN=5"
    "HERMES_MCP_BOOTSTRAP_STRICT=false"
    "DISABLE_TERMINAL_MCP_FOR_RUN=false"
    "HERMES_PERSISTENT_READY_WARMUP=false"
    "TIMEOUT_RETEST_ATTEMPTS=0"
    "RUN_TIMEOUT_SECONDS=1800"
    "DIRECT_ALPACA_FALLBACK_ON_SKILL_FAILURE=true"
    "DIRECT_ALPACA_ONLY_MODE=false"
)

###############################################################################
# INITIALIZATION
###############################################################################

mkdir -p "$STATE_DIR" "$RUNNING_DIR" "$DONE_DIR" "$FAILED_DIR"
touch "$QUEUE_FILE" "$MAIN_LOG"

if [[ ! -f "$ROTATION_INDEX_FILE" ]]; then
    printf '0\n' > "$ROTATION_INDEX_FILE"
fi

###############################################################################
# LOGGING
###############################################################################

log()
{
    local level="$1"
    shift
    printf '[%s] [%s] %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S%z')" \
        "$level" \
        "$*" >> "$MAIN_LOG"
}

###############################################################################
# TIME
###############################################################################

current_minutes()
{
    local h m
    h="$(date '+%H')"
    m="$(date '+%M')"
    echo $((10#$h * 60 + 10#$m))
}

START_TOTAL_MINUTES=$((START_HOUR * 60 + START_MINUTE))
END_TOTAL_MINUTES=$((END_HOUR * 60 + END_MINUTE))

###############################################################################
# ROTATION STATE HELPERS
###############################################################################

read_rotation_index()
{
    local index=0
    [[ -f "$ROTATION_INDEX_FILE" ]] && read -r index < "$ROTATION_INDEX_FILE" || true

    if [[ ! "$index" =~ ^[0-9]+$ ]]; then
        log "WARN" "Invalid rotation index '$index'; resetting to 0"
        index=0
    fi

    echo "$((index % ${#TICKERS[@]}))"
}

write_rotation_index()
{
    local index="$1"
    local tmp="${ROTATION_INDEX_FILE}.tmp.$$"

    printf '%s\n' "$index" > "$tmp" || return 1
    mv -f "$tmp" "$ROTATION_INDEX_FILE" || {
        rm -f "$tmp"
        return 1
    }
    return 0
}

###############################################################################
# ROTATION TRANSACTION RECOVERY
#
# Format of ROTATION_PENDING_FILE:
#   INDEX\tNEXT_INDEX\tTICKER\tJOB_ID\tSCHEDULED_EPOCH
#
# The marker is intentionally written BEFORE queue insertion. Recovery is
# always performed while holding the global flock.
###############################################################################

recover_rotation_transaction()
{
    [[ -s "$ROTATION_PENDING_FILE" ]] || return 0

    local index next_index ticker job_id scheduled_epoch
    IFS=$'\t' read -r index next_index ticker job_id scheduled_epoch < "$ROTATION_PENDING_FILE"

    if [[ ! "$index" =~ ^[0-9]+$ || ! "$next_index" =~ ^[0-9]+$ || -z "$ticker" || -z "$job_id" ]]; then
        log "ERROR" "Corrupt rotation transaction marker; refusing automatic mutation"
        return 1
    fi

    log "RECOVER" "Pending rotation transaction: index=$index ticker=$ticker job=$job_id next_index=$next_index"

    # Case A: queue/state contains the job. The enqueue succeeded before the
    # crash, so commit the next index now.
    if job_exists "$job_id"; then
        if ! write_rotation_index "$next_index"; then
            log "ERROR" "Could not commit recovered rotation index=$next_index"
            return 1
        fi
        rm -f "$ROTATION_PENDING_FILE" || {
            log "ERROR" "Could not remove committed rotation transaction marker"
            return 1
        }
        log "RECOVER" "Recovered committed job=$job_id ticker=$ticker index=$index -> $next_index"
        return 0
    fi

    # Case B: job is not present anywhere. The process died before queue append
    # completed. Re-insert the exact same job, then commit the same next index.
    if ! append_queue_record "$job_id" "$ticker" "$scheduled_epoch" 0; then
        log "ERROR" "Could not recover missing queued job=$job_id ticker=$ticker"
        return 1
    fi

    if ! write_rotation_index "$next_index"; then
        log "ERROR" "Recovered queue record but could not commit index=$next_index; marker retained for next run"
        return 1
    fi

    rm -f "$ROTATION_PENDING_FILE" || {
        log "ERROR" "Could not remove recovered rotation transaction marker"
        return 1
    }

    log "RECOVER" "Re-enqueued and committed pending ticker=$ticker job=$job_id index=$index -> $next_index"
    return 0
}

###############################################################################
# QUEUE / JOB STATE
###############################################################################

queue_size()
{
    [[ -s "$QUEUE_FILE" ]] && wc -l < "$QUEUE_FILE" || echo 0
}

running_count()
{
    find "$RUNNING_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l
}

job_exists()
{
    local job_id="$1"

    grep -Fq "$job_id"$'\t' "$QUEUE_FILE" 2>/dev/null && return 0
    [[ -d "$RUNNING_DIR/$job_id" ]] && return 0
    [[ -d "$DONE_DIR/$job_id" ]] && return 0
    [[ -d "$FAILED_DIR/$job_id" ]] && return 0
    return 1
}

append_queue_record()
{
    local job_id="$1" ticker="$2" scheduled_epoch="$3" attempt="$4"

    if job_exists "$job_id"; then
        log "DUPLICATE" "Refusing duplicate job insertion: job=$job_id ticker=$ticker"
        return 10
    fi

    printf '%s\t%s\t%s\t%s\n' \
        "$job_id" "$ticker" "$scheduled_epoch" "$attempt" >> "$QUEUE_FILE" || {
        log "ERROR" "Queue append failed: job=$job_id ticker=$ticker"
        return 1
    }

    log "QUEUE" "Queued job=$job_id ticker=$ticker attempt=$attempt queue_size=$(queue_size)"
    return 0
}

enqueue_job()
{
    append_queue_record "$@"
}

get_first_job()
{
    head -n 1 "$QUEUE_FILE"
}

remove_queue_job()
{
    local target_job="$1"
    local tmp="${QUEUE_FILE}.tmp.$$"

    awk -F '\t' -v job="$target_job" '$1 != job { print }' "$QUEUE_FILE" > "$tmp" || {
        rm -f "$tmp"
        return 1
    }

    mv -f "$tmp" "$QUEUE_FILE" || {
        rm -f "$tmp"
        return 1
    }
    return 0
}

###############################################################################
# ROTATION ENQUEUE
#
# This is the critical v2.1 transaction:
#   1. Read current index.
#   2. Build unique job ID.
#   3. Persist pending transaction marker.
#   4. Append queue record.
#   5. Atomically commit next index.
#   6. Remove pending marker.
#
# If the process dies between these operations, recover_rotation_transaction()
# repairs the state on the next invocation.
###############################################################################

enqueue_current_slot()
{
    local now epoch index next_index ticker slot_key job_id tmp

    now="$(current_minutes)"
    epoch="$(date +%s)"

    (( now >= START_TOTAL_MINUTES && now < END_TOTAL_MINUTES )) || return 0

    index="$(read_rotation_index)"
    ticker="${TICKERS[$index]}"
    next_index=$(( (index + 1) % ${#TICKERS[@]} ))

    slot_key="$(date '+%Y%m%d_%H%M%S')_$$"
    job_id="${slot_key}_${ticker}"

    # Persist intent BEFORE changing queue state.
    tmp="${ROTATION_PENDING_FILE}.tmp.$$"
    printf '%s\t%s\t%s\t%s\t%s\n' \
        "$index" "$next_index" "$ticker" "$job_id" "$epoch" > "$tmp" || return 1
    mv -f "$tmp" "$ROTATION_PENDING_FILE" || {
        rm -f "$tmp"
        return 1
    }

    log "ROTATE" "Selected ticker=$ticker index=$index next_index=$next_index job=$job_id"

    if ! append_queue_record "$job_id" "$ticker" "$epoch" 0; then
        log "ERROR" "Rotation enqueue failed; ticker=$ticker NOT consumed"
        rm -f "$ROTATION_PENDING_FILE" || true
        return 1
    fi

    if ! write_rotation_index "$next_index"; then
        log "ERROR" "Queue committed but rotation index commit failed; transaction marker retained for recovery"
        return 1
    fi

    if ! rm -f "$ROTATION_PENDING_FILE"; then
        log "ERROR" "Rotation index committed but pending marker could not be removed; next run will reconcile it"
        return 1
    fi

    log "ROTATE" "Committed ticker=$ticker index=$index -> next_index=$next_index"
    return 0
}

###############################################################################
# JOB START
#
# IMPORTANT v2.1.1: start_job() launches workers only after the parent has
# acquired the global lock. The worker immediately closes FD 9, so the lock
# lifetime is owned exclusively by the rotator invocation.
###############################################################################

start_job()
{
    local job_id="$1" ticker="$2" scheduled_epoch="$3" attempt="$4"
    local job_dir="$RUNNING_DIR/$job_id"
    local job_log="$job_dir/job.log"
    local pid_file="$job_dir/pid"
    local meta_file="$job_dir/meta"
    local status_file="$job_dir/status"

    if [[ -e "$job_dir" ]]; then
        log "ERROR" "Refusing to start job whose RUNNING state already exists: $job_id"
        return 1
    fi

    mkdir "$job_dir" || return 1

    cat > "$meta_file" <<META
JOB_ID=$job_id
TICKER=$ticker
SCHEDULED_EPOCH=$scheduled_epoch
ATTEMPT=$attempt
STARTED_EPOCH=$(date +%s)
STARTED_AT=$(date '+%Y-%m-%d %H:%M:%S%z')
META

    : > "$status_file"

    log "START" "Starting job=$job_id ticker=$ticker attempt=$attempt running=$(running_count)/$MAX_PARAREL_CRONTASKS_RUN"

    (
        set +e

        # =====================================================================
        # CRITICAL v2.1.1 LOCK-FD HOTFIX
        # =====================================================================
        # The parent rotator owns the global flock on FD 9. Because this worker
        # is started in the background, Bash would otherwise inherit FD 9.
        #
        # That inheritance is dangerous: the parent can print
        # "Rotator invocation finished" and exit, but the worker would still
        # hold an open reference to the flock. The next cron invocation would
        # then wait for LOCK_WAIT_SECONDS even though the rotator itself had
        # already finished.
        #
        # Close FD 9 BEFORE launching the generator. The worker must never hold
        # the rotator's global scheduler lock.
        exec 9>&-

        export WATCHLIST_TICKERS="$ticker"
        timeout --signal=TERM --kill-after=30 "$RUN_TIMEOUT_SECONDS" \
            env "${GENERATOR_ENV[@]}" "$SCRIPT" --run-now \
            >> "$job_log" 2>&1
        rc=$?
        printf '%s\n' "$rc" > "$status_file"
        exit "$rc"
    ) &

    local pid=$!
    printf '%s\n' "$pid" > "$pid_file"

    log "START" "Job started: job=$job_id ticker=$ticker pid=$pid timeout=${RUN_TIMEOUT_SECONDS}s"
    return 0
}

###############################################################################
# FINISH / RETRY
###############################################################################

finish_success()
{
    local job_id="$1" ticker="$2" attempt="$3" rc="$4"
    local source_dir="$RUNNING_DIR/$job_id"
    local destination_dir="$DONE_DIR/$job_id"

    mkdir -p "$destination_dir"
    [[ -d "$source_dir" ]] && cp -a "$source_dir/." "$destination_dir/" 2>/dev/null || true

    cat > "$destination_dir/result" <<RESULT
RESULT=SUCCESS
JOB_ID=$job_id
TICKER=$ticker
ATTEMPT=$attempt
EXIT_CODE=$rc
FINISHED_AT=$(date '+%Y-%m-%d %H:%M:%S%z')
RESULT

    rm -rf "$source_dir"
    log "SUCCESS" "Completed job=$job_id ticker=$ticker attempt=$attempt exit_code=$rc"
}

retry_failed_job()
{
    local job_id="$1" ticker="$2" scheduled_epoch="$3" attempt="$4" rc="$5"
    local next_attempt=$((attempt + 1))
    local source_dir="$RUNNING_DIR/$job_id"
    local failed_dir="$FAILED_DIR/$job_id"

    mkdir -p "$failed_dir"
    [[ -d "$source_dir" ]] && cp -a "$source_dir/." "$failed_dir/" 2>/dev/null || true

    cat > "$failed_dir/last_result" <<RESULT
RESULT=FAILED
JOB_ID=$job_id
TICKER=$ticker
ATTEMPT=$attempt
EXIT_CODE=$rc
FAILED_AT=$(date '+%Y-%m-%d %H:%M:%S%z')
RESULT

    rm -rf "$source_dir"

    if (( next_attempt <= MAX_RETRIES )); then
        local retry_job_id="${job_id}.retry${next_attempt}"

        if enqueue_job "$retry_job_id" "$ticker" "$scheduled_epoch" "$next_attempt"; then
            log "RETRY" "Job failed: job=$job_id ticker=$ticker exit_code=$rc; queued retry=$retry_job_id attempt=$next_attempt/$MAX_RETRIES"
        else
            log "ERROR" "Could not queue retry for job=$job_id ticker=$ticker"
        fi
    else
        log "FAILED" "Job permanently failed: job=$job_id ticker=$ticker attempts_exhausted=$MAX_RETRIES exit_code=$rc"
    fi
}

###############################################################################
# REAP COMPLETED JOBS
###############################################################################

reap_jobs()
{
    local job_dir job_id meta_file status_file rc pid

    for job_dir in "$RUNNING_DIR"/*; do
        [[ -d "$job_dir" ]] || continue
        job_id="$(basename "$job_dir")"
        meta_file="$job_dir/meta"
        status_file="$job_dir/status"
        [[ -f "$meta_file" ]] || continue

        # shellcheck disable=SC1090
        source "$meta_file"

        if [[ -s "$status_file" ]]; then
            rc="$(cat "$status_file")"
            if [[ "$rc" =~ ^[0-9]+$ ]]; then
                if (( rc == 0 )); then
                    finish_success "$JOB_ID" "$TICKER" "$ATTEMPT" "$rc"
                else
                    retry_failed_job "$JOB_ID" "$TICKER" "$SCHEDULED_EPOCH" "$ATTEMPT" "$rc"
                fi
            fi
            continue
        fi

        if [[ -f "$job_dir/pid" ]]; then
            pid="$(cat "$job_dir/pid")"
            if [[ "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null; then
                log "WARN" "Tracked process disappeared without status: job=$JOB_ID ticker=$TICKER pid=$pid"
                printf '125\n' > "$status_file"
            fi
        fi
    done
}

###############################################################################
# QUEUED JOB STARTER
#
# Queue-to-running transition is checked carefully. If a previous process died
# after creating RUNNING state but before removing the queue line, the stale
# queue entry is discarded because the job already exists in RUNNING state.
###############################################################################

start_queued_jobs()
{
    while true; do
        local running first_job job_id ticker scheduled_epoch attempt

        running="$(running_count)"
        (( running < MAX_PARAREL_CRONTASKS_RUN )) || break

        first_job="$(get_first_job)"
        [[ -n "$first_job" ]] || break

        IFS=$'\t' read -r job_id ticker scheduled_epoch attempt <<< "$first_job"

        if [[ -z "$job_id" || -z "$ticker" || -z "$scheduled_epoch" || -z "$attempt" ]]; then
            log "ERROR" "Invalid queue entry; removing malformed record: $first_job"
            sed -i '1d' "$QUEUE_FILE" || return 1
            continue
        fi

        if [[ -d "$RUNNING_DIR/$job_id" ]]; then
            log "RECOVER" "Queue entry already has RUNNING state; removing stale duplicate queue record: $job_id"
            remove_queue_job "$job_id" || return 1
            continue
        fi

        if [[ -d "$DONE_DIR/$job_id" || -d "$FAILED_DIR/$job_id" ]]; then
            log "RECOVER" "Queue entry already has terminal state; removing stale queue record: $job_id"
            remove_queue_job "$job_id" || return 1
            continue
        fi

        # Create RUNNING state first. If this fails, leave the queue untouched.
        if ! start_job "$job_id" "$ticker" "$scheduled_epoch" "$attempt"; then
            log "ERROR" "Could not create RUNNING state; queue entry retained: job=$job_id"
            return 1
        fi

        # Only remove the queue record after the process has been launched.
        # If this filesystem operation fails, the next invocation sees RUNNING
        # state and safely removes the stale queue entry without launching twice.
        if ! remove_queue_job "$job_id"; then
            log "ERROR" "Could not remove queue record after starting job=$job_id; RUNNING state retained for recovery"
            return 1
        fi
    done
}

###############################################################################
# STATUS
###############################################################################

write_status_summary()
{
    local queue running now window index next_ticker
    queue="$(queue_size)"
    running="$(running_count)"
    now="$(date '+%Y-%m-%d %H:%M:%S%z')"
    index="$(read_rotation_index)"
    next_ticker="${TICKERS[$index]}"

    if (( $(current_minutes) >= START_TOTAL_MINUTES && $(current_minutes) < END_TOTAL_MINUTES )); then
        window="OPEN"
    else
        window="CLOSED"
    fi

    log "STATUS" "window=$window queue=$queue running=$running/$MAX_PARAREL_CRONTASKS_RUN next_index=$index next_ticker=$next_ticker time=$now"
}

###############################################################################
# SIGNAL / EXIT
###############################################################################

cleanup()
{
    log "EXIT" "Rotator invocation finished"
}

trap cleanup EXIT

###############################################################################
# GLOBAL LOCK
###############################################################################

exec 9>"$LOCK_FILE"

if ! flock -w "$LOCK_WAIT_SECONDS" 9; then
    log "LOCK" "Could not acquire rotator lock within ${LOCK_WAIT_SECONDS}s; exiting"
    exit 75
fi

###############################################################################
# VALIDATION
###############################################################################

if (( ${#TICKERS[@]} != 30 )); then
    log "ERROR" "Hard validation failed: expected 30 tickers, found ${#TICKERS[@]}"
    exit 2
fi

if [[ ! -x "$SCRIPT" ]]; then
    log "ERROR" "Generator script missing or not executable: $SCRIPT"
    exit 1
fi

if ! recover_rotation_transaction; then
    log "ERROR" "Rotation transaction recovery failed; refusing to consume a new ticker"
    exit 3
fi

###############################################################################
# MAIN
###############################################################################

log "RUN" "Rotator tick started"

# 1. Reap completed/failed jobs.
reap_jobs

# 2. Enqueue exactly one NEW rotation ticker when inside the configured window.
#    Retries are never created here and therefore never advance rotation.
enqueue_current_slot || log "ERROR" "Current rotation slot was not committed"

# 3. Fill available worker slots from the FIFO queue.
start_queued_jobs || log "ERROR" "Queue processing stopped because a state transition failed"

# 4. Reap very short jobs that may already have finished.
reap_jobs

# 5. Fill any newly freed worker slot.
start_queued_jobs || log "ERROR" "Second queue processing pass failed"

# 6. Persist operational status in the main log.
write_status_summary

log "RUN" "Rotator tick finished"
exit 0
