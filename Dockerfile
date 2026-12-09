# julieio/agent-devcontainer
#
# Devcontainer base image for interactive coding agents with Zed.dev IDE.
#
# Notes:
#   - FROM Microsoft devcontainer image for devcontainer-spec compat
#     (non-root `vscode` user, sudo, features).
#   - Debian, not Ubuntu: Ubuntu's apt chromium is only a stub for the snap,
#     and snaps don't run in containers. Debian's is a real arm64-native build.
#   - One image with everything for local use; anything missing is added per
#     project via a devcontainer feature or installed by the agent.
#   - Out of scope: sbx, gVisor/Kata, other cloud CLIs (only Azure CLI is baked in,
#     via uv since Microsoft's apt repo lacks Debian 13).
#   - kubectl tracks dl.k8s.io stable (unpinned) — pin later if version skew
#     becomes a problem.
#   - Node via nvm, default version baked in. Projects needing another version
#     run `nvm install` themselves.
#   - Project Pythons are installed by uv (from .python-version or
#     pyproject.toml); the image has the uv binary plus Debian's system
#     python3 as a fallback for tools that call it directly.
#   - No mermaid-cli: Puppeteer ships no linux-arm64 Chromium, so rendering
#     never worked on arm64. Install it per-project if a host needs it.
#   - kind needs a working Docker daemon — from the docker-in-docker feature in
#     devcontainer.json, not this image.

# ---- Pinned versions -------------------------------------------------------
# Bump manually; they don't auto-track latest.
ARG BASE_IMAGE_TAG=debian13
ARG NVM_VERSION=v0.41.0
ARG NODE_VERSION=24.22.3
ARG PLAYWRIGHT_MCP_VERSION=0.0.86
ARG UV_VERSION=0.13.10
ARG YQ_VERSION=v4.54.3
ARG KIND_VERSION=v0.33.0
ARG QLTY_VERSION=v0.674.0
ARG AZURE_CLI_VERSION=2.94.1
ARG TERRAFORM_VERSION=1.17.3

# uv's official image, used only as a source for its binaries below.
FROM ghcr.io/astral-sh/uv:${UV_VERSION} AS uv

FROM mcr.microsoft.com/devcontainers/base:${BASE_IMAGE_TAG}

# Re-declared to bring the pinned versions above into this stage's scope.
ARG NVM_VERSION
ARG NODE_VERSION
ARG PLAYWRIGHT_MCP_VERSION
ARG YQ_VERSION
ARG KIND_VERSION
ARG QLTY_VERSION
ARG AZURE_CLI_VERSION
ARG TARGETARCH

