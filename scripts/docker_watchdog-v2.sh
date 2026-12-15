#!/bin/bash
##
## (c) 2026 Honey Barrel Labs
##
## Docker Compose watchdog daemon for the Honey Barrel project.
##
## Monitors the 7 required services continuously.
## If a service is not "healthy", it is immediately recreated with:
##
##   docker compose down SERVICE
##   docker compose up -d --no-deps --force-recreate SERVICE
##
## Enhancement
## -----------
## 1. Blokada równoległego uruchomienia watchdogów:
##    - uzywany jest flock wraz z /run/lock/docker-watchdog.lock
##    - Jeśli przez przypadek uruchomisz drugą instancję, zakończy się ona bez wykonywania żadnych restartów.
##
## 2. Restart-loop protection
##    - Dla każdego SERVICE defaultowo:
##      • maksymalnie 3 automatyczne restarty 
##      • w ciągu 300 sekund 
##      • po przekroczeniu limitu watchdog wykrywa: RESTART-LOOP DETECTED
##      • blokuje automatyczne restarty tego konkretnego kontenera na 600 sekund
##
## 3. Log do /var/log/docker-watchdog.log
##    - jednoczesnie logi trafiaja do journalctl
##

set -u
set -o pipefail

WORKSPACE_DIR="/home/me/honey-barrel/honey-barrel-dev-auth"
CHECK_INTERVAL=15
RESTART_SLEEP=15
DOCKER_TIMEOUT=120

# Anti-flapping: at most 3 automatic restarts for a service in 5 minutes.
MAX_RESTARTS=3
RESTART_WINDOW=300
# After hitting the limit, suppress automatic restarts for 10 minutes.
COOLDOWN_SECONDS=600

LOG_FILE="/var/log/docker-watchdog.log"
LOCK_FILE="/run/lock/docker-watchdog.lock"

SERVICES=(
    "alpaca-mcp"
    "hermes"
    "investment-analyst-api"
    "mcp-toolbox"
    "stdio-terminal"
    "workspace"
    "workspace-mcp"
)

declare -A RESTART_TIMES
declare -A COOLDOWN_UNTIL

mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
touch "$LOG_FILE" 2>/dev/null || {
    echo "ERROR: Cannot write to $LOG_FILE"
    exit 1
}

# Prevent two watchdog processes from running simultaneously.
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "Another docker-watchdog instance is already running."
    exit 1
fi

cd "$WORKSPACE_DIR" || exit 1

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

cleanup() {
    log "Received termination signal. Docker watchdog stopping."
    exit 0
}
trap cleanup SIGTERM SIGINT SIGHUP

run_timeout() {
    timeout --signal=TERM --kill-after=10s "$DOCKER_TIMEOUT" "$@"
}

restart_service() {
    local service="$1"
    local now cutoff count timestamp new_times=""

    now="$(date +%s)"
    cutoff=$((now - RESTART_WINDOW))

    if [[ "${COOLDOWN_UNTIL[$service]:-0}" -gt "$now" ]]; then
        log "[$service] restart-loop cooldown active; restart skipped."
        return 2
    fi

    count=0
    for timestamp in ${RESTART_TIMES[$service]:-}; do
        if (( timestamp >= cutoff )); then
            new_times+=" $timestamp"
            ((count++))
        fi
    done

    if (( count >= MAX_RESTARTS )); then
        COOLDOWN_UNTIL[$service]=$((now + COOLDOWN_SECONDS))
        RESTART_TIMES[$service]="$new_times"
        log "[$service] RESTART-LOOP DETECTED: $count restarts in ${RESTART_WINDOW}s."
        log "[$service] Automatic restart disabled for ${COOLDOWN_SECONDS}s."
        return 3
    fi

    # Record before executing so failed/repeating restarts count too.
    RESTART_TIMES[$service]="$new_times $now"

    log "[$service] Restarting..."
    if ! run_timeout docker compose down "$service"; then
        log "[$service] ERROR: docker compose down failed or timed out."
        return 1
    fi

    if ! run_timeout docker compose up -d --no-deps --force-recreate "$service"; then
        log "[$service] ERROR: docker compose up failed or timed out."
        return 1
    fi

    log "[$service] Restart completed. Waiting ${RESTART_SLEEP}s..."
    sleep "$RESTART_SLEEP"

    # v2.3.0: after a hermes restart, kill zombie hermes --oneshot processes.
    # The watchdog recreates the hermes service, but processes spawned with
    # `docker exec ... sh -lc 'hermes --oneshot ...'` survive the container
    # restart, leaking 10+ worker slots. This cleanup runs only after the
    # hermes service is restarted (not for other services).
    if [[ "$service" == "hermes" ]]; then
        cleanup_zombie_hermes_oneshot
    fi
}

