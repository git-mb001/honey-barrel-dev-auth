#!/usr/bin/env bash
#
# =============================================================================
# WATCHLIST ROTATOR v2.2.0
# =============================================================================
# (c) 2026 Honey Barrel Labs
#
# PURPOSE
# -------
# Persistent FIFO scheduler for the 30-ticker investment watchlist.
# The script is intended to be executed by cron every 5 minutes and to start
# the existing report generator one ticker at a time in persistent rotation.
#
# GENERATOR
# ---------
#   /home/me/honey-barrel/honey-barrel-dev-auth/scripts/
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
#    This rotator starts at most MAX_PARAREL_CRONTASKS_RUN jobs at once
#    (default 10, matching the Ollama server's OLLAMA_NUM_PARALLEL).
#    The generator receives the same limit as an additional defensive layer.
#    Both the rotator gate and the generator env are derived from ONE variable,
#    so the two layers can never drift apart.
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
# 10. STALE RUNNING STATE IS RECLAIMABLE (v2.2.0).
#    A crash between `mkdir` of the RUNNING dir and the `pid` file used to leak
#    a worker slot permanently, because the queue record was then deleted as a
#    "duplicate" while the orphaned dir kept occupying capacity. Reap now
#    reclaims RUNNING dirs that have no meta/pid file, and RUNNING dirs whose
#    tracked PID is gone, after a grace period. A leaked slot is always
#    returned to the pool.
#
# 11. STALE JOBS ARE REAPED (v2.2.0).
#    After a reboot PIDs are recycled, so a `kill -0` liveness probe alone can
#    match an unrelated live process and pin a job in RUNNING forever. Every
#    RUNNING job is therefore also bounded by a wall-clock deadline derived
#    from STARTED_EPOCH. A job past its deadline is failed, not resurrected.
#
# 12. BOUNDED BACKLOG (v2.2.0).
#    The queue is capped at MAX_QUEUE_BACKLOG. When the backlog is full the
#    rotator refuses to enqueue further rotation slots instead of growing
#    without limit; the ticker is NOT consumed and the rotation pointer is
#    left untouched, so nothing is silently skipped.
#
# 13. ROTATION ORDER IS EXACTLY:
#       NVDA TSLA AAPL META AMD PLTR INTC MSFT GOOGL GOOG
#       SMCI MU NFLX AMZN MRVL TTD CSCO CRWD PYPL SOFI
#       OPEN PATH NOK NU AAL ZBAO ZCMD CHAI AEHL FFAI
#    After FFAI, the next ticker is NVDA.
#
# 30 TICKERS x 5 MINUTES
# ----------------------
# 30 tickers * 5 minutes = 150 minutes for one complete scheduling cadence.
# (2026-10-07: cadence widened from 3 to 5 minutes — steady-state concurrent
# runs drop from ~RUN_TIMEOUT/180 ≈ 8 to ~RUN_TIMEOUT/300 ≈ 5, matching the
# 4-slot / 4-CPU-capped Ollama instead of saturating it.)
# This is a HARD scheduling cadence, not a guarantee that all 30 reports will
# finish within 150 minutes. Report execution time, retries and the parallel
# job limit can extend the time until all reports are completed.
#
# PARALLELISM (v2.2.0) - WHY 10
# -----------------------------
# The local Ollama server runs the gemma4-hermes model with
# OLLAMA_NUM_PARALLEL=4 (docker-compose.yml), i.e. it can serve 4 concurrent
# requests and queues anything beyond that. MAX_PARAREL_CRONTASKS_RUN is a
# burst cap: at the 5-minute cadence steady-state concurrency is
# RUN_TIMEOUT/300 ≈ 5 jobs, so the cap binds only at window open (burst).
# It defaults to 6 (2026-10-07: lowered from 10 to match the 5-minute cadence);
# launching more than Ollama can serve only adds queueing latency and makes
# jobs hit RUN_TIMEOUT_SECONDS while doing no useful work.
#
# IMPORTANT: raising this limit assumes the generator can actually keep 10
# Hermes analyses isolated from each other. See KNOWN RISKS below before
# increasing it further.
#
# KNOWN RISKS AT HIGH PARALLELISM (in the GENERATOR, not this rotator)
# --------------------------------------------------------------------
# The generator names report artifacts with SECOND resolution:
#     investment_analysis_cycle_$(date +%Y%m%d_%H%M%S).json
# Two workers started in the same second therefore target the same path, and
# the generator's detect_latest_report_artifacts() picks the newest report by
# mtime across ALL runs. With concurrent jobs a run can adopt another
# ticker's report as its own. This rotator staggers launches by
# LAUNCH_STAGGER_SECONDS to shrink the collision window, but the underlying
# filename needs a PID/unique suffix in the generator to be truly safe.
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
# If cron should invoke this script every 5 minutes only inside 15:30-21:45:
#
#   30-59/5 15 * * 1-5 /path/to/watchlist_rotator_30tickers.sh
#   */5 16-20 * * 1-5 /path/to/watchlist_rotator_30tickers.sh
#   0-45/5 21 * * 1-5 /path/to/watchlist_rotator_30tickers.sh
#
# (2026-10-07: widened from /3 to /5. The 21:45 invocation never enqueues a
# new rotation ticker because END is exclusive; it only runs reaping/status.)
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

