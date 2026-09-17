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
## After every restart, waits 3 seconds and checks all services again.
##

set -u

WORKSPACE_DIR="/home/me/git-repo/honey-barrel-finale/workspace"
CHECK_INTERVAL=3
RESTART_SLEEP=3

SERVICES=(
    "alpaca-mcp"
    "hermes"
    "investment-analyst-api"
    "mcp-toolbox"
    "stdio-terminal"
    "workspace"
    "workspace-mcp"
)

LOG_TAG="docker-watchdog"

cd "$WORKSPACE_DIR" || {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: Failed to change directory to $WORKSPACE_DIR"
    exit 1
}

log() {
    local message="$1"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $message"
}

cleanup() {
    log "Received termination signal. Docker watchdog stopping."
    exit 0
}

trap cleanup SIGTERM SIGINT SIGHUP

docker_status() {
    local service container_id status health

    for service in "${SERVICES[@]}"; do
        container_id="$(docker compose ps -q "$service" 2>/dev/null || true)"

        if [[ -z "$container_id" ]]; then
            log "[$service] NOT RUNNING / NO CONTAINER -> restart required"
            restart_service "$service"
            continue
        fi

        status="$(docker inspect \
            --format '{{.State.Status}}' \
            "$container_id" 2>/dev/null || echo "unknown")"

        health="$(docker inspect \
            --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' \
            "$container_id" 2>/dev/null || echo "unknown")"

        log "[$service] status=$status health=$health"

        # A service is considered OK only when the container is running
        # AND its Docker health status is explicitly "healthy".
        if [[ "$status" != "running" || "$health" != "healthy" ]]; then
            log "[$service] UNHEALTHY -> immediate restart"
            restart_service "$service"
        fi
    done
}

restart_service() {
    local service="$1"

    log "[$service] Restarting..."

    if ! docker compose down "$service"; then
        log "[$service] WARNING: docker compose down failed"
    fi

    if ! docker compose up -d --no-deps --force-recreate "$service"; then
        log "[$service] ERROR: docker compose up failed"
        return 1
    fi

    log "[$service] Restart command completed. Waiting ${RESTART_SLEEP}s..."
    sleep "$RESTART_SLEEP"

    return 0
}

log "============================================================"
log "Docker watchdog started"
log "Workspace: $WORKSPACE_DIR"
log "Services: ${SERVICES[*]}"
log "Check interval: ${CHECK_INTERVAL}s"
log "============================================================"

# Initial status check immediately after daemon startup.
docker_status

# Continuous watchdog loop.
while true; do
    sleep "$CHECK_INTERVAL"
    docker_status
done