# ---- OS packages -----------------------------------------------------------
# - jq/yq: K8s manifests are YAML.
# - gh: inspect the webhook/PR pipeline.
# - openssh-client: ssh-keygen for per-agent SSH keys.
# - chromium + fonts: headless browser for screenshotting/inspecting UIs.
# - postgresql-client: psql.
# - python3 (+venv): system fallback for agents/scripts that call python3
#   directly; project Pythons still come from uv.
# - unzip/bzip2/less/vim/ca-certificates/gnupg: general sandbox hygiene.
RUN sudo apt-get update && sudo apt-get install -y --no-install-recommends \
        jq \
        unzip \
        xz-utils \
        bzip2 \
        less \
        vim \
        gnupg \
        ca-certificates \
        openssh-client \
        postgresql-client \
        python3 \
        python3-venv \
        chromium \
        fonts-liberation \
        fonts-noto-color-emoji \
    && sudo rm -rf /var/lib/apt/lists/*

# yq (Go binary, mikefarah/yq) — apt's yq is an unrelated Python wrapper.
RUN sudo curl -fsSL -o /usr/local/bin/yq \
        "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_${TARGETARCH}" && \
    sudo chmod +x /usr/local/bin/yq

# GitHub CLI — via official apt repo, so it stays updatable through apt.
RUN sudo mkdir -p -m 755 /etc/apt/keyrings && \
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        | sudo tee /etc/apt/keyrings/githubcli-archive-keyring.gpg > /dev/null && \
    sudo chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        | sudo tee /etc/apt/sources.list.d/github-cli.list > /dev/null && \
    sudo apt-get update && sudo apt-get install -y gh && \
    sudo rm -rf /var/lib/apt/lists/*

# kubectl — official stable release channel.
RUN KUBECTL_VERSION="$(curl -L -s https://dl.k8s.io/release/stable.txt)" && \
    sudo curl -fsSL -o /usr/local/bin/kubectl \
        "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl" && \
    sudo chmod +x /usr/local/bin/kubectl

# Kind — local Kubernetes cluster.
RUN sudo curl -fsSL -o /usr/local/bin/kind \
        "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-${TARGETARCH}" && \
    sudo chmod +x /usr/local/bin/kind

# qlty — code quality CLI from the official Linux release archives.
RUN set -eu; \
    case "${TARGETARCH}" in \
        amd64) qlty_arch=x86_64 ;; \
        arm64) qlty_arch=aarch64 ;; \
        *) echo "Unsupported qlty architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    qlty_target="qlty-${qlty_arch}-unknown-linux-gnu"; \
    qlty_archive="${qlty_target}.tar.xz"; \
    qlty_url="https://github.com/qltysh/qlty/releases/download/${QLTY_VERSION}/${qlty_archive}"; \
    tmp_dir="$(mktemp -d)"; \
    trap 'rm -rf "${tmp_dir}"' EXIT; \
    cd "${tmp_dir}"; \
    curl -fsSLO "${qlty_url}"; \
    curl -fsSLO "${qlty_url}.sha256"; \
    sha256sum --check "${qlty_archive}.sha256"; \
    tar -xJf "${qlty_archive}" "${qlty_target}/qlty"; \
    sudo install -m 0755 "${qlty_target}/qlty" /usr/local/bin/qlty

# uv — Python package and version manager. Copied from uv's official image
# (Astral's documented Docker install), not a curl | sh installer.
COPY --from=uv /uv /uvx /usr/local/bin/

# Azure CLI — Microsoft's apt repo has no Debian 13 (trixie) suite, so install
# the PyPI package with uv into an isolated venv, using the system python3.
RUN UV_TOOL_DIR=/opt/uv-tools UV_TOOL_BIN_DIR=/usr/local/bin \
    sudo --preserve-env=UV_TOOL_DIR,UV_TOOL_BIN_DIR \
        uv tool install --python /usr/bin/python3 "azure-cli==${AZURE_CLI_VERSION}"

# ---- Node via nvm ----------------------------------------------------------
# NVM_SYMLINK_CURRENT keeps $NVM_DIR/current pointing at the active version,
# so with it on PATH, node/npm/global tools work in non-interactive shells
# (postCreateCommand, agents) without loading nvm. `nvm use` switches the
# symlink, i.e. the whole container.
# CHROME_BIN: some tools read this directly for a system browser.
# PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD: stops Playwright fetching its own
# Chromium, which has no linux-arm64 build anyway (same gap as Puppeteer's).
ENV NVM_DIR=/usr/local/share/nvm \
    NVM_SYMLINK_CURRENT=true \
    PATH=/usr/local/share/nvm/current/bin:${PATH} \
    CHROME_BIN=/usr/bin/chromium \
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1

# Owned by vscode so `nvm install` and `npm install -g` work without sudo.
# PROFILE=/dev/null stops the installer editing rc files; nvm is loaded from
# the system-wide rc files instead, so dotfiles replacing ~/.zshrc don't drop it.
RUN sudo mkdir -p "${NVM_DIR}" && sudo chown vscode:vscode "${NVM_DIR}" && \
    for rc in /etc/zsh/zshrc /etc/bash.bashrc; do \
        echo '[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"' | sudo tee -a "$rc" > /dev/null; \
    done

USER vscode

RUN curl -fsSL "https://raw.githubusercontent.com/nvm-sh/nvm/${NVM_VERSION}/install.sh" \
        | PROFILE=/dev/null bash && \
    . "${NVM_DIR}/nvm.sh" && \
    nvm install "${NODE_VERSION}" && \
    nvm alias default "${NODE_VERSION}" && \
    nvm use default

# @playwright/mcp — lets a coding agent drive a browser to check/screenshot
# frontends. Playwright ignores PUPPETEER_EXECUTABLE_PATH (that's Puppeteer-
# only, confirmed by testing) and has no env var for a custom browser path,
# so the system chromium must be passed explicitly: MCP server args need
# `--executable-path /usr/bin/chromium --browser chromium`.
# Global npm packages are per Node version, so this is under the default only.
RUN npm install -g "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}"

USER root

# zsh — already installed in the base image but not the vscode user's default shell.
RUN sudo chsh -s /usr/bin/zsh vscode

# Agent config dirs, owned by vscode. Otherwise Docker creates them as root
# when devcontainer.json mounts a volume or files there, and the agents can't
# write credentials, sessions or history. A new, empty volume takes on the
# owner of the image dir it's mounted over.
RUN sudo install -d -o vscode -g vscode /home/vscode/.claude /home/vscode/.codex

# ---- Sanity check at build time --------------------------------------------
# Chromium gets two checks, not one: --headless --screenshot proves the
# browser renders at all, and the playwright-core launch proves
# @playwright/mcp's actual code path (explicit executablePath, no env var)
# also works. A passing `chromium --version` alone wouldn't catch either
# failure mode — the same blind spot that hid mermaid-cli's arm64 breakage.
RUN jq --version && \
    yq --version && \
    gh --version && \
    az version && \
    psql --version && \
    python3 --version && \
    kubectl version --client && \
    kind version && \
    qlty --version && \
    uv --version && \
    node --version && \
    npm --version && \
    echo '<h1>ok</h1>' > /tmp/t.html && \
    chromium --headless --no-sandbox --disable-gpu \
        --screenshot=/tmp/t.png --window-size=200,100 file:///tmp/t.html && \
    test -s /tmp/t.png && \
    node -e "require('$(npm root -g)/@playwright/mcp/node_modules/playwright-core').chromium.launch({headless:true,executablePath:'/usr/bin/chromium',args:['--no-sandbox']}).then(b=>b.close())" && \
    rm -f /tmp/t.html /tmp/t.png

# Terraform CLI — verify the official Linux ZIP before installing.
ARG TERRAFORM_VERSION
RUN set -eu; \
    terraform_release="terraform_${TERRAFORM_VERSION}"; \
    terraform_archive="${terraform_release}_linux_${TARGETARCH}.zip"; \
    terraform_url="https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}"; \
    tmp_dir="$(mktemp -d)"; \
    trap 'rm -rf "${tmp_dir}"' EXIT; \
    cd "${tmp_dir}"; \
    curl -fsSLO "${terraform_url}/${terraform_archive}"; \
    curl -fsSLO "${terraform_url}/${terraform_release}_SHA256SUMS"; \
    awk -v archive="${terraform_archive}" '$2 == archive' "${terraform_release}_SHA256SUMS" > terraform.sha256; \
    sha256sum --check terraform.sha256; \
    unzip -q "${terraform_archive}" terraform; \
    sudo install -m 0755 terraform /usr/local/bin/terraform; \
    terraform version

# Fallback only — devcontainer.json's workspaceFolder overrides this in practice.
WORKDIR /workspace