WORKSPACE="/home/me/honey-barrel/honey-barrel-dev-auth"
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

# NOTE ON THE "PARAREL" SPELLING
# ------------------------------
# MAX_PARAREL_CRONTASKS_RUN is misspelled, but it is the generator's documented
# public environment contract (see daily_investment_watchlist_report_generator.sh
# line 100). The typo MUST be preserved so the generator recognises it. Do not
# "fix" the spelling here.
#
# The value below is the SINGLE SOURCE OF TRUTH: the rotator's own admission
# gate and the MAX_PARAREL_CRONTASKS_RUN entry handed to the generator are both
# derived from it, so the two layers cannot drift apart.
# 6 = RUN_TIMEOUT(1500)/300 ≈ 5 steady-state jobs at the 5-min cadence plus a
# small burst buffer (2026-10-07: lowered from 10 so the window-open burst
# cannot instantly overflow Ollama's 4 slots and burn worker time in queue).
MAX_PARAREL_CRONTASKS_RUN="${MAX_PARAREL_CRONTASKS_RUN:-6}"

ROTATOR_LOCK_WAIT_SECONDS="${ROTATOR_LOCK_WAIT_SECONDS:-5}"
RUN_TIMEOUT_SECONDS="${RUN_TIMEOUT_SECONDS:-1500}"
MAX_RETRIES="${MAX_RETRIES:-3}"

# v2.4.1: hermes container name used by the worker's post-timeout oneshot
# cleanup. This was referenced but never defined, so under `set -u` the
# FALLBACK pkill failed with "unbound variable" and zombie `hermes --oneshot`
# processes were never cleaned up.
HERMES_CONTAINER="${HERMES_CONTAINER_NAME:-hermes}"

# v2.2.0 additions.
# Grace period before a RUNNING dir with no usable meta/pid is reclaimed. It
# must exceed the time start_job needs to mkdir + write meta + write pid, but
# stay small so a genuine crash does not cost a slot for long.
RUNNING_ORPHAN_GRACE_SECONDS="${RUNNING_ORPHAN_GRACE_SECONDS:-120}"

# Extra slack on top of RUN_TIMEOUT_SECONDS before a job is force-failed by
# the wall-clock deadline. Guards against recycled PIDs after a reboot.
# v2.4.0: raised from 120 to 420 so the reap deadline stays ABOVE the
# worker's own timeout (RUN_TIMEOUT_SECONDS + WORKER_TIMEOUT_SLACK_SECONDS
# = +240) and never races the generator's post-timeout diagnostics
# (oneshot_exit_code, MCP/session trace, direct-fallback recovery).
STALE_JOB_GRACE_SECONDS="${STALE_JOB_GRACE_SECONDS:-420}"

