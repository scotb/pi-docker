# pi-portable — Containerized Pi development environment
#
# Two-stage build:
#   Stage 1 (build):  Clone the Pi monorepo, install deps, build all packages
#   Stage 2 (runtime): Install Node.js and deps for running pi
#
# Build args:
#   FORK_URL   — Git URL for the Pi monorepo (default: official repo)
#   FORK_HASH  — Full 40-char commit hash to pin the build to.
#                Recommended over branch names for reproducible, auditable builds.
#   PI_SUBAGENTS_URL / PI_SUBAGENTS_HASH
#                scotb/pi-subagents fork; pin the 'self-compact' branch tip.
#   SELF_COMPACT_URL / SELF_COMPACT_HASH
#                scotb/self-compact-pi-agent fork; pin the 'deploy' branch tip.
#                (same URL/HASH pattern as FORK_URL/FORK_HASH)
#   LEAN_CTX_BIN_VERSION / LEAN_CTX_BIN_SHA256
#                Pinned lean-ctx native binary (GitHub release asset name is
#                derived from the version). Defaults: v3.11.4 + its official
#                sha256. The build fails if the download does not match.
#                The npm extension packages are pinned by the committed
#                extensions/extension-lock lockfile, not by build args.
#   MATT_SKILLS_URL / MATT_SKILLS_HASH
#                mattpocock/skills upstream; pin the 'main' branch tip.
#                Skills are extracted per skills-manifest.txt (ADR-0003);
#                the build fails if a listed skill is missing at the SHA.
#                First-party skills live in skills/ (no build arg — they
#                ship with this repo, like extensions/tdd-ledger).
#   AIDLC_URL / AIDLC_HASH
#                awslabs/aidlc-workflows — the AI-DLC v1 rules, pinned to a
#                release tag (build.sh resolves tag → commit). Extracted to
#                /opt/aidlc-rules for the first-party aidlc-setup skill.
#   TDD_LEDGER_SHA
#                This repo's own commit, recorded for tdd-ledger provenance
#                (./build.sh passes it automatically).
#   GIT_USER_NAME / GIT_USER_EMAIL
#                Optional local-only git identity for commits made inside the
#                container (author name/email). No credentials are stored —
#                push/pull are handled manually on the host.
# ==============================================================================

# ── Build stage ──────────────────────────────────────────────────────────────
ARG FORK_URL=https://github.com/earendil-works/pi
ARG FORK_HASH=

FROM mcr.microsoft.com/dotnet/sdk:10.0-noble AS build

ARG FORK_URL
ARG FORK_HASH

# Install Node 22
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get update && apt-get install -y --no-install-recommends \
        git \
        ripgrep \
        unzip \
        ca-certificates \
        curl \
        nodejs \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

ENV PATH="/usr/local/bin:${PATH}"

WORKDIR /tmp

# Verify tools are available before attempting the build
RUN echo "=== Node ===" && node --version \
    && echo "=== npm ===" && npm --version

# Clone the repository at the pinned commit.
# --depth 1 for a shallow clone (no unnecessary history).
# If FORK_HASH is set (full SHA), we check out that exact commit.
#   - If it is the current tip of the default branch, nothing extra is fetched.
#   - If it is an older commit, we fetch just that commit (GitHub allows
#     fetching any reachable SHA) and check it out.
# If FORK_HASH is empty, we build whatever the default branch points to.
#
# npm run build builds all packages (Node.js-compatible output).
# Note: we intentionally do NOT run build:binary to avoid Bun dependency.
RUN git clone --depth 1 "${FORK_URL}" pi \
    && cd pi \
    && if [ -n "${FORK_HASH}" ]; then \
           if [ "$(git rev-parse HEAD)" != "${FORK_HASH}" ]; then \
               git fetch --depth 1 origin "${FORK_HASH}" \
                   || (echo "ERROR: commit ${FORK_HASH} not found" >&2; exit 1); \
               git checkout "${FORK_HASH}" \
                   || (echo "ERROR: cannot checkout ${FORK_HASH}" >&2; exit 1); \
           fi; \
       fi \
    && npm ci --ignore-scripts \
    && npm run build

