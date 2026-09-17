#!/bin/bash
##
## (c) 2026 Honey Barrel Labs
##
## Installs (or refreshes) the Honey Barrel docker compose watchdog as a
## systemd service that starts together with the system
## (WantedBy=multi-user.target).
##
## Usage:
##   sudo ./scripts/install-docker-watchdog.sh              # install / refresh + enable at boot
##   ./scripts/install-docker-watchdog.sh --check           # report only, no changes
##   sudo ./scripts/install-docker-watchdog.sh --uninstall  # stop + disable + remove
##
## What it does (idempotent):
##   1. copies scripts/docker_watchdog-v2.sh to /usr/local/bin (the ExecStart target)
##   2. copies scripts/docker-watchdog.service to /etc/systemd/system
##   3. installs /etc/tmpfiles.d/docker-watchdog.conf so that
##      /var/log/docker-watchdog.log and /run/lock/docker-watchdog.lock stay
##      writable by the service user after every boot
##   4. systemctl daemon-reload && systemctl enable --now docker-watchdog.service
##
## The script never edits the unit inline: it validates that ExecStart matches
## the file it installs, so a renamed script cannot silently break the service.
##

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/.." && pwd)"

SERVICE_NAME="docker-watchdog.service"
UNIT_SOURCE="${REPO_ROOT}/scripts/docker-watchdog.service"
SCRIPT_SOURCE="${REPO_ROOT}/scripts/docker_watchdog-v2.sh"
UNIT_TARGET="/etc/systemd/system/${SERVICE_NAME}"
SCRIPT_TARGET="/usr/local/bin/docker_watchdog-v2.sh"
TMPFILES_TARGET="/etc/tmpfiles.d/docker-watchdog.conf"
WATCHDOG_LOG="/var/log/docker-watchdog.log"
WATCHDOG_LOCK="/run/lock/docker-watchdog.lock"

# Keep the transcript in /var/log when running as root, otherwise fall back to
# /tmp so that the read-only '--check' mode can be executed by a normal user.
INSTALL_LOG="/var/log/honey-barrel-install-docker-watchdog.log"
if [ ! -w "$(dirname "$INSTALL_LOG")" ]; then
    INSTALL_LOG="${TMPDIR:-/tmp}/honey-barrel-install-docker-watchdog.log"
fi

MODE="install"

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$INSTALL_LOG"
}

die() {
    printf '[%s] ERROR: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
    exit 1
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        die "must run as root (use: sudo $0 $*)"
    fi
}

unit_field() {
    local field="$1"
    awk -F= -v key="$field" '$1 == key { sub("^[^=]*=", ""); print; exit }' "$UNIT_SOURCE"
}

load_unit_metadata() {
    [ -f "$UNIT_SOURCE" ] || die "unit file not found: ${UNIT_SOURCE}"
    [ -f "$SCRIPT_SOURCE" ] || die "watchdog script not found: ${SCRIPT_SOURCE}"

    EXEC_START="$(unit_field ExecStart)"
    [ -n "$EXEC_START" ] || die "ExecStart is missing in ${UNIT_SOURCE}"
    [ "$EXEC_START" = "$SCRIPT_TARGET" ] || die \
        "ExecStart '${EXEC_START}' does not match the installed script '${SCRIPT_TARGET}'"

    WORK_DIR="$(unit_field WorkingDirectory)"
    [ -n "$WORK_DIR" ] || die "WorkingDirectory is missing in ${UNIT_SOURCE}"
    [ -d "$WORK_DIR" ] || die "WorkingDirectory '${WORK_DIR}' does not exist"

    SERVICE_USER="$(unit_field User)"
    SERVICE_USER="${SERVICE_USER:-root}"
    SERVICE_GROUP="$(unit_field Group)"
    SERVICE_GROUP="${SERVICE_GROUP:-$SERVICE_USER}"
}

show_help() {
    echo "Usage: $(basename "$0") [--check|--uninstall|--help]"
    echo ""
    echo "  (no option)   install / refresh the service and enable it at boot (needs root)"
    echo "  --check       report the current installation state only (no changes)"
    echo "  --uninstall   stop, disable and remove the service (needs root)"
    echo "  --help        show this help"
}