# v2.4.0: the worker's timeout must outlive the generator's OWN inner
# timeout (RUN_TIMEOUT_SECONDS, which starts several seconds later after
# preflight). With both set to RUN_TIMEOUT_SECONDS the outer timeout always
# fired first and killed the generator before it could write oneshot_exit_code
# and the MCP trace sections, leaving only the 300-byte header in the run log.
WORKER_TIMEOUT_SLACK_SECONDS="${WORKER_TIMEOUT_SLACK_SECONDS:-240}"

# Hard cap on the pending queue. Bounds memory/disk growth and prevents very
# stale tickers from being analysed long after their rotation slot.
MAX_QUEUE_BACKLOG="${MAX_QUEUE_BACKLOG:-60}"

# Seconds to wait between consecutive worker launches. The generator names
# report files with second resolution, so launching every worker in the same
# second risks two jobs writing the same artifact. 1s is enough to separate
# them while adding at most ~9s to fill 10 slots.
LAUNCH_STAGGER_SECONDS="${LAUNCH_STAGGER_SECONDS:-1}"

# Advisory check: compare this rotator's limit against the Ollama server's
# advertised parallel capacity.
#
# IMPORTANT (VirtualBox / WSL / Docker Desktop): Ollama frequently runs on the
# WINDOWS HOST, not inside this Linux VM. 127.0.0.1 then points at the VM's
# own loopback and the probe always fails, producing a misleading WARN on every
# cron run. Set OLLAMA_HOST to the address that actually serves Ollama - for
# VirtualBox NAT that is the host gateway (10.0.2.2), for bridged networking it
# is the host's LAN IP (e.g. 192.168.1.x), reachable on port 11434.
#
# The probe is advisory only and NEVER blocks scheduling. If the endpoint is
# unreachable or does not advertise the setting, the check stays silent rather
# than guessing, so a wrong OLLAMA_HOST cannot spam the log or stall rotation.
VERIFY_OLLAMA_PARALLEL="${VERIFY_OLLAMA_PARALLEL:-false}"
OLLAMA_HOST="${OLLAMA_HOST:-ollama}"

START_HOUR="${START_HOUR:-15}"
START_MINUTE="${START_MINUTE:-30}"
END_HOUR="${END_HOUR:-21}"
END_MINUTE="${END_MINUTE:-45}"

TICKERS=(
    NVDA TSLA AAPL META AMD PLTR INTC MSFT GOOGL GOOG
    SMCI MU NFLX AMZN MRVL TTD CSCO CRWD PYPL SOFI
    OPEN PATH NOK NU AAL ZBAO ZCMD CHAI AEHL FFAI
)

GENERATOR_ENV=(
    "LOCK_WAIT_SECONDS=0"
    # Derived from the rotator's own limit, not hardcoded, so the generator's
    # defensive slot lock can never be stricter than the rotator's gate.
    "MAX_PARAREL_CRONTASKS_RUN=$MAX_PARAREL_CRONTASKS_RUN"
    "HERMES_MCP_BOOTSTRAP_STRICT=false"
    "DISABLE_TERMINAL_MCP_FOR_RUN=false"
    "HERMES_PERSISTENT_READY_WARMUP=false"
    "TIMEOUT_RETEST_ATTEMPTS=0"
    "RUN_TIMEOUT_SECONDS=$RUN_TIMEOUT_SECONDS"
    "DIRECT_ALPACA_FALLBACK_ON_SKILL_FAILURE=true"
    "DIRECT_ALPACA_ONLY_MODE=false"
)

###############################################################################
# CONFIG VALIDATION
#
# Fail fast and loudly on a bad configuration. A silently clamped or ignored
# limit is far worse than a refused start, because the operator would believe
# the configured parallelism is in effect when it is not.
###############################################################################