# v2.3.0: kill zombie hermes --oneshot processes inside the hermes container.
# The watchdog recreates the hermes service but processes spawned with
# `docker exec ... sh -lc 'hermes --oneshot ...'` survive the container
# restart, leaking 10+ worker slots. This cleanup runs after every hermes
# restart so no zombie process keeps a slot occupied.
cleanup_zombie_hermes_oneshot()
{
    local container_id hermes_pids zombie_pids
    container_id="$(docker inspect --format '{{.Id}}' hermes 2>/dev/null || true)"

    if [[ -z "$container_id" ]]; then
        log "WARN" "cleanup_zombie_hermes_oneshot: hermes container not found, skipping"
        return 0
    fi

    # Kill every process inside the hermes container that matches
    # 'hermes --oneshot'. These are worker processes whose exit code was
    # 124 (timeout) and whose status was never recorded by the rotator:
    # the rotator only records status when it reaps the RUNNING dir, but
    # the zombie 'sh -lc hermes --oneshot' process outlives the container.
    hermes_pids="$(docker exec hermes ps -eo pid,args 2>/dev/null | grep '[h]ermes --oneshot' | awk '{print $1}' || true)"
    if [[ -n "$hermes_pids" ]]; then
        log "CLEAN" "cleanup_zombie_hermes_oneshot: killing hermes oneshot pid(s): $hermes_pids"
        docker exec hermes bash -c "kill -9 $hermes_pids 2>/dev/null || true" 2>/dev/null || true
        sleep 2
        # Verify and force-kill any that still survived
        hermes_pids="$(docker exec hermes ps -eo pid,args 2>/dev/null | grep '[h]ermes --oneshot' | awk '{print $1}' || true)"
        if [[ -n "$hermes_pids" ]]; then
            log "WARN" "cleanup_zombie_hermes_oneshot: forced kill of surviving pid(s): $hermes_pids"
            docker exec hermes bash -c "kill -9 $hermes_pids 2>/dev/null || true" 2>/dev/null || true
        fi
    fi

    # Fallback: purge the hermes container's /tmp and /var/run to break any
    # lingering sh -lc wrappers that still reference the old pid namespace.
    docker exec hermes bash -c 'pkill -9 -f "hermes --oneshot" 2>/dev/null || true; sleep 1; true' 2>/dev/null || true

    log "CLEAN" "cleanup_zombie_hermes_oneshot: done"
}

docker_status() {
    local service container_id status health

    log "----- Docker status check -----"

    for service in "${SERVICES[@]}"; do
        container_id="$(run_timeout docker compose ps -q "$service" 2>/dev/null || true)"

        if [[ -z "$container_id" ]]; then
            log "[$service] status=missing health=unknown -> restart required"
            restart_service "$service"
            continue
        fi

        status="$(run_timeout docker inspect --format '{{.State.Status}}' "$container_id" 2>/dev/null || echo unknown)"
        health="$(run_timeout docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' "$container_id" 2>/dev/null || echo unknown)"

        log "[$service] status=$status health=$health"

        # Only running + explicitly healthy is accepted.
        if [[ "$status" != "running" || "$health" != "healthy" ]]; then
            log "[$service] NOT HEALTHY -> restart required"
            restart_service "$service"
        fi
    done

    log "----- Docker status check complete -----"
}

log "============================================================"
log "Honey Barrel Docker watchdog started"
log "Workspace: $WORKSPACE_DIR"
log "Services: ${SERVICES[*]}"
log "Check interval: ${CHECK_INTERVAL}s"
log "Restart protection: ${MAX_RESTARTS} restarts / ${RESTART_WINDOW}s"
log "Cooldown: ${COOLDOWN_SECONDS}s"
log "Docker timeout: ${DOCKER_TIMEOUT}s"
log "Log file: $LOG_FILE"
log "============================================================"

# Initial check immediately after daemon startup.
docker_status

while true; do
    sleep "$CHECK_INTERVAL"
    docker_status
done

