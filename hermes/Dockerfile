FROM docker:27-cli AS docker-cli

FROM nousresearch/hermes-agent:main

# Copy Docker CLI from official image (docker.io apt package is unreliable on
# this base image). The host Docker engine is accessed via the bind-mounted
# /var/run/docker.sock — no daemon runs inside the container.
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
RUN ln -sf /usr/local/bin/docker /usr/bin/docker

ENV PATH="/opt/data/bin:/workspace/scripts:/opt/hermes/.venv/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin"

RUN apt-get update && apt-get install -y \
    python3 \
    python3-venv \
    bash \
    file \
    grep \
    git \
    vim \
    docker.io \
    ripgrep \
    findutils \
    coreutils \
    net-tools \
    curl \
    procps \
    iproute2 \
    strace \
    tini \
    nodejs && rm -rf /var/lib/apt/lists/*

# Smoke-test: confirm docker CLI is reachable
RUN docker --version

# Stdio-based MCP terminal server for Hermes's built-in Terminal tool.
# Hermes spawns this via MCP_TERMINAL_CMD and sends JSON-RPC over stdin/stdout.
COPY mcp-terminal-stdio.js /opt/hermes/mcp-terminal-stdio.js
COPY skills/investment-analyst/SKILL.md /usr/local/share/hermes-seed-skills/investment-analyst/SKILL.md
COPY skills/investment-broker/SKILL.md /usr/local/share/hermes-seed-skills/investment-broker/SKILL.md
COPY skills/investment-analysis-cycle/SKILL.md /usr/local/share/hermes-seed-skills/investment-analysis-cycle/SKILL.md
COPY docker-entrypoint.sh /usr/local/bin/hermes-entrypoint.sh
COPY hermes_metrics.py /usr/local/lib/hermes_metrics.py
RUN chmod +x /usr/local/bin/hermes-entrypoint.sh

# Register hermes-metrics as a proper s6-rc service (longrun) so it is
# supervised alongside dashboard and main-hermes.
RUN mkdir -p \
      /etc/s6-overlay/s6-rc.d/hermes-metrics/dependencies.d \
    && printf 'longrun\n' > /etc/s6-overlay/s6-rc.d/hermes-metrics/type \
    && touch /etc/s6-overlay/s6-rc.d/hermes-metrics/dependencies.d/dashboard \
    && touch /etc/s6-overlay/s6-rc.d/user/contents.d/hermes-metrics

# Write the run script for the hermes-metrics s6 service.
RUN printf '#!/command/with-contenv sh\n\
# Hermes Prometheus metrics sidecar — supervised by s6.\n\
# Polls the Hermes dashboard API (port 9119) and exposes /metrics on port 9106.\n\
export HOME=/opt/data\n\
cd /opt/data\n\
# Ensure prometheus_client is installed in the Hermes venv (named volume).\n\
if ! /opt/hermes/.venv/bin/python -c "import prometheus_client" 2>/dev/null; then\n\
    /opt/hermes/.venv/bin/pip install --quiet prometheus_client 2>/dev/null || true\n\
fi\n\
mkdir -p /opt/data/logs\n\
exec /opt/hermes/.venv/bin/python /usr/local/lib/hermes_metrics.py\n\
' > /etc/s6-overlay/s6-rc.d/hermes-metrics/run \
    && chmod +x /etc/s6-overlay/s6-rc.d/hermes-metrics/run

# napraw venv pip (to jest KLUCZ)
RUN /opt/hermes/.venv/bin/python -m ensurepip --upgrade || true
RUN /opt/hermes/.venv/bin/python -m pip install --upgrade pip setuptools wheel

# teraz zależności
COPY requirements.txt .
RUN /opt/hermes/.venv/bin/python -m pip install --no-cache-dir \
    --default-timeout=200 \
    --retries 10 \
    -r requirements.txt



# Fix the venv ``python`` symlink: ``uv`` links it to /usr/local/bin/python3,
# but that target is absent in the final image (broken symlink chain), which
# makes ``hermes`` (and therefore the dashboard on port 9119) fail with
# "Bundled interpreter missing; reinstall Hermes." Point it at the bundled
# Python 3.14 runtime that matches the venv (version_info 3.14.7).
RUN if [ -x /opt/hermes/tools/python-3.14.7+20260901-linux-x64/bin/python3.14 ]; then \
        ln -sfn /opt/hermes/tools/python-3.14.7+20260901-linux-x64/bin/python3.14 \
            /opt/hermes/.venv/bin/python; \
    fi

# The bundled ``hermes dashboard`` CLI does not accept --external-supervisor;
# drop it so the s6-supervised dashboard service starts cleanly and the
# healthcheck (curl http://127.0.0.1:9119/health) can pass.
RUN sed -i 's/ --external-supervisor//' /etc/s6-overlay/s6-rc.d/dashboard/run

ENTRYPOINT ["/usr/local/bin/hermes-entrypoint.sh"]