validate_config()
{
    local name value par
    local -a numeric_vars=(
        MAX_PARAREL_CRONTASKS_RUN ROTATOR_LOCK_WAIT_SECONDS RUN_TIMEOUT_SECONDS
        MAX_RETRIES RUNNING_ORPHAN_GRACE_SECONDS STALE_JOB_GRACE_SECONDS
        MAX_QUEUE_BACKLOG LAUNCH_STAGGER_SECONDS
    )

    # Validate every tunable as a non-negative integer BEFORE any arithmetic is
    # performed on it. Under `set -u` an (( )) on an unset/empty value aborts
    # the whole script, so nothing may be evaluated until it is known numeric.
    for name in "${numeric_vars[@]}"; do
        value="${!name-}"
        if [[ ! "$value" =~ ^[0-9]+$ ]]; then
            log "ERROR" "Invalid numeric config: $name='${value}'"
            return 1
        fi
    done

    # Copy into locals and use only those from here on, so the error paths
    # can never trip over `set -u` on a global.
    par="$MAX_PARAREL_CRONTASKS_RUN"
    if (( par < 1 )); then
        log "ERROR" "MAX_PARAREL_CRONTASKS_RUN must be >= 1 (got $par)"
        return 1
    fi

    local timeout_value="$RUN_TIMEOUT_SECONDS"
    if (( timeout_value < 60 )); then
        log "ERROR" "RUN_TIMEOUT_SECONDS must be >= 60 (got $timeout_value)"
        return 1
    fi

    # A stagger larger than the timeout would make the fill loop spin without
    # ever making progress, so reject it up front.
    local stagger_value="$LAUNCH_STAGGER_SECONDS"
    if (( stagger_value >= timeout_value )); then
        log "ERROR" "LAUNCH_STAGGER_SECONDS ($stagger_value) must be < RUN_TIMEOUT_SECONDS ($timeout_value)"
        return 1
    fi

    for name in START_HOUR START_MINUTE END_HOUR END_MINUTE; do
        value="${!name-}"
        if [[ ! "$value" =~ ^[0-9]+$ ]]; then
            log "ERROR" "Invalid window config: $name='${value}'"
            return 1
        fi
    done

    local sh="$START_HOUR" sm="$START_MINUTE" eh="$END_HOUR" em="$END_MINUTE"
    if (( sh > 23 || eh > 23 || sm > 59 || em > 59 )); then
        log "ERROR" "Trading window out of range: start=${sh}:${sm} end=${eh}:${em}"
        return 1
    fi

    if (( sh * 60 + sm >= eh * 60 + em )); then
        log "ERROR" "Trading window is empty or inverted: start=${sh}:${sm} end=${eh}:${em}"
        return 1
    fi

    return 0
}

###############################################################################
# OLLAMA PARALLELISM ADVISORY CHECK
#
# This rotator is allowed to launch MAX_PARAREL_CRONTASKS_RUN concurrent
# generators. If the Ollama server can only serve fewer requests at once, the
# extra jobs do not run faster - they queue inside Ollama and eventually hit
# RUN_TIMEOUT_SECONDS while burning a worker slot.
#
# This is ADVISORY ONLY: it never blocks scheduling, because an unreachable or
# misconfigured Ollama endpoint must not stop the rotation.
###############################################################################

