ARG HERMES_VERSION=0.23.6
ARG OMNIROUTE_VERSION=3.8.55
ARG NINEROUTER_VERSION=0.6.2
ARG OLLAMA_VERSION=0.40.22
ARG NODE_VERSION=26.15.0
ARG CODE_SERVER_VERSION=4.150.0
ARG PI_VERSION=1.10.0
ARG MNEMON_VERSION=0.2.15
ARG HERDR_VERSION=0.9.5
ARG HC_VERSION=0.1.23
ARG TARGETARCH

# Use the official Ollama image to get the binary
FROM ollama/ollama:${OLLAMA_VERSION} AS ollama-bin

# Get the binaries from official Node image
FROM node:${NODE_VERSION}-slim AS node-bin

# Use your preferred Webtop flavor as the base (e.g., Ubuntu, Alpine)
FROM lscr.io/linuxserver/webtop:ubuntu-mate

# Add gh apt repository
ARG TARGETARCH
RUN GH_ARCH="${GH_ARCH:-${TARGETARCH:-amd64}}"; \
    case "${GH_ARCH}" in \
      amd64|x86_64) GH_ARCH=amd64 ;; \
      arm64|aarch64) GH_ARCH=arm64 ;; \
      *) echo "Unsupported GH_ARCH: ${GH_ARCH}" >&2; exit 1 ;; \
    esac; \
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | gpg --dearmor -o /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=${GH_ARCH} signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" > /etc/apt/sources.list.d/github-cli.list 

