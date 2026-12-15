#!/usr/bin/env bash
#
# =============================================================================
# CLEAR ROTATOR QUEUE  (v1.0.0)
# =============================================================================
# (c) 2026 Honey Barrel Labs
#
# PURPOSE
# -------
# Safely wipe the WATCHLIST ROTATOR scheduler state so the 30-ticker rotation
# starts from scratch on the next run — regardless of the wall-clock time.
#
# This is the "start from zero" companion to
#   scripts/watchlist_rotator_30tickers.sh
#
# WHAT IT CLEARS (all under the rotator STATE_DIR)
# -------------------------------------------------
#   queue.tsv         -> truncated to 0 lines (empty FIFO backlog)
#   rotation_index    -> reset to 0 (rotation restarts at the first ticker: NVDA)
#   rotation_pending  -> removed (no half-finished rotation transaction)
#   running/          -> emptied (stale worker/job dirs reclaimed)
#   done/             -> emptied (history purged — see BACKUP below)
#   failed/           -> emptied (history purged — see BACKUP below)
#
# WHAT IT KEEPS
# -------------
#   watchlist_rotator.log  -> left untouched (event log, not queue state; does
#                             NOT affect a from-scratch restart). Use
#                             --also-rotate-log to also archive+reset it.
#
# SAFETY
# ------
# * Takes the SAME flock as the rotator (rotator.lock on FD 9), so it can NEVER
#   race a live rotator. If the rotator holds the lock, this script waits up to
#   LOCK_WAIT and, on timeout, ABORTS without touching anything.
# * Timestamped tar.gz backup of everything it wipes (disable: --no-backup).
# * --dry-run previews the exact changes and exits without mutating.
#
# USAGE
# -----
#   scripts/clear_rotator_queue.sh                 # clear + backup (default)
#   scripts/clear_rotator_queue.sh --dry-run       # preview only, no changes
#   scripts/clear_rotator_queue.sh --no-backup     # clear without a backup
#   scripts/clear_rotator_queue.sh --also-rotate-log
#   LOCK_WAIT=120 scripts/clear_rotator_queue.sh   # custom flock wait (seconds)
#
#   WORKSPACE / STATE_DIR may be overridden via the environment.
# =============================================================================

set -euo pipefail

# ---------------------------- configuration ---------------------------------
WORKSPACE="${WORKSPACE:-/home/me/honey-barrel/honey-barrel-dev-auth}"
STATE_DIR="${STATE_DIR:-$WORKSPACE/reports/.cron_state/watchlist_rotator_30tickers}"

QUEUE_FILE="$STATE_DIR/queue.tsv"
LOCK_FILE="$STATE_DIR/rotator.lock"
MAIN_LOG="$STATE_DIR/watchlist_rotator.log"
ROTATION_INDEX_FILE="$STATE_DIR/rotation_index"
ROTATION_PENDING_FILE="$STATE_DIR/rotation_pending"

RUNNING_DIR="$STATE_DIR/running"
DONE_DIR="$STATE_DIR/done"
FAILED_DIR="$STATE_DIR/failed"

# How long to wait for the rotator's flock before giving up (seconds).
LOCK_WAIT="${LOCK_WAIT:-60}"

DRY_RUN=0
DO_BACKUP=1
ALSO_ROTATE_LOG=0

# ---------------------------- helpers ---------------------------------------
log()  { printf '[%s] %s\n' "$(date -Iseconds)" "$*"; }
fail() { printf '[%s] ERROR: %s\n' "$(date -Iseconds)" "$*" >&2; exit 1; }

count_lines() {
    local f="$1"
    if [[ -f "$f" ]]; then wc -l < "$f" | tr -d ' '; else echo 0; fi
}
count_dirs() {
    local d="$1"
    if [[ -d "$d" ]]; then find "$d" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' '; else echo 0; fi
}

# ---------------------------- arg parsing -----------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)          DRY_RUN=1 ;;
        --no-backup)        DO_BACKUP=0 ;;
        --also-rotate-log)  ALSO_ROTATE_LOG=1 ;;
        -h|--help)          sed -n '2,52p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)                  fail "unknown argument: $1 (use --help)" ;;
    esac
    shift
done

# ---------------------------- preflight -------------------------------------
[[ -d "$STATE_DIR" ]] || fail "rotator STATE_DIR not found: $STATE_DIR"
mkdir -p "$STATE_DIR" 2>/dev/null || true

log "Rotator queue clear: WORKSPACE=$WORKSPACE"
log "STATE_DIR=$STATE_DIR"
log "mode: $( [[ $DRY_RUN -eq 1 ]] && echo 'DRY-RUN (no changes)' || echo 'APPLY' )  backup: $( [[ $DO_BACKUP -eq 1 ]] && echo on || echo off )"

cur_queue="$(count_lines "$QUEUE_FILE")"
cur_index="$( [[ -f "$ROTATION_INDEX_FILE" ]] && tr -d '[:space:]' < "$ROTATION_INDEX_FILE" || echo '(none)' )"
cur_pending="$( [[ -s "$ROTATION_PENDING_FILE" ]] && echo yes || echo no )"
cur_running="$(count_dirs "$RUNNING_DIR")"
cur_done="$(count_dirs "$DONE_DIR")"
cur_failed="$(count_dirs "$FAILED_DIR")"