check_ollama_parallel_capacity()
{
    # Disabled by default, and requires an explicit OLLAMA_HOST because Ollama
    # usually runs on the Windows host rather than inside this Linux VM, where
    # 127.0.0.1 points at the VM's own loopback.
    [[ "$VERIFY_OLLAMA_PARALLEL" == "true" ]] || return 0
    [[ -n "$OLLAMA_HOST" ]] || {
        log "INFO" "VERIFY_OLLAMA_PARALLEL=true but OLLAMA_HOST is unset; skipping parallel capacity check"
        return 0
    }
    command -v curl >/dev/null 2>&1 || return 0

    local response advertised
    response="$(curl -sS --max-time 5 "http://${OLLAMA_HOST}/api/version" 2>/dev/null || true)"

    if [[ -z "$response" ]]; then
        log "WARN" "Could not reach Ollama at ${OLLAMA_HOST}; skipping parallel capacity check (advisory only)"
        return 0
    fi

    # /api/version does not expose the parallel setting on every build, so this
    # is best-effort. When the value is unavailable we stay silent rather than
    # emit a misleading warning.
    advertised="$(printf '%s' "$response" \
        | sed -n 's/.*"ollama_num_parallel"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
        | head -n 1)"

    if [[ -z "$advertised" ]]; then
        log "INFO" "Ollama reachable at ${OLLAMA_HOST} but did not advertise a parallel limit; assuming it is sufficient for ${MAX_PARAREL_CRONTASKS_RUN}"
        return 0
    fi

    if (( advertised < MAX_PARAREL_CRONTASKS_RUN )); then
        log "WARN" "Ollama advertises ${advertised} parallel slots but rotator may launch ${MAX_PARAREL_CRONTASKS_RUN}; extra jobs will queue inside Ollama. Align OLLAMA_NUM_PARALLEL with MAX_PARAREL_CRONTAS_RUN."
    else
        log "INFO" "Ollama parallel capacity ${advertised} is sufficient for ${MAX_PARAREL_CRONTASKS_RUN} workers"
    fi

    return 0
}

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

    # v2.2.0: bounded backlog. Refuse to consume a new rotation slot while the
    # queue is already saturated. Returning 0 (not an error) because this is a
    # deliberate backpressure decision, not a failure - and critically the
    # rotation index is NOT advanced, so the ticker is retried next invocation
    # instead of being silently dropped.
    local current_backlog
    current_backlog="$(queue_size)"
    if (( current_backlog >= MAX_QUEUE_BACKLOG )); then
        log "WARN" "Backlog saturated: queue=$current_backlog >= MAX_QUEUE_BACKLOG=$MAX_QUEUE_BACKLOG; deferring rotation slot (ticker not consumed)"
        return 0
    fi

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

    # v2.6.0: capture launch context so the generator can write WHICH rotator
    # tick created this run into its run log (job id, attempt, queue state).
    local running_at_launch queue_at_launch
    running_at_launch="$(running_count)"
    queue_at_launch="$(wc -l < "$QUEUE_FILE" 2>/dev/null || echo 0)"

    log "START" "Starting job=$job_id ticker=$ticker attempt=$attempt running=${running_at_launch}/$MAX_PARAREL_CRONTASKS_RUN queue=${queue_at_launch}"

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
        # v2.4.0: worker timeout = inner generator timeout + slack, so the
        # generator's own timeout fires first and it can finish writing its
        # run-log diagnostics before this outer timeout kills it.
        worker_timeout=$(( RUN_TIMEOUT_SECONDS + WORKER_TIMEOUT_SLACK_SECONDS ))
        timeout --signal=TERM --kill-after=30 "$worker_timeout" \
            env "${GENERATOR_ENV[@]}" \
            "ROTATOR_JOB_ID=$job_id" \
            "ROTATOR_ATTEMPT=$attempt" \
            "ROTATOR_TICK_AT=$(date '+%Y-%m-%dT%H:%M:%S%z')" \
            "ROTATOR_RUNNING_AT_LAUNCH=${running_at_launch}/${MAX_PARAREL_CRONTASKS_RUN}" \
            "ROTATOR_QUEUE_AT_LAUNCH=$queue_at_launch" \
            "$SCRIPT" --run-now \
            >> "$job_log" 2>&1
        rc=$?
        printf '%s\n' "$rc" > "$status_file"
        # v2.3.0 fallback-aware recovery (worker side): after a generator
        # timeout, kill any zombie hermes oneshot this job may have left
        # behind. Full RUNNING/queue purge is handled by reap_jobs on the
        # next tick via the 124 status recorded above — the worker must NOT
        # purge itself, it has no lock and cannot see other jobs.
        if [[ "$rc" -eq 124 || "$rc" -eq 143 || "$rc" -eq 137 ]]; then
            printf '%s\n' "[$(date '+%Y-%m-%d %H:%M:%S%z')] [FALLBACK] Generator timed out (rc=$rc) job=$job_id ticker=$ticker" >> "$job_log" 2>&1
            docker exec -e HERMES_ONESHOT_PROMPT="" "$HERMES_CONTAINER" \
                bash -c 'pkill -9 -f "hermes --oneshot" 2>/dev/null || true; sleep 2; pgrep -f "hermes --oneshot" >/dev/null 2>&1 && echo "zombie hermes oneshot still alive" || echo "hermes oneshot cleanup done"' >> "$job_log" 2>&1 || true
        fi
        exit "$rc"
    ) &

    worker_pid=$!
    printf '%s\n' "$worker_pid" > "$pid_file"

    log "START" "Job started: job=$job_id ticker=$ticker pid=$worker_pid timeout=$((RUN_TIMEOUT_SECONDS + WORKER_TIMEOUT_SLACK_SECONDS))s inner_timeout=${RUN_TIMEOUT_SECONDS}s"
    return 0
}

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

