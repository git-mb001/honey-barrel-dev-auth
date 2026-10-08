#!/bin/sh
# Install NVIDIA container support (nvidia-container-toolkit) + configure Docker.
set -eu
export DEBIAN_FRONTEND=noninteractive
log() { echo "[nvidia-setup] $*"; }

log "apt-get update"
apt-get update -qq

if apt-cache show nvidia-container-toolkit >/dev/null 2>&1; then
  log "installing nvidia-container-toolkit from Ubuntu archive"
  apt-get install -y -qq nvidia-container-toolkit
else
  log "installing nvidia-container-toolkit from NVIDIA repo"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL -o /tmp/nv-container-gpgkey https://nvidia.github.io/libnvidia-container/gpgkey
  gpg --batch --yes --dearmor -o /etc/apt/keyrings/nvidia-container-toolkit-keyring.gpg /tmp/nv-container-gpgkey
  curl -fsSL -o /tmp/nv-container-toolkit.list https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list
  sed 's#deb https://#deb [signed-by=/etc/apt/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
    /tmp/nv-container-toolkit.list > /etc/apt/sources.list.d/nvidia-container-toolkit.list
  apt-get update -qq
  apt-get install -y -qq nvidia-container-toolkit
fi

log "nvidia-ctk runtime configure --runtime=docker"
nvidia-ctk runtime configure --runtime=docker
log "restarting docker"
systemctl restart docker
log "DONE"