log "current: queue.tsv=${cur_queue} lines, rotation_index=${cur_index}, rotation_pending=${cur_pending}, running=${cur_running}, done=${cur_done}, failed=${cur_failed}"

if [[ "$cur_queue" == "0" && "$cur_running" == "0" && "$cur_done" == "0" && "$cur_failed" == "0" && "$cur_pending" == "no" ]]; then
    log "queue is already empty/at zero — nothing to clear."
fi

# ---------------------------- dry-run preview -------------------------------
if [[ $DRY_RUN -eq 1 ]]; then
    log "--- would perform ---"
    log "  backup: $( [[ $DO_BACKUP -eq 1 ]] && echo 'tar.gz of queue.tsv, rotation_index, rotation_pending, running/, done/, failed/' || echo 'none (--no-backup)' )"
    log "  : > $QUEUE_FILE            (truncate to 0 lines)"
    log "  echo 0 > $ROTATION_INDEX_FILE"
    log "  rm -f $ROTATION_PENDING_FILE"
    log "  rm -rf $RUNNING_DIR/*  $DONE_DIR/*  $FAILED_DIR/*"
    [[ $ALSO_ROTATE_LOG -eq 1 ]] && log "  rotate log: mv $MAIN_LOG ${MAIN_LOG}.<ts> && : > $MAIN_LOG"
    log "DRY-RUN complete — no changes made."
    exit 0
fi

# ---------------------------- take the lock ---------------------------------
# Identical lock as the rotator: same file, FD 9. On timeout we abort — we never
# clear a queue the rotator might be actively mutating.
exec 9>"$LOCK_FILE"
log "waiting up to ${LOCK_WAIT}s for the rotator flock..."
if ! flock -w "$LOCK_WAIT" 9; then
    fail "could not acquire rotator lock within ${LOCK_WAIT}s — a rotator run may be active. Aborting without changes; retry later or raise LOCK_WAIT."
fi
log "rotator flock acquired (rotator is not running)."

# ---------------------------- backup ----------------------------------------
if [[ $DO_BACKUP -eq 1 ]]; then
    ts="$(date +%Y%m%d_%H%M%S)"
    backup_tar="$STATE_DIR/queue_clear_backup_${ts}.tar.gz"
    log "creating backup: $backup_tar"
    to_backup=()
    [[ -f "$QUEUE_FILE" ]]            && to_backup+=("queue.tsv")
    [[ -f "$ROTATION_INDEX_FILE" ]]   && to_backup+=("rotation_index")
    [[ -f "$ROTATION_PENDING_FILE" ]] && to_backup+=("rotation_pending")
    [[ -d "$RUNNING_DIR" && -n "$(ls -A "$RUNNING_DIR" 2>/dev/null)" ]] && to_backup+=("running")
    [[ -d "$DONE_DIR"    && -n "$(ls -A "$DONE_DIR"    2>/dev/null)" ]] && to_backup+=("done")
    [[ -d "$FAILED_DIR"  && -n "$(ls -A "$FAILED_DIR"  2>/dev/null)" ]] && to_backup+=("failed")
    if [[ ${#to_backup[@]} -gt 0 ]]; then
        tar -czf "$backup_tar" -C "$STATE_DIR" "${to_backup[@]}"
        log "backup written ($(stat -c '%s' "$backup_tar") bytes): ${to_backup[*]}"
    else
        log "nothing to back up (all state already empty)."
    fi
fi

# ---------------------------- clear -----------------------------------------
log "clearing queue/rotation state..."

# Truncate queue in place (atomic-safe).
: > "$QUEUE_FILE"

# Reset rotation pointer to the first ticker.
printf '0\n' > "$ROTATION_INDEX_FILE"

# Drop any half-finished rotation transaction.
rm -f "$ROTATION_PENDING_FILE"

# Empty job-state directories (keep the dirs themselves).
rm -rf "$RUNNING_DIR"/* "$DONE_DIR"/* "$FAILED_DIR"/* 2>/dev/null || true

# Optional: rotate the event log too.
if [[ $ALSO_ROTATE_LOG -eq 1 && -f "$MAIN_LOG" ]]; then
    ts="$(date +%Y%m%d_%H%M%S)"
    mv "$MAIN_LOG" "${MAIN_LOG}.${ts}"
    : > "$MAIN_LOG"
    log "log rotated -> ${MAIN_LOG}.${ts}"
fi

# ---------------------------- verify ----------------------------------------
new_queue="$(count_lines "$QUEUE_FILE")"
new_index="$(tr -d '[:space:]' < "$ROTATION_INDEX_FILE")"
new_pending="$( [[ -s "$ROTATION_PENDING_FILE" ]] && echo yes || echo no )"
new_running="$(count_dirs "$RUNNING_DIR")"
new_done="$(count_dirs "$DONE_DIR")"
new_failed="$(count_dirs "$FAILED_DIR")"

log "DONE. new: queue.tsv=${new_queue} lines, rotation_index=${new_index}, rotation_pending=${new_pending}, running=${new_running}, done=${new_done}, failed=${new_failed}"
log "Next rotator run will restart rotation from the first ticker (NVDA)."
