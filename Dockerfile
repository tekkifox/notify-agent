# syntax=docker/dockerfile:1

# Deliberately based on the official Node slim image: it is multi-arch and
# carries the glibc/libstdc++ runtime the standalone OpenCode binary expects.
FROM node:26-slim@sha256:d1bc497dd8ceb2b022365a924f667bca16d1cfe64079911ede70f426a8346818

ARG OPENCODE_VERSION=2.3.2
ARG SUPERCRONIC_VERSION=0.2.51
ARG ORACLEDB_VERSION=26.1.0
# paramiko is the only SSH client the image needs. Pin it and its direct
# dependencies so a rebuild does not silently pick a different crypto stack;
# the base image has no openssh-client, and paramiko keeps the probe in Python
# (no shell, no subprocess) as the task requires. paramiko 5.1 offers the
# post-quantum mlkem768x25519-sha256 kex only when cryptography exposes
# ML-KEM (48+), and makes invoke a core dependency, so both are pinned here.
ARG PARAMIKO_VERSION=5.1.0
ARG BCRYPT_VERSION=4.2.1
ARG CRYPTOGRAPHY_VERSION=48.0.1
ARG PYNACL_VERSION=1.5.0
ARG INVOKE_VERSION=3.0.3
# Charts are rendered inside the container by scripts/host_chart.py. Pillow is
# a prebuilt wheel on both supported architectures and installs into the same
# target directory as the MCP dependencies.
ARG PILLOW_VERSION=11.3.0

# Runtime tools only. supercronic is a static Go binary, so no Cron daemon and
# no root-owned cron spool are needed. python3 is only for the MCP server; the
# Oracle driver below runs in thin mode, so there is no Oracle client and no
# JDK in the image.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      jq \
      python3 \
      python3-pip \
      tar \
      tzdata \
 && rm -rf /var/lib/apt/lists/*

# Install supercronic, pinned by version and checksum for both supported arches.
RUN set -eux; \
    case "$(dpkg --print-architecture)" in \
      amd64) asset="supercronic-linux-amd64"; sha256="cc232108374e8e2b537045f2d5eaa1229f619db314c3ba6a14d38b35dc0aa123" ;; \
      arm64) asset="supercronic-linux-arm64"; sha256="4ae22576a78223d8ccdf5f3b3660a5cbb5288416bf0ca96afc4a36d195932b94" ;; \
      *) echo "unsupported architecture: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac; \
    curl -fsSL --proto '=https' -o /usr/local/bin/supercronic \
      "https://github.com/aptible/supercronic/releases/download/v${SUPERCRONIC_VERSION}/${asset}"; \
    echo "${sha256}  /usr/local/bin/supercronic" | sha256sum -c -; \
    chmod 0755 /usr/local/bin/supercronic; \
    supercronic -version

# python-oracledb, thin mode only: no Oracle client libraries, no JDK.
# paramiko supplies SSH in pure Python, so no openssh-client or subprocess is
# needed either. Installed into /opt so the system Python stays untouched. Both
# MCP servers import their driver lazily, so the guard, policy and formatting
# tests run without a database or SSH library.
RUN python3 -m pip install --no-cache-dir --disable-pip-version-check \
      --target /opt/mcp-python \
      "oracledb==${ORACLEDB_VERSION}" \
      "paramiko==${PARAMIKO_VERSION}" \
      "bcrypt==${BCRYPT_VERSION}" \
      "cryptography==${CRYPTOGRAPHY_VERSION}" \
      "PyNaCl==${PYNACL_VERSION}" \
      "invoke==${INVOKE_VERSION}" \
      "Pillow==${PILLOW_VERSION}"

# Fixed unprivileged identity. The numeric uid is what compose enforces.
RUN groupadd --gid 10001 agent \
 && useradd --uid 10001 --gid 10001 --create-home \
      --home-dir /home/agent --shell /usr/sbin/nologin agent \
 && mkdir -p \
      /home/agent/.local/share/opencode \
      /home/agent/.local/state \
      /home/agent/.config \
      /home/agent/.cache \
      /home/agent/.opencode \
      /opt/opencode \
 && chown -R 10001:10001 /home/agent /opt/opencode

USER 10001:10001

# Official standalone installer, pinned. OpenCode 2 (and later) use the /v2
# installer; the original /install script refuses 2.x releases. Install under
# /opt so the runtime HOME can stay fully read-only except for tmpfs and the
# data volume.
ENV PATH=/opt/opencode/.opencode/bin:$PATH
RUN HOME=/opt/opencode \
      curl -fsSL --proto '=https' https://opencode.ai/v2/install \
      | HOME=/opt/opencode bash -s -- --version "${OPENCODE_VERSION}" --no-modify-path \
 && test "$(opencode --version)" = "opencode v${OPENCODE_VERSION}"

WORKDIR /app

COPY --chown=10001:10001 --chmod=0755 scripts/ /app/scripts/
COPY --chown=10001:10001 --chmod=0755 mcp/ /app/mcp/
COPY --chown=10001:10001 crontab opencode.json /app/
COPY --chown=10001:10001 prompts/ /app/prompts/

ENV HOME=/home/agent \
    OPENCODE_CONFIG=/app/opencode.json \
    OPENCODE_DISABLE_PROJECT_CONFIG=1 \
    PYTHONPATH=/opt/mcp-python \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    XDG_DATA_HOME=/home/agent/.local/share \
    XDG_CONFIG_HOME=/home/agent/.config \
    XDG_CACHE_HOME=/home/agent/.cache \
    XDG_STATE_HOME=/home/agent/.local/state \
    TZ=UTC

USER 10001:10001

# The dispatcher runs supercronic and the inbound listener as independent
# children and forwards signals to both. With arguments it execs them directly,
# so `docker run ... opencode auth login` and `docker run ... notify.sh` keep
# working.
ENTRYPOINT ["/app/scripts/entrypoint.sh"]