purge()
{
    log "PURGE" "Purging all RUNNING slots, queued jobs and recovered state"
    rm -rf "$RUNNING_DIR"/* 2>/dev/null || true
    rm -f "$QUEUE_FILE" 2>/dev/null || true
    rm -rf "$DONE_DIR"/* 2>/dev/null || true
    rm -rf "$FAILED_DIR"/* 2>/dev/null || true
    : > "$QUEUE_FILE" 2>/dev/null || true
    log "PURGE" "Purge done: running=0 queue=$(queue_size) failed=0"
}

clear_running_slots()
{
    local job_dir job_id pid
    log "CLEAR" "Clearing RUNNING slots after watchdog/grace recovery"
    for job_dir in "$RUNNING_DIR"/*; do
        [[ -d "$job_dir" ]] || continue
        job_id="$(basename "$job_dir")"
        pid_file="$job_dir/pid"
        if [[ -f "$pid_file" ]]; then
            pid="$(tr -d '[:space:]' < "$pid_file" 2>/dev/null || true)"
            if [[ "$pid" =~ ^[0-9]+$ ]]; then
                kill -9 "$pid" 2>/dev/null || true
                sleep 1
                kill -9 "$pid" 2>/dev/null || true
            fi
        fi
        rm -rf "$job_dir"
    done
    log "CLEAR" "Cleared RUNNING slots: running=$(running_count)"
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
# REAP COMPLETED / ORPHANED / STALE JOBS
#
# v2.2.0 fixes two ways a worker slot could be lost forever:
#
#   ORPHANED RUNNING DIR
#   start_job() creates the RUNNING dir and only afterwards writes meta and
#   pid. A crash in that window left a dir that reap_jobs skipped (no meta)
#   and that start_queued_jobs treated as "already running" - so the queue
#   record was deleted while the orphaned dir kept occupying a slot. Reap now
#   reclaims such a dir after RUNNING_ORPHAN_GRACE_SECONDS.
#
#   STALE JOB (RECYCLED PID)
#   Liveness was decided purely by `kill -0`. After a reboot PIDs are reused,
#   so an unrelated live process could keep a dead job pinned in RUNNING
#   forever. Every job now also has a wall-clock deadline derived from
#   STARTED_EPOCH + RUN_TIMEOUT_SECONDS + STALE_JOB_GRACE_SECONDS.
###############################################################################

# Derive ticker/attempt from a job id when the meta file is unusable.
# Rotation job ids look like:  20260930_153000_1234_NVDA
# Retry job ids look like:     20260930_153000_1234_NVDA.retry1
derive_ticker_from_job_id()
{
    local job_id="$1" base
    base="${job_id%%.retry*}"
    printf '%s' "${base##*_}"
}

derive_attempt_from_job_id()
{
    local job_id="$1"
    if [[ "$job_id" == *.retry* ]]; then
        printf '%s' "${job_id##*.retry}"
    else
        printf '0'
    fi
}

reap_jobs()
{
    local job_dir job_id meta_file status_file pid_file rc pid now
    local meta_job_id meta_ticker meta_scheduled_epoch meta_attempt meta_started_epoch
    local dir_age deadline

    now="$(date +%s)"

    for job_dir in "$RUNNING_DIR"/*; do
        [[ -d "$job_dir" ]] || continue
        job_id="$(basename "$job_dir")"
        meta_file="$job_dir/meta"
        status_file="$job_dir/status"
        pid_file="$job_dir/pid"

        # ------------------------------------------------------------------
        # Case 1: ORPHANED - no usable meta file.
        # ------------------------------------------------------------------
        if [[ ! -f "$meta_file" ]]; then
            dir_age=$(( now - $(stat -c %Y "$job_dir" 2>/dev/null || printf '%s' "$now") ))

            if (( dir_age < RUNNING_ORPHAN_GRACE_SECONDS )); then
                # Possibly a job that is mid-launch right now. Leave it alone.
                continue
            fi

            meta_ticker="$(derive_ticker_from_job_id "$job_id")"
            meta_attempt="$(derive_attempt_from_job_id "$job_id")"

            log "WARN" "Reclaiming orphaned RUNNING dir with no meta file: job=$job_id age=${dir_age}s (slot was leaked)"

            # Write a synthetic meta so the normal failure path can record and
            # retry it consistently. The job is treated as a lost attempt.
            cat > "$meta_file" <<META
JOB_ID=$job_id
TICKER=$meta_ticker
SCHEDULED_EPOCH=$now
ATTEMPT=$meta_attempt
STARTED_EPOCH=$now
STARTED_AT=$(date '+%Y-%m-%d %H:%M:%S%z')
META

            retry_failed_job "$job_id" "$meta_ticker" "$now" "$meta_attempt" 125
            continue
        fi

        # shellcheck disable=SC1090
        source "$meta_file"

        # Guard against a truncated/partial meta file: the sourced variables
        # must all be present before we act on them.
        if [[ -z "${JOB_ID:-}" || -z "${TICKER:-}" || -z "${ATTEMPT:-}" ]]; then
            dir_age=$(( now - $(stat -c %Y "$job_dir" 2>/dev/null || printf '%s' "$now") ))

            if (( dir_age >= RUNNING_ORPHAN_GRACE_SECONDS )); then
                log "WARN" "Reclaiming RUNNING dir with incomplete meta: job=$job_id age=${dir_age}s"
                meta_ticker="$(derive_ticker_from_job_id "$job_id")"
                meta_attempt="$(derive_attempt_from_job_id "$job_id")"
                retry_failed_job "$job_id" "$meta_ticker" "$now" "$meta_attempt" 125
            fi
            continue
        fi

        meta_job_id="$JOB_ID"
        meta_ticker="$TICKER"
        meta_scheduled_epoch="${SCHEDULED_EPOCH:-$now}"
        meta_attempt="$ATTEMPT"
        meta_started_epoch="${STARTED_EPOCH:-0}"

        # ------------------------------------------------------------------
        # Case 2: worker finished and recorded an exit code.
        # ------------------------------------------------------------------
        if [[ -s "$status_file" ]]; then
            rc="$(tr -d '[:space:]' < "$status_file")"
            if [[ "$rc" =~ ^[0-9]+$ ]]; then
                if (( rc == 0 )); then
                    finish_success "$meta_job_id" "$meta_ticker" "$meta_attempt" "$rc"
                else
                    retry_failed_job "$meta_job_id" "$meta_ticker" "$meta_scheduled_epoch" "$meta_attempt" "$rc"
                fi
            else
                log "WARN" "Unparseable status for job=$meta_job_id value='$rc'; leaving for next reap"
            fi
            continue
        fi

        # ------------------------------------------------------------------
        # Case 3: wall-clock deadline exceeded (protects against recycled
        # PIDs keeping a dead job alive forever after a reboot).
        # ------------------------------------------------------------------
        if [[ "$meta_started_epoch" =~ ^[0-9]+$ ]] && (( meta_started_epoch > 0 )); then
            deadline=$(( meta_started_epoch + RUN_TIMEOUT_SECONDS + STALE_JOB_GRACE_SECONDS ))

            if (( now >= deadline )); then
                log "WARN" "Job exceeded wall-clock deadline: job=$meta_job_id ticker=$meta_ticker started=$meta_started_epoch deadline=$deadline (stale or PID recycled)"
                printf '124\n' > "$status_file"
                retry_failed_job "$meta_job_id" "$meta_ticker" "$meta_scheduled_epoch" "$meta_attempt" 124
                continue
            fi
        fi

        # ------------------------------------------------------------------
        # Case 4: still running, but the tracked PID is gone.
        # ------------------------------------------------------------------
        if [[ -f "$pid_file" ]]; then
            pid="$(tr -d '[:space:]' < "$pid_file")"
            if [[ "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null; then
                log "WARN" "Tracked process disappeared without status: job=$meta_job_id ticker=$meta_ticker pid=$pid"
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
    local launched=0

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

        launched=$(( launched + 1 ))

        # v2.2.0: stagger consecutive launches. The generator names report
        # artifacts with second resolution, so launching several workers within
        # the same second makes them target the same report path. This only
        # delays the fill loop; it never changes ordering or capacity.
        if (( LAUNCH_STAGGER_SECONDS > 0 && launched < MAX_PARAREL_CRONTASKS_RUN )); then
            sleep "$LAUNCH_STAGGER_SECONDS"
        fi
    done

    (( launched > 0 )) && log "INFO" "Launched $launched job(s) this pass; running=$(running_count)/$MAX_PARAREL_CRONTASKS_RUN"

    return 0
}

###############################################################################
# STATUS
###############################################################################

write_status_summary()
{
    local queue running now window index next_ticker minutes backlog_pct
    queue="$(queue_size)"
    running="$(running_count)"
    now="$(date '+%Y-%m-%d %H:%M:%S%z')"
    index="$(read_rotation_index)"
    next_ticker="${TICKERS[$index]}"
    minutes="$(current_minutes)"

    if (( minutes >= START_TOTAL_MINUTES && minutes < END_TOTAL_MINUTES )); then
        window="OPEN"
    else
        window="CLOSED"
    fi

    backlog_pct=0
    if (( MAX_QUEUE_BACKLOG > 0 )); then
        backlog_pct=$(( queue * 100 / MAX_QUEUE_BACKLOG ))
    fi

    log "STATUS" "window=$window queue=$queue/${MAX_QUEUE_BACKLOG}(${backlog_pct}%) running=$running/$MAX_PARAREL_CRONTASKS_RUN next_index=$index next_ticker=$next_ticker stagger=${LAUNCH_STAGGER_SECONDS}s timeout=${RUN_TIMEOUT_SECONDS}s time=$now"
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
# VALIDATION
#
# Config validation runs BEFORE the global flock is taken, because the flock
# itself consumes ROTATOR_LOCK_WAIT_SECONDS as its -w timeout. Validating
# afterwards would mean a malformed value reached flock first and surfaced as
# a confusing lock-timeout (exit 75) instead of a clear config error.
###############################################################################

if (( ${#TICKERS[@]} != 30 )); then
    log "ERROR" "Hard validation failed: expected 30 tickers, found ${#TICKERS[@]}"
    exit 2
fi

if [[ ! -x "$SCRIPT" ]]; then
    log "ERROR" "Generator script missing or not executable: $SCRIPT"
    exit 1
fi

# v2.2.0: validate the tunables (including the parallelism limit) BEFORE any
# state mutation, so a bad value can never be silently ignored.
if ! validate_config; then
    log "ERROR" "Configuration validation failed; refusing to run"
    exit 4
fi

###############################################################################
# GLOBAL LOCK
###############################################################################

exec 9>"$LOCK_FILE"

if ! flock -w "$ROTATOR_LOCK_WAIT_SECONDS" 9; then
    log "LOCK" "Could not acquire rotator lock within ${ROTATOR_LOCK_WAIT_SECONDS}s; exiting"
    exit 75
fi

log "CONFIG" "max_parallel=$MAX_PARAREL_CRONTASKS_RUN max_queue_backlog=$MAX_QUEUE_BACKLOG run_timeout=${RUN_TIMEOUT_SECONDS}s max_retries=$MAX_RETRIES stagger=${LAUNCH_STAGGER_SECONDS}s window=${START_HOUR}:${START_MINUTE}-${END_HOUR}:${END_MINUTE}"

# v2.2.0: advisory only. Never blocks scheduling.
check_ollama_parallel_capacity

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