# Stage the whole built monorepo (preserves symlinks and package
# structure) for the runtime stage.
RUN mkdir -p /tmp/pi-dist \
    && cp -a /tmp/pi/* /tmp/pi-dist/

# ── Runtime stage ────────────────────────────────────────────────────────────
FROM mcr.microsoft.com/dotnet/sdk:10.0-noble

# Optional local-only git identity (identity only — no credentials).
# Example:
#   docker build --build-arg GIT_USER_NAME="Your Name" \
#                --build-arg GIT_USER_EMAIL="you@example.com" -t pi-sandbox .
ARG GIT_USER_NAME=
ARG GIT_USER_EMAIL=

# Install Node 22, runtime deps, and a standard dev toolset.
# This is a developer environment — tools like neovim, jq, strace, etc. are
# available out of the box.  ripgrep is used by Pi's built-in search.
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get update && apt-get install -y --no-install-recommends \
        curl \
        git \
        ripgrep \
        jq \
        unzip \
        wget \
        openssh-client \
        neovim \
        strace \
        sysstat \
        procps \
        nodejs \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

ENV PATH="/usr/local/bin:${PATH}"

# ---------------------------------------------------------------------------
# Headless browser (Playwright-managed Chromium) so agents can visually
# inspect pages under development.
#
# Ubuntu 24.04's apt 'chromium-browser' is a snap stub that does not work
# inside Docker, so install Playwright's standalone Chromium build instead,
# along with its system dependencies (--with-deps). Browsers land in
# /opt/playwright-browsers and are world-readable (pi runs as 'ubuntu').
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/playwright-browsers
# PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1: the npm package's postinstall would
# otherwise download Chromium a second time to the default cache; the
# explicit `playwright install` below places it in $PLAYWRIGHT_BROWSERS_PATH.
RUN PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 npm install -g playwright@1.65.2 \
    && playwright install --with-deps chromium \
    && NODE_PATH="$(npm root -g)" node -e "require('playwright'); console.log('playwright resolvable: OK')"
# Make the globally installed playwright package resolvable via
# require('playwright') from helper scripts and pi extensions.
# (NodeSource installs Node under /usr in this image, so npm's global
# root is /usr/lib/node_modules, not /usr/local/lib/node_modules.)
ENV NODE_PATH=/usr/lib/node_modules
# page-shot: renders a URL with headless Chromium and writes a PNG so the
# agent can view it with the built-in read tool (the model must be
# vision-capable: "input": ["text", "image"] in models.json). Workflow:
#   page-shot http://localhost:3000 /tmp/page.png && read /tmp/page.png
# Default PNGs are RGB without alpha (Chromium captures to an opaque
# surface); pass --alpha for RGBA output with real transparency
# (icons/assets, e.g. ICO source).
COPY tools/page-shot.cjs /usr/local/bin/page-shot
RUN chmod +x /usr/local/bin/page-shot

# Copy the built Pi into /opt/pi/ and record the exact commit baked in.
COPY --from=build /tmp/pi-dist /opt/pi
ARG FORK_HASH
RUN if [ -n "${FORK_HASH}" ]; then echo "${FORK_HASH}" > /opt/pi.sha; fi

# Baked `pi` launcher on PATH so in-container tools (e.g. the pi-hermes-memory
# extension) can spawn Pi by the bare name `pi`. There is no `pi` binary in the
# image by default — the CLI is only reachable via its full node entry point,
# which is what entrypoint.sh execs at container start. /usr/local/bin is on
# PATH (set above), so this makes `pi` resolvable for spawned subprocesses.
RUN printf '%s\n' \
        '#!/usr/bin/env bash' \
        'exec node /opt/pi/packages/coding-agent/dist/cli.js "$@"' \
        > /usr/local/bin/pi \
    && chmod +x /usr/local/bin/pi

# Trim the npm cache carried over from the build stage
RUN rm -rf /opt/pi/node_modules/.cache

# Set PATH to include the Pi bin directory (for lean-ctx host binaries)
ENV PATH="/opt/photocraft/bin:/opt/pdfcraft/bin:/home/ubuntu/.pi/bin:${PATH}"

# The base image ships with an 'ubuntu' user at UID 1000.
WORKDIR /workspace

# Extension forks, cloned from GitHub at pinned SHAs (same pattern as the pi
# monorepo in the build stage: reproducible, auditable builds).
#   pi-subagents:  'self-compact' branch — patched runner with the self-compact
#                  drain-hold gate + child context-management tools.
#   self-compact:  'deploy' branch — context-bar footer, thresholds, audit
#                  logging (see SYNC.md in that repo).
# build.sh resolves branch heads to SHAs for you; the fail-fast check below
# guarantees no silent default-branch-tip builds.
ARG PI_SUBAGENTS_URL=https://github.com/scotb/pi-subagents
ARG PI_SUBAGENTS_HASH=
ARG SELF_COMPACT_URL=https://github.com/scotb/self-compact-pi-agent
ARG SELF_COMPACT_HASH=

# Fail fast: extension builds must be pinned to exact SHAs (no silent
# default-branch-tip builds). Use ./build.sh, which resolves branch heads
# to SHAs, or pass the hashes explicitly.
RUN if [ -z "${PI_SUBAGENTS_HASH}" ] || [ -z "${SELF_COMPACT_HASH}" ]; then \
        echo "ERROR: PI_SUBAGENTS_HASH / SELF_COMPACT_HASH are required — run ./build.sh" >&2; \
        exit 1; \
    fi

RUN git clone --depth 1 "${PI_SUBAGENTS_URL}" /tmp/pi-subagents \
    && cd /tmp/pi-subagents \
    && if [ -n "${PI_SUBAGENTS_HASH}" ]; then \
           if [ "$(git rev-parse HEAD)" != "${PI_SUBAGENTS_HASH}" ]; then \
               git fetch --depth 1 origin "${PI_SUBAGENTS_HASH}" \
                   || (echo "ERROR: commit ${PI_SUBAGENTS_HASH} not found" >&2; exit 1); \
               git checkout "${PI_SUBAGENTS_HASH}" \
                   || (echo "ERROR: cannot checkout ${PI_SUBAGENTS_HASH}" >&2; exit 1); \
           fi; \
       fi \
    && git clone --depth 1 "${SELF_COMPACT_URL}" /tmp/self-compact-pi-agent \
    && cd /tmp/self-compact-pi-agent \
    && if [ -n "${SELF_COMPACT_HASH}" ]; then \
           if [ "$(git rev-parse HEAD)" != "${SELF_COMPACT_HASH}" ]; then \
               git fetch --depth 1 origin "${SELF_COMPACT_HASH}" \
                   || (echo "ERROR: commit ${SELF_COMPACT_HASH} not found" >&2; exit 1); \
               git checkout "${SELF_COMPACT_HASH}" \
                   || (echo "ERROR: cannot checkout ${SELF_COMPACT_HASH}" >&2; exit 1); \
           fi; \
       fi \
    && mkdir -p /opt/pi-extensions \
    && cp -a /tmp/pi-subagents /opt/pi-extensions/pi-subagents \
    && cp -a /tmp/self-compact-pi-agent/apps/self-compact /opt/pi-extensions/self-compact \
    && cd /opt/pi-extensions/pi-subagents && npm ci --omit=dev \
    && git -C /tmp/pi-subagents rev-parse HEAD > /opt/pi-extensions/pi-subagents.sha \
    && rm -rf /opt/pi-extensions/pi-subagents/.git \
    && git -C /tmp/self-compact-pi-agent rev-parse HEAD > /opt/pi-extensions/self-compact.sha \
    && chown -R ubuntu:ubuntu /opt/pi-extensions \
    && rm -rf /tmp/pi-subagents /tmp/self-compact-pi-agent

# Upstream extensions baked from the committed lockfile (ADR-0002).
# The lockfile IS the pin: to upgrade an extension, bump the version in
# extensions/extension-lock/package.json, regenerate package-lock.json, and
# rebuild. --ignore-scripts: the published tarballs are prebuilt (verified),
# so no lifecycle scripts run — no network, no compile, deterministic.
# The WHOLE node_modules tree is staged (npm hoists deps to the tree root);
# the entrypoint installs each package directory alongside node_modules
# under ~/.pi/agent/extensions/ so pi auto-discovers the packages and Node
# resolves their hoisted deps by walking up.
COPY extensions/extension-lock /tmp/ext-lock
RUN cd /tmp/ext-lock \
    && npm ci --ignore-scripts \
    && mkdir -p /opt/pi-extensions/npm \
    && cp -a node_modules /opt/pi-extensions/npm/node_modules \
    && jq '{"pi-web-access": .dependencies["pi-web-access"], "pi-hermes-memory": .dependencies["pi-hermes-memory"], "pi-image-slim": .dependencies["pi-image-slim"], "pi-lean-ctx": .dependencies["pi-lean-ctx"]}' package.json > /opt/pi-extensions/npm/manifest.json \
    && rm -rf /tmp/ext-lock

# lean-ctx native binary — pinned GitHub release, sha256-verified. The
# extension and the binary share the same versioning scheme.
ARG LEAN_CTX_BIN_VERSION=v3.12.13
ARG LEAN_CTX_BIN_SHA256=252352ac1515125176e0adb327dbdf998d37ad13a1ed1eadb5830dec4b84ba6e
RUN curl -fsSL -o /tmp/lean-ctx.tar.gz \
        "https://github.com/yvgude/lean-ctx/releases/download/${LEAN_CTX_BIN_VERSION}/lean-ctx-x86_64-unknown-linux-gnu.tar.gz" \
    && echo "${LEAN_CTX_BIN_SHA256}  /tmp/lean-ctx.tar.gz" | sha256sum -c - \
    && mkdir -p /opt/pi-extensions/lean-ctx/bin \
    && tar -xzf /tmp/lean-ctx.tar.gz -C /opt/pi-extensions/lean-ctx/bin \
    && chmod +x /opt/pi-extensions/lean-ctx/bin/lean-ctx \
    && rm -f /tmp/lean-ctx.tar.gz \
    && echo "${LEAN_CTX_BIN_VERSION}" > /opt/pi-extensions/lean-ctx.version

# PhotoCraft — pinned GitHub release, sha256-verified. Headless image
# editor (ArtCraft family): stateless CLI pipelines (`run`/`batch`),
# command discovery (`commands`), and an MCP stdio server (`mcp`). Only the
# static CLI is baked — the desktop `photocraft` binary needs a display.
ARG PHOTOCRAFT_VERSION=v0.23.1
ARG PHOTOCRAFT_SHA256=4383aef67a07cc370ad250a6ed60015205d3e6c463faf3ff4b0f67b8178ccfc8
RUN curl -fsSL -o /tmp/photocraft.tar.gz \
        "https://github.com/storytold/photocraft/releases/download/${PHOTOCRAFT_VERSION}/photocraft-${PHOTOCRAFT_VERSION#v}-linux-x86_64.tar.gz" \
    && echo "${PHOTOCRAFT_SHA256}  /tmp/photocraft.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/photocraft.tar.gz -C /tmp \
    && mkdir -p /opt/photocraft/bin \
    && cp -a "/tmp/photocraft-${PHOTOCRAFT_VERSION#v}-linux-x86_64/bin/photocraft-cli" /opt/photocraft/bin/ \
    && cp -a "/tmp/photocraft-${PHOTOCRAFT_VERSION#v}-linux-x86_64/share/doc" /opt/photocraft/doc \
    && chmod +x /opt/photocraft/bin/photocraft-cli \
    && rm -rf /tmp/photocraft.tar.gz "/tmp/photocraft-${PHOTOCRAFT_VERSION#v}-linux-x86_64" \
    && echo "${PHOTOCRAFT_VERSION}" > /opt/photocraft.version

# PdfCraft — pinned GitHub release, sha256-verified. Headless PDF workbench
# (ArtCraft family): tool discovery (`tools`), one-shot runs (`run` with
# key=value args, JSON `--script`, `--root` scoping), and an MCP stdio
# server (`mcp --root`). Same layout as PhotoCraft; only the CLI is baked.
ARG PDFCRAFT_VERSION=v0.23.2
ARG PDFCRAFT_SHA256=82285d45bd9ca450ac4531328d45bb25f1a6063ce9a8ef3e80ca76578ea4857e
RUN curl -fsSL -o /tmp/pdfcraft.tar.gz \
        "https://github.com/storytold/pdfcraft/releases/download/${PDFCRAFT_VERSION}/pdfcraft-${PDFCRAFT_VERSION#v}-linux-x86_64.tar.gz" \
    && echo "${PDFCRAFT_SHA256}  /tmp/pdfcraft.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/pdfcraft.tar.gz -C /tmp \
    && mkdir -p /opt/pdfcraft/bin \
    && cp -a "/tmp/pdfcraft-${PDFCRAFT_VERSION#v}-linux-x86_64/bin/pdfcraft-cli" /opt/pdfcraft/bin/ \
    && cp -a "/tmp/pdfcraft-${PDFCRAFT_VERSION#v}-linux-x86_64/share/doc" /opt/pdfcraft/doc \
    && chmod +x /opt/pdfcraft/bin/pdfcraft-cli \
    && rm -rf /tmp/pdfcraft.tar.gz "/tmp/pdfcraft-${PDFCRAFT_VERSION#v}-linux-x86_64" \
    && echo "${PDFCRAFT_VERSION}" > /opt/pdfcraft.version

# tdd-ledger — vendored in this repo (no upstream; the repo is the source
# of truth). Provenance = this repo's own commit.
COPY extensions/tdd-ledger /opt/pi-extensions/tdd-ledger
ARG TDD_LEDGER_SHA=
RUN if [ -n "${TDD_LEDGER_SHA}" ]; then \
        echo "${TDD_LEDGER_SHA}" > /opt/pi-extensions/tdd-ledger.sha; \
    fi

# ── Baked skills (ADR-0003) ─────────────────────────────────────────────────
# Skills are prompt artifacts (a SKILL.md directory), staged into
# /opt/pi-skills/ and installed into ~/.pi/agent/skills/ by the entrypoint
# on every start. Two sources:
#   mattpocock/skills — third-party, git-SHA-pinned; extracted per
#                       skills-manifest.txt. The manifest is a curated
#                       dependency closure; a listed path missing at the
#                       pinned SHA FAILS the build (no silently degraded
#                       images — same fail-fast as the empty-SHA check
#                       above).
#   skills/           — first-party, in this repo (like
#                       extensions/tdd-ledger); copied as-is, pinned to
#                       this repo's own commit.
ARG MATT_SKILLS_URL=https://github.com/mattpocock/skills
ARG MATT_SKILLS_HASH=

RUN if [ -z "${MATT_SKILLS_HASH}" ]; then \
        echo "ERROR: MATT_SKILLS_HASH is required — run ./build.sh" >&2; \
        exit 1; \
    fi

COPY skills-manifest.txt /tmp/skills-manifest.txt
RUN git clone --depth 1 "${MATT_SKILLS_URL}" /tmp/matt-skills \
    && cd /tmp/matt-skills \
    && if [ "$(git rev-parse HEAD)" != "${MATT_SKILLS_HASH}" ]; then \
           git fetch --depth 1 origin "${MATT_SKILLS_HASH}" \
               || (echo "ERROR: commit ${MATT_SKILLS_HASH} not found"; exit 1); \
           git checkout "${MATT_SKILLS_HASH}" \
               || (echo "ERROR: cannot checkout ${MATT_SKILLS_HASH}"; exit 1); \
       fi \
    && mkdir -p /opt/pi-skills/mattpocock \
    && while IFS= read -r skill; do \
           case "$skill" in \#*|'') continue ;; esac; \
           src="/tmp/matt-skills/skills/$skill"; \
           if [ ! -f "$src/SKILL.md" ]; then \
               echo "ERROR: skill '$skill' not found in matt-skills @ ${MATT_SKILLS_HASH}" >&2; \
               echo "       pin MATT_SKILLS_HASH to a prior tip, or update skills-manifest.txt" >&2; \
               exit 1; \
           fi; \
           name="$(basename "$skill")"; \
           if [ -e "/opt/pi-skills/mattpocock/$name" ]; then \
               echo "ERROR: skill name collision in manifest: '$name'" >&2; \
               exit 1; \
           fi; \
           cp -a "$src" "/opt/pi-skills/mattpocock/$name"; \
       done < /tmp/skills-manifest.txt \
    && git -C /tmp/matt-skills rev-parse HEAD > /opt/pi-skills/mattpocock.sha \
    && rm -rf /tmp/matt-skills /tmp/skills-manifest.txt

# ── AI-DLC workflow rules (awslabs/aidlc-workflows, git-SHA pinned) ─────
# v1 is pure markdown: aws-aidlc-rules/core-workflow.md (the workflow) +
# aws-aidlc-rule-details/ (the per-phase rule files). Baked to
# /opt/aidlc-rules/ for the first-party aidlc-setup skill, which copies them
# into a repo (.aidlc-rule-details/ + a pointer in AGENTS.md). No
# entrypoint install — nothing is copied to ~/.pi.
ARG AIDLC_URL=https://github.com/awslabs/aidlc-workflows
ARG AIDLC_HASH=

RUN if [ -z "${AIDLC_HASH}" ]; then \
        echo "ERROR: AIDLC_HASH is required — run ./build.sh" >&2; \
        exit 1; \
    fi

RUN git clone --depth 1 "${AIDLC_URL}" /tmp/aidlc \
    && cd /tmp/aidlc \
    && if [ "$(git rev-parse HEAD)" != "${AIDLC_HASH}" ]; then \
           git fetch --depth 1 origin "${AIDLC_HASH}" \
               || (echo "ERROR: commit ${AIDLC_HASH} not found" >&2; exit 1); \
           git checkout "${AIDLC_HASH}" \
               || (echo "ERROR: cannot checkout ${AIDLC_HASH}" >&2; exit 1); \
       fi \
    && mkdir -p /opt/aidlc-rules \
    && cp -a /tmp/aidlc/aidlc-rules/aws-aidlc-rules \
            /tmp/aidlc/aidlc-rules/aws-aidlc-rule-details \
            /tmp/aidlc/aidlc-rules/VERSION /opt/aidlc-rules/ \
    && git -C /tmp/aidlc rev-parse HEAD > /opt/aidlc-rules.sha \
    && rm -rf /tmp/aidlc

# First-party skills: vendored in this repo (same pattern as tdd-ledger),
# pinned to this repo's own commit — no build arg needed.
COPY skills /opt/pi-skills/local

# Model profiles: config-as-code for the setup-models skill (local.json =
# llama-swap, commercial.json = GitHub Copilot). Pinned to this repo's own
# commit like the skills.
COPY profiles /opt/profiles

# Baked docs: this repo's docs/ (ADRs, agent conventions, integration spec),
# pinned to this repo's own commit — the rationale is readable from any
# session, not just when the pi-docker repo is mounted.
COPY docs /opt/docs
RUN if [ -n "${TDD_LEDGER_SHA}" ]; then \
        echo "${TDD_LEDGER_SHA}" > /opt/docs.sha; \
    fi

# Chown the paths staged in this section (the fork block above chowned its own).
RUN chown -R ubuntu:ubuntu /opt/pi-extensions/npm /opt/pi-extensions/lean-ctx \
    /opt/pi-extensions/tdd-ledger /opt/pi-extensions/lean-ctx.version \
    /opt/photocraft /opt/photocraft.version /opt/pdfcraft /opt/pdfcraft.version \
    /opt/pi-skills /opt/profiles /opt/docs /opt/aidlc-rules /opt/aidlc-rules.sha

# The state volume mounts at ~/.pi (see pi.sh / pi.ps1). Create the directory
# in the image, owned by ubuntu, so that on first use Docker initializes the
# (empty) named volume with ubuntu ownership. Without this, Docker creates the
# mount point root-owned and the entrypoint (running as ubuntu) cannot mkdir
# ~/.pi/agent → "Permission denied" on first run.
RUN mkdir -p /home/ubuntu/.pi && chown -R ubuntu:ubuntu /home/ubuntu/.pi

USER ubuntu

# Apply the git identity as the ubuntu user (writes /home/ubuntu/.gitconfig).
# Identity only — no credentials; push/pull are done manually on the host.
RUN if [ -n "${GIT_USER_NAME}" ] && [ -n "${GIT_USER_EMAIL}" ]; then \
        HOME=/home/ubuntu git config --global user.name "${GIT_USER_NAME}" \
        && HOME=/home/ubuntu git config --global user.email "${GIT_USER_EMAIL}" \
        && HOME=/home/ubuntu git config --global --list; \
    else \
        echo "GIT_USER_NAME / GIT_USER_EMAIL not set — skipping git identity"; \
    fi

# Copy the startup script outside of ~/.pi/ so it survives the host volume
# mount (the host mount overwrites ~/.pi/ at runtime). An empty context file
# would bake silently and fail at container start with a cryptic
# "exec format error" — refuse the build instead.
COPY --chown=ubuntu:ubuntu entrypoint.sh /home/ubuntu/entrypoint.sh
RUN test -s /home/ubuntu/entrypoint.sh || \
    (echo "ERROR: entrypoint.sh is empty in the build context" >&2; exit 1)
# Context thresholds for the self-compact extension, applied to every Pi process in the
# container (parent sessions AND pi-subagents children). Precedence: --compact-* CLI flag > env > shipped default.
# Baked at build time: pass --build-arg SELF_COMPACT_* to override (./build.sh forwards the
# same-named .env / shell vars). Defaults: soft 50% / warning 70% / forced 85%
# (warning + 15% buffer) of the active model's context window.
ARG SELF_COMPACT_SOFT_AT="50%"
ARG SELF_COMPACT_AT="70%"
ARG SELF_COMPACT_BUFFER="15%"
ENV SELF_COMPACT_SOFT_AT="${SELF_COMPACT_SOFT_AT}" \
    SELF_COMPACT_AT="${SELF_COMPACT_AT}" \
    SELF_COMPACT_BUFFER="${SELF_COMPACT_BUFFER}"

ENTRYPOINT ["/home/ubuntu/entrypoint.sh"]