# Install help utilities and clean up apt cache to reduce image size
RUN apt-get update && apt-get install -y htop zsh ripgrep gh remmina iputils-ping net-tools socat tmux jq && rm -rf /var/lib/apt/lists/*

# Copy Node.js binaries and libraries
COPY --from=node-bin --chown=abc:abc /usr/local/bin/node /usr/local/bin/
COPY --from=node-bin --chown=abc:abc /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm

# Copy the Ollama binary from the official image
COPY --from=ollama-bin --chown=abc:abc /usr/bin/ollama /usr/local/bin/ollama

# Start desktop launchers and bootstrap scripts automatically when the desktop loads
RUN mkdir -p /custom-cont-init.d
# COPY --chown=abc:abc *.desktop /custom-cont-init.d
COPY --chown=abc:abc *.sh /custom-cont-init.d
COPY --chown=abc:abc *.json /custom-cont-init.d
COPY --chown=abc:abc *.md /custom-cont-init.d

# Move self-check to usr/local/bin to prevent it running as a boot-time init script
RUN mv /custom-cont-init.d/self-check.sh /usr/local/bin/self-check && chmod +x /usr/local/bin/self-check

# Install Hermes
ARG HERMES_VERSION
ENV HERMES_HOME=/config/.hermes
RUN curl --retry 5 --retry-delay 10 --retry-connrefused --retry-all-errors -fsSL \
    "https://raw.githubusercontent.com/NousResearch/hermes-agent/v${HERMES_VERSION}/scripts/install.sh" \
    | bash -s -- --skip-setup --dir /usr/local/lib/hermes-agent || exit 1; \
    rm -rf /var/lib/apt/lists/*

# v0.23.x publishes the hermes launcher to $INSTALL_DIR/.hermes/bin only
# (root's ~/.local/bin shell-rc wiring never reaches s6 / runuser contexts).
# Bare `hermes` calls (start-hermes, self-check, docker exec) all need it on
# PATH — without this symlink they die with "No such file or directory" and
# CI hangs 600s in the health loop. Fail the build if the launcher is missing.
RUN test -x /usr/local/lib/hermes-agent/.hermes/bin/hermes || \
    { echo "FATAL: hermes launcher missing at /usr/local/lib/hermes-agent/.hermes/bin/hermes" >&2; exit 1; }; \
    ln -sf /usr/local/lib/hermes-agent/.hermes/bin/hermes /usr/local/bin/hermes

# The installer's stage_products must have built the dashboard web UI — this
# image ships no separate npm/pnpm web build (see NOTE below), so nothing else
# proves web_dist exists. Fail the build instead of shipping a 404 dashboard.
RUN test -f /usr/local/lib/hermes-agent/hermes_cli/web_dist/index.html || \
    { echo "FATAL: hermes web UI missing (hermes_cli/web_dist/index.html) — installer stage_products did not build it" >&2; exit 1; }

# Baseline hash of the PRISTINE stock config for THIS image's Hermes version.
# v0.23.1 seeds a fresh config.yaml by copying cli-config.yaml.example verbatim
# (hermes_cli/config.py seed_config_file -> shutil.copy2), so this file is the
# single "untouched template" reference for whichever Hermes version is baked in
# beside it. Baked into the same image layer as the install => always matches the
# installed version; an upgrade image carries its own baseline. Used at runtime
# to corroborate "config.yaml is the untouched template" (primary decision is
# the webtop markers — see docker/start-hermes.sh).
RUN mkdir -p /usr/local/share/hermes-webtop && \
    sha256sum /usr/local/lib/hermes-agent/cli-config.yaml.example \
    | cut -d' ' -f1 > /usr/local/share/hermes-webtop/stock-config.sha256

# NOTE: no manual web build. v0.23.x installer's stage_products already builds
# the web UI (hermes_cli/web_dist) in the run above; hermes dashboard --skip-build
# serves that pre-built dist. A separate npm/pnpm build re-triggers the repo's
# preinstall gate (requires exact pinned pnpm, refuses npm) and is redundant.

# Install 9Router and start automatically in the background
# Remove this later ---
RUN npm install -g "wreq-js@^3.2.0" "playwright-core@^1.62.1" 
# Remove this later ---
ARG NINEROUTER_VERSION
RUN npm install -g 9router@${NINEROUTER_VERSION} && \
    npm cache clean --force

# Install OmniRoute and start automatically when desktop loads
ARG OMNIROUTE_VERSION
RUN npm install -g omniroute@${OMNIROUTE_VERSION} && \
    npm cache clean --force && \
    mkdir -p /usr/local/lib/node_modules/omniroute/app/logs/application

# Install Pi coding agent (self-extensible coding-agent CLI, proxies through OmniRoute)
ARG PI_VERSION
RUN npm install -g --ignore-scripts @earendil-works/pi-coding-agent@${PI_VERSION} && \
    npm cache clean --force

# Install code-server and start automatically when desktop loads
ARG CODE_SERVER_VERSION
RUN curl -fsSL https://code-server.dev/install.sh | sh -s -- --version=${CODE_SERVER_VERSION} --method=standalone --prefix=/usr/local && \
    ln -fs /usr/local/lib/code-server-${CODE_SERVER_VERSION} /usr/local/lib/code-server && \
    ln -fs /usr/local/lib/code-server/bin/code-server /usr/local/bin/code && \
    rm -rf ~/.cache
# Uncomment this when you want to use your own default.conf to route from your reverse proxy to code-server.  I rather use codeserver to route to WebTop port 3000
#    COPY default.conf /defaults/default.conf

# Switch to the abc user and set zsh as the default shell for both root and abc
RUN usermod -s $(which zsh) root; usermod -s $(which zsh) abc

# Install TailScale
RUN mkdir -p /var/run/tailscale /var/lib/tailscale && curl -fsSL https://tailscale.com/install.sh | sh && rm -rf /var/lib/apt/lists/*

# Install mnemon
ARG MNEMON_VERSION
ARG TARGETARCH
RUN echo "Building for architecture: $TARGETARCH"
RUN set -eux; \
    MNEMON_ARCH="${MNEMON_ARCH:-${TARGETARCH:-amd64}}"; \
    case "${MNEMON_ARCH}" in \
      amd64|x86_64) MNEMON_ARCH=amd64 ;; \
      arm64|aarch64) MNEMON_ARCH=arm64 ;; \
      *) echo "Unsupported MNEMON_ARCH: ${MNEMON_ARCH}" >&2; exit 1 ;; \
    esac; \
    curl -sL "https://github.com/mnemon-dev/mnemon/releases/download/v${MNEMON_VERSION}/mnemon_${MNEMON_VERSION}_linux_${MNEMON_ARCH}.tar.gz" -o /tmp/mnemon.tar.gz && \
    tar xzf /tmp/mnemon.tar.gz -C /tmp && \
    cp /tmp/mnemon /usr/local/bin/mnemon && \
    chmod +x /usr/local/bin/mnemon && \
    rm -rf /tmp/mnemon.tar.gz /tmp/mnemon

# Install firstmate's pinned herdr session backend (primary fm-spawn pane backend).
# Uses firstmate's own pinned installer (exact release asset, SHA-256, bounded download);
# jq (herdr JSON protocol) and tmux (fallback session backend) come from the apt step above.
# HERDR_VERSION is a bump guard: it must match the pin inside scripts/fm-install-herdr.sh
# (build context is ./docker, so the COPY source is relative to that directory).
ARG HERDR_VERSION
COPY scripts/fm-install-herdr.sh /tmp/fm-install-herdr.sh
RUN set -eux; \
    chmod +x /tmp/fm-install-herdr.sh; \
    /tmp/fm-install-herdr.sh /usr/local/bin; \
    test "$(/usr/local/bin/herdr --version | awk '{print $2; exit}')" = "${HERDR_VERSION}"; \
    rm -f /tmp/fm-install-herdr.sh

# Install the pinned hc CLI (herdr-core) beside herdr; installed binary only, no boot service.
# HC_VERSION is a bump guard: it must match the pin inside scripts/fm-install-hc.sh
# (build context is ./docker, so the COPY source is relative to that directory).
ARG HC_VERSION
COPY scripts/fm-install-hc.sh /tmp/fm-install-hc.sh
RUN set -eux; \
    chmod +x /tmp/fm-install-hc.sh; \
    /tmp/fm-install-hc.sh /usr/local/bin; \
    test "$(/usr/local/bin/herdr-core --version | awk '{print $2; exit}')" = "${HC_VERSION}"; \
    rm -f /tmp/fm-install-hc.sh

EXPOSE 8888 3000
