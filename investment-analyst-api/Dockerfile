FROM docker:27-cli AS docker-cli

FROM python:3.11-slim

# Copy Docker CLI plus the compose plugin. The CRONTABS/DOCKER STATUS pages run
# real `docker compose ...` commands through the mounted host socket, so the
# plugin must be present in the image -- copying only /usr/local/bin/docker
# leaves `docker compose` unavailable and every Re-start/Re-build fails.
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker-cli /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose

WORKDIR /app

# Host identity mapping. The CRONTABS page edits the host cron spool, so the
# container needs the real `crontab` binary plus a `me` user whose ids match
# the host. CRONTAB_GID must match the host's `crontab` group, otherwise the
# host daemon refuses the file written through the mounted spool
# ("WRONG FILE OWNER"). api.py re-applies these ids after every write.
ARG HOST_UID=1000
ARG HOST_GID=1000
ARG CRONTAB_GID=987

# Minimal system deps: gcc (for C extensions), curl (healthcheck) and cron
# (provides /usr/bin/crontab for `crontab -e`-equivalent edits). policy-rc.d
# keeps the cron package from trying to start a daemon during the build.
RUN printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d && chmod +x /usr/sbin/policy-rc.d \
    && apt-get update && apt-get install -y --no-install-recommends \
    gcc \
    curl \
    cron \
    && rm -f /usr/sbin/policy-rc.d \
    && rm -rf /var/lib/apt/lists/* \
    && if getent group crontab >/dev/null; then groupmod -g "${CRONTAB_GID}" crontab; else groupadd -g "${CRONTAB_GID}" crontab; fi \
    && (getent group "${HOST_GID}" >/dev/null || groupadd -g "${HOST_GID}" hbhost) \
    && (getent passwd me >/dev/null || useradd -u "${HOST_UID}" -g "${HOST_GID}" -M -s /bin/bash me)

# Copy requirements first for better layer caching
COPY requirements.txt .
RUN pip install --no-cache-dir \
    --default-timeout=200 \
    --retries 10 \
    -r requirements.txt

# Copy application code
COPY . .

# Create data directories
RUN mkdir -p /data/cache /data/models

EXPOSE 8001

CMD ["python", "-m", "uvicorn", "api:app", "--host", "0.0.0.0", "--port", "8001"]
