#!/bin/bash
##
## (c) 2026 Honey Barrel Labs
##
## Installs (or upgrades to) the latest Docker CE Engine together with the
## Docker Compose v2 plugin and Buildx, directly from Docker's official
## apt repository (https://download.docker.com/linux/ubuntu).
##
## Usage:
##   sudo ./scripts/install-docker.sh            # install / upgrade to latest
##   sudo ./scripts/install-docker.sh --check    # report only, no changes
##
## The script is idempotent: running it again upgrades the packages in place
## and leaves the repository configuration untouched if it is already correct.
##

set -euo pipefail

LOG_FILE="/var/log/honey-barrel-install-docker.log"
KEYRING_DIR="/etc/apt/keyrings"
KEYRING_FILE="${KEYRING_DIR}/docker.asc"
APT_SOURCE_DEB822="/etc/apt/sources.list.d/docker.sources"
APT_SOURCE_LEGACY="/etc/apt/sources.list.d/docker.list"
REPO_BASE="https://download.docker.com/linux/ubuntu"
PACKAGES=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)

# Keep the transcript in /var/log when running as root, otherwise fall back to /tmp
# so that the read-only '--check' mode can be executed by a normal user.
LOG_FILE="/var/log/honey-barrel-install-docker.log"
if [ ! -w "$(dirname "$LOG_FILE")" ]; then
    LOG_FILE="${TMPDIR:-/tmp}/honey-barrel-install-docker.log"
fi

MODE="install"

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

die() {
    log "ERROR: $*" >&2
    exit 1
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        die "must run as root (use: sudo $0 $*)"
    fi
}

detect_platform() {
    [ -r /etc/os-release ] || die "/etc/os-release not found - unsupported OS"
    # shellcheck disable=SC1091
    . /etc/os-release

    [ "${ID:-}" = "ubuntu" ] || die "unsupported distribution '${ID:-unknown}' (only Ubuntu is supported)"
    [ "${ID_LIKE:-}" = "debian" ] || log "WARNING: ID_LIKE='${ID_LIKE:-}' (expected 'debian')"

    DISTRO_CODENAME="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
    [ -n "$DISTRO_CODENAME" ] || die "cannot determine Ubuntu codename from /etc/os-release"

    ARCH="$(dpkg --print-architecture)"
    case "$ARCH" in
        amd64|arm64|armhf|ppc64el|s390x) ;;
        *) die "unsupported architecture '$ARCH'" ;;
    esac

    log "platform: ${PRETTY_NAME:-Ubuntu} / codename=${DISTRO_CODENAME} / arch=${ARCH}"
}

repo_is_reachable() {
    local url="${REPO_BASE}/dists/${DISTRO_CODENAME}/Release"
    if curl -fsSL --max-time 20 -o /dev/null "$url"; then
        return 0
    fi
    log "WARNING: Docker repository has no '${DISTRO_CODENAME}' suite ($url)"
    return 1
}

report_versions() {
    log "installed versions:"
    if command -v docker >/dev/null 2>&1; then
        docker --version
        docker compose version 2>/dev/null || log "  docker compose plugin: NOT INSTALLED"
        docker buildx version 2>/dev/null || log "  docker buildx plugin: NOT INSTALLED"
    else
        log "  docker: NOT INSTALLED"
    fi
    if dpkg -s containerd.io >/dev/null 2>&1; then
        log "  containerd.io: $(dpkg-query -W -f='${Version}' containerd.io)"
    fi
}

install_prerequisites() {
    log "installing prerequisites (ca-certificates, curl)"
    apt-get update -qq
    apt-get install -y -qq ca-certificates curl
}

remove_conflicting_packages() {
    local conflicts=() pkg
    for pkg in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
        if dpkg -s "$pkg" >/dev/null 2>&1; then
            conflicts+=("$pkg")
        fi
    done
    if [ "${#conflicts[@]}" -gt 0 ]; then
        log "removing conflicting distro packages: ${conflicts[*]}"
        apt-get remove -y "${conflicts[@]}"
    else
        log "no conflicting distro packages found"
    fi
}

setup_repository() {
    log "configuring Docker apt repository (${DISTRO_CODENAME})"
    install -m 0755 -d "$KEYRING_DIR"

    curl -fsSL "${REPO_BASE}/gpg" -o "$KEYRING_FILE"
    chmod a+r "$KEYRING_FILE"

    # Ubuntu 24.04+ uses the deb822 format; keep it consistent with ubuntu.sources.
    cat >"$APT_SOURCE_DEB822" <<EOF
Types: deb
URIs: ${REPO_BASE}
Suites: ${DISTRO_CODENAME}
Components: stable
Architectures: ${ARCH}
Signed-By: ${KEYRING_FILE}
EOF
    chmod 0644 "$APT_SOURCE_DEB822"

    # Drop the classic one-line format if an older install created it, otherwise
    # apt would read the same repository twice and warn about duplicated entries.
    if [ -e "$APT_SOURCE_LEGACY" ]; then
        log "removing legacy source file ${APT_SOURCE_LEGACY}"
        rm -f "$APT_SOURCE_LEGACY"
    fi

    log "apt-get update"
    apt-get update -qq
}

install_packages() {
    log "installing: ${PACKAGES[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --allow-downgrades "${PACKAGES[@]}"
}

enable_service() {
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        log "enabling and starting docker.service / containerd.service"
        systemctl enable --now containerd.service
        systemctl enable --now docker.service
        systemctl --no-pager --lines=0 status docker.service || true
    else
        log "WARNING: systemd not running - start the docker daemon manually"
    fi
}

add_user_to_docker_group() {
    local target="${SUDO_USER:-}"
    if [ -z "$target" ] || [ "$target" = "root" ]; then
        return 0
    fi
    if id -nG "$target" | tr ' ' '\n' | grep -qx docker; then
        log "user '${target}' is already in the docker group"
    else
        log "adding user '${target}' to the docker group"
        usermod -aG docker "$target"
        log "NOTE: '${target}' must log out and back in (or run 'newgrp docker') for this to take effect"
    fi
}

smoke_test() {
    log "smoke test: docker info"
    docker info --format 'Server: {{.ServerVersion}} | Storage: {{.Driver}} | Cgroup: {{.CgroupVersion}}' || {
        log "WARNING: 'docker info' failed - check 'systemctl status docker'"
    }

    log "smoke test: docker run --rm hello-world"
    if docker run --rm hello-world >/dev/null 2>&1; then
        log "smoke test OK"
    else
        log "WARNING: hello-world pull/run failed (registry unreachable?) - engine itself may still be fine"
    fi
}

main() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --check) MODE="check" ;;
            -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
            *) die "unknown option '$1' (try --help)" ;;
        esac
        shift
    done

    detect_platform

    if [ "$MODE" = "check" ]; then
        report_versions
        exit 0
    fi

    require_root "$@"
    install_prerequisites
    if ! repo_is_reachable; then
        log "FALLBACK: using Ubuntu's own 'docker.io' package (no official repo for '${DISTRO_CODENAME}')"
        DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io docker-compose-v2
        enable_service
        add_user_to_docker_group
        report_versions
        exit 0
    fi
    remove_conflicting_packages
    setup_repository
    install_packages
    enable_service
    add_user_to_docker_group
    report_versions
    smoke_test
    log "done - latest Docker CE installed"
}

main "$@" 2>&1 | tee -a "$LOG_FILE"