mode_check() {
    load_unit_metadata
    log "mode: check (no changes will be made)"
    log "repository root : ${REPO_ROOT}"
    log "service user    : ${SERVICE_USER}:${SERVICE_GROUP}"
    log "ExecStart       : ${EXEC_START}"
    log "WorkingDirectory: ${WORK_DIR}"

    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        log "unit state      : $(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || echo 'not-installed')"
        log "service state   : $(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo 'inactive')"
    else
        log "WARNING: systemd is not running - the service cannot be enabled here"
    fi

    if [ -x "$SCRIPT_TARGET" ]; then
        if cmp -s "$SCRIPT_SOURCE" "$SCRIPT_TARGET"; then
            log "installed script: ${SCRIPT_TARGET} (up to date with the repository)"
        else
            log "installed script: ${SCRIPT_TARGET} (DIFFERS - run without --check to refresh)"
        fi
    else
        log "installed script: ${SCRIPT_TARGET} (missing or not executable)"
    fi

    if [ -w "$WATCHDOG_LOG" ]; then
        log "watchdog log    : ${WATCHDOG_LOG} (writable by $(id -un))"
    elif [ -e "$WATCHDOG_LOG" ]; then
        log "watchdog log    : ${WATCHDOG_LOG} (NOT writable by $(id -un) - run without --check)"
    else
        log "watchdog log    : ${WATCHDOG_LOG} (missing - recreated via ${TMPFILES_TARGET})"
    fi

    if [ -e "$TMPFILES_TARGET" ]; then
        log "tmpfiles rule   : ${TMPFILES_TARGET} (present)"
    else
        log "tmpfiles rule   : ${TMPFILES_TARGET} (missing)"
    fi
}

mode_install() {
    require_root
    load_unit_metadata

    if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
        die "systemd is not running - cannot install ${SERVICE_NAME}"
    fi

    if cmp -s "$SCRIPT_SOURCE" "$SCRIPT_TARGET"; then
        log "installed script already up to date: ${SCRIPT_TARGET}"
    else
        log "installing script: ${SCRIPT_SOURCE} -> ${SCRIPT_TARGET}"
    fi
    install -m 0755 "$SCRIPT_SOURCE" "$SCRIPT_TARGET"

    log "installing unit  : ${UNIT_SOURCE} -> ${UNIT_TARGET}"
    install -m 0644 "$UNIT_SOURCE" "$UNIT_TARGET"

    log "installing tmpfiles rule: ${TMPFILES_TARGET}"
    cat > "$TMPFILES_TARGET" <<EOF
# Managed by scripts/install-docker-watchdog.sh - do not edit by hand.
# Recreates the watchdog log/lock files on every boot with the ownership
# required by the docker-watchdog.service unit.
f $WATCHDOG_LOG 0644 $SERVICE_USER $SERVICE_GROUP -
f $WATCHDOG_LOCK 0644 $SERVICE_USER $SERVICE_GROUP -
EOF
    systemd-tmpfiles --create "$TMPFILES_TARGET"

    log "systemctl daemon-reload"
    systemctl daemon-reload

    log "systemctl enable --now ${SERVICE_NAME}"
    systemctl enable --now "$SERVICE_NAME"

    log "enabled state: $(systemctl is-enabled "$SERVICE_NAME" 2>&1)"
    log "active state : $(systemctl is-active "$SERVICE_NAME" 2>&1)"

    if id -nG "$SERVICE_USER" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
        log "user '${SERVICE_USER}' is in the docker group"
    else
        log "WARNING: user '${SERVICE_USER}' is NOT in the docker group - the watchdog cannot recover services"
        log "         fix with: sudo usermod -aG docker ${SERVICE_USER}"
    fi

    systemctl --no-pager --lines=10 status "$SERVICE_NAME" || true
    log "watchdog log: ${WATCHDOG_LOG}"
}

mode_uninstall() {
    require_root

    log "stopping and disabling ${SERVICE_NAME}"
    systemctl disable --now "$SERVICE_NAME" 2>/dev/null || log "service was not running/enabled"

    rm -f "$UNIT_TARGET" "$TMPFILES_TARGET" "$SCRIPT_TARGET"
    log "removed ${UNIT_TARGET}, ${TMPFILES_TARGET} and ${SCRIPT_TARGET}"

    systemctl daemon-reload
    log "kept ${WATCHDOG_LOG} and ${WATCHDOG_LOCK} in place"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --check)
            MODE="check"
            ;;
        --uninstall)
            MODE="uninstall"
            ;;
        --help|-h)
            show_help
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            show_help
            exit 1
            ;;
    esac
    shift
done

case "$MODE" in
    install)
        mode_install
        ;;
    check)
        mode_check
        ;;
    uninstall)
        mode_uninstall
        ;;
esac
