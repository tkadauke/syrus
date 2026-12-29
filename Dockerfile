# syntax=docker/dockerfile:1
# check=error=true

# This Dockerfile is designed for production, not development. Use with Kamal or build'n'run by hand:
# docker build -t syrus .
# docker run -d -p 80:80 -e RAILS_MASTER_KEY=<value from config/master.key> --name syrus syrus

# For a containerized dev environment, see Dev Containers: https://guides.rubyonrails.org/getting_started_with_devcontainer.html

# Make sure RUBY_VERSION matches the Ruby version in .ruby-version
ARG RUBY_VERSION=3.4.10

# The image worker-dev is built on. Locally it is the in-file `worker-deps`
# stage; bin/deploy points it at a prebuilt toolchain image tagged by a digest
# of that stage's Dockerfile text, so a code deploy rebuilds and ships only
# the code layers on top (see lib/deploy/images.rb).
ARG WORKER_DEPS_IMAGE=worker-deps
FROM docker.io/library/ruby:$RUBY_VERSION-slim-trixie AS base

# Connect published images to the source repo. GHCR reads this label to link a
# newly-published package to the repository, which (a) lets the release
# workflow's built-in GITHUB_TOKEN push it with no PAT — the package is
# auto-connected on first CI publish — and (b) makes the package page link back
# here. Inherited by every `FROM base` stage, including the published worker-dev
# image. See docs/releasing.md.
LABEL org.opencontainers.image.source="https://github.com/tkadauke/syrus"

# Rails app lives here
WORKDIR /rails

# Install base packages. Notes specific to Syrus:
#   - `git` is needed at *runtime*, not just build, because the worker
#     shells out to it for every clone / commit / push.
#   - `nodejs` + `npm` are required to install the npm-packaged agent CLIs,
#     which the agent worker spawns per Run via AgentInvocation. Muse Code is
#     installed in a shared runtime stage because the web process also runs
#     its credential probe.
#   - `gnupg` and `ca-certificates` are needed for NodeSource's apt repo.
#   - `ffmpeg` extracts still frames from walkthrough videos at the
#     timestamps Gemini flags, so the analysis chat turn can illustrate each
#     issue (VideoWalkthroughFrameExtractor).
#   - `pigz` is a multi-threaded gzip the worker prefers (at compression
#     level 1) when streaming prepared-workspace archives to object storage
#     (PreparedWorkspaceArchive); it falls back to plain `gzip -1` when
#     absent, so this is a speed optimization, not a hard dependency.
ARG NODE_MAJOR=22
ARG NODESOURCE_GPG_FINGERPRINT=6F71F525282841EEDAF851B42F59B5F99B1BE0B4
ARG CLAUDE_CODE_VERSION=2.1.337
ARG CODEX_CLI_VERSION=0.174.0
ARG ANTIGRAVITY_CLI_VERSION=1.2.1
ARG ANTIGRAVITY_CLI_BUILD=5123043593420800
ARG ANTIGRAVITY_CLI_LINUX_AMD64_SHA512=0629fe69e6949b35707935ef35da016074ea29a5d989a05f740713e0a9e927bf52ff1eada0204d3338779a469c938b6b7c5c44de2d296e5e8db255d26568de38
ARG ANTIGRAVITY_CLI_LINUX_ARM64_SHA512=f6dd6057a82dcbc4ab0878d99c4b84cfc45c3e2f12647eaf435322ecdd18d0190620bca943185f542431b93f34f5ea19cf84e8fdb902e64529e110bfa0a5a46f
ARG TRIVY_VERSION=0.76.2
ARG TRIVY_LINUX_AMD64_SHA256=bc0fc726e017b8927a62b2d3531d7a84ee01769daf5c99ed866dced54089fdbf
ARG TRIVY_LINUX_ARM64_SHA256=ab9d51f86e6a5fb936f605faff6b593ac51bc378fff4d3e8b9d58358b9c367c3
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    set -eu; \
    apt-get update -qq && \
    apt-get install --no-install-recommends -y \
      ca-certificates curl default-mysql-client ffmpeg git gnupg libjemalloc2 libvips pigz && \
    ln -s /usr/lib/$(uname -m)-linux-gnu/libjemalloc.so.2 /usr/local/lib/libjemalloc.so && \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key -o /tmp/nodesource.key && \
    test "$(gpg --show-keys --with-colons /tmp/nodesource.key | awk -F: '$1 == "fpr" { print $10; exit }')" = "${NODESOURCE_GPG_FINGERPRINT}" && \
    gpg --dearmor -o /usr/share/keyrings/nodesource.gpg /tmp/nodesource.key && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${NODE_MAJOR}.x nodistro main" > /etc/apt/sources.list.d/nodesource.list && \
    rm -f /tmp/nodesource.key && \
    apt-get update -qq && \
    apt-get install --no-install-recommends -y nodejs && \
    npm install -g @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION} @openai/codex@${CODEX_CLI_VERSION} && \
    case "$(dpkg --print-architecture)" in \
      amd64) antigravity_dir=x64; antigravity_arch=x64; antigravity_sha512="${ANTIGRAVITY_CLI_LINUX_AMD64_SHA512}" ;; \
      arm64) antigravity_dir=arm; antigravity_arch=arm64; antigravity_sha512="${ANTIGRAVITY_CLI_LINUX_ARM64_SHA512}" ;; \
      *) echo "unsupported architecture for Antigravity CLI: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac && \
    antigravity_tarball="/tmp/antigravity-cli.tar.gz" && \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o "${antigravity_tarball}" \
      "https://storage.googleapis.com/antigravity-public/antigravity-cli/${ANTIGRAVITY_CLI_VERSION}-${ANTIGRAVITY_CLI_BUILD}/linux-${antigravity_dir}/cli_linux_${antigravity_arch}.tar.gz" && \
    echo "${antigravity_sha512}  ${antigravity_tarball}" | sha512sum -c - && \
    tar -xzf "${antigravity_tarball}" -C /tmp antigravity && \
    install -m 0755 /tmp/antigravity /usr/local/bin/agy && \
    rm -f "${antigravity_tarball}" /tmp/antigravity && \
    case "$(dpkg --print-architecture)" in \
      amd64) trivy_arch=64bit; trivy_sha256="${TRIVY_LINUX_AMD64_SHA256}" ;; \
      arm64) trivy_arch=ARM64; trivy_sha256="${TRIVY_LINUX_ARM64_SHA256}" ;; \
      *) echo "unsupported architecture for Trivy: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac && \
    trivy_tarball=/tmp/trivy.tar.gz && \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o "${trivy_tarball}" "https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_VERSION}/trivy_${TRIVY_VERSION}_Linux-${trivy_arch}.tar.gz" && \
    echo "${trivy_sha256}  ${trivy_tarball}" | sha256sum -c - && \
    tar -xzf "${trivy_tarball}" -C /usr/local/bin trivy && \
    rm -f "${trivy_tarball}" && \
    npm cache clean --force && \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*

# Set production environment variables and enable jemalloc for reduced memory usage and latency.
# BUNDLE_WITHOUT excludes both groups so test-only gems (capybara, vcr,
# webmock, selenium-webdriver, rspec-rails, brakeman) don't ship in the
# image. Single colon-separated string per Bundler's docs.
ENV RAILS_ENV="production" \
    BUNDLE_DEPLOYMENT="1" \
    BUNDLE_PATH="/usr/local/bundle" \
    BUNDLE_WITHOUT="development:test" \
    LD_PRELOAD="/usr/local/lib/libjemalloc.so" \
    RAILS_LOG_TO_STDOUT="1"

# rails user lives in `base` (not just in `app`) so other stages
# downstream of base — `worker-deps` and `worker-dev` — can also
# switch to it without re-running useradd. The build stage stays
# root for gem install.
RUN groupadd --system --gid 1000 rails && \
    useradd rails --uid 1000 --gid 1000 --create-home --shell /bin/bash && \
    mkdir -p /home/rails/.syrus && \
    chown 1000:1000 /home/rails/.syrus

# Muse agent runs execute on workers, while the Credentials UI tests Muse keys
# synchronously in the web process. Keep one checksum-pinned installation as a
# shared parent of both runtime images without pulling worker tooling into app.
FROM base AS muse-runtime

ARG MUSE_LAUNCHER_URL=https://api.meta.ai/muse-launcher.sh
ARG MUSE_LAUNCHER_SHA256=ffb95b823e2a71f49ce98f9ddcb7cd7c731b77615aae9f5f253819c69453079f
ARG MUSE_VERSION=1.4.9-R6297.1
ARG MUSE_LINUX_AMD64_SHA256=a228010021276e112aa8422eb56ae82c0375405701950f6529bed4c9fe8abe05
ARG MUSE_LINUX_ARM64_SHA256=d64c61f4357b246fb46ab4f01332b36066bb4ac17541a88f520680354a32e06a
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
      amd64) muse_arch=x86; muse_sha256="$MUSE_LINUX_AMD64_SHA256" ;; \
      arm64) muse_arch=aarch64; muse_sha256="$MUSE_LINUX_ARM64_SHA256" ;; \
      *) echo "unsupported architecture for Muse: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac; \
    mkdir -p /opt/muse/bin; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 "$MUSE_LAUNCHER_URL" -o /opt/muse/bin/muse; \
    echo "$MUSE_LAUNCHER_SHA256  /opt/muse/bin/muse" | sha256sum -c -; \
    muse_binary="/opt/muse/bin/muse-bin-${MUSE_VERSION}"; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 "https://lookaside.facebook.com/lookaside/muse/download/?channel=muse&version=${MUSE_VERSION}&file=muse-${muse_arch}-linux" -o "$muse_binary"; \
    echo "$muse_sha256  $muse_binary" | sha256sum -c -; \
    chmod 0755 /opt/muse/bin/muse "$muse_binary"; \
    printf '%s\n' "$MUSE_VERSION" > /opt/muse/bin/.muse-version; \
    MUSE_NO_AUTO_UPDATE=1 /opt/muse/bin/muse --version

ENV PATH="/opt/muse/bin:${PATH}" \
    MUSE_NO_AUTO_UPDATE="1"

# Throw-away build stage to reduce size of final image
FROM base AS build

# Install packages needed to build gems
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential default-libmysqlclient-dev git libvips libyaml-dev pkg-config && \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*

# Install application gems
COPY vendor/* ./vendor/
COPY Gemfile Gemfile.lock ./

RUN bundle install && \
    rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git && \
    # -j 1 disable parallel compilation to avoid a QEMU bug: https://github.com/rails/bootsnap/issues/495
    bundle exec bootsnap precompile -j 1 --gemfile

# Install JavaScript dependencies for the React SPA build. node_modules
# is removed before the final image copy; the runtime image only needs
# the compiled assets in app/assets/builds.
COPY package.json package-lock.json ./
# npm's optional-dependency resolution (npm/cli#4828) intermittently leaves the
# platform-specific native binding uninstalled, and nothing notices: the tree
# looks complete, and the failure only surfaces two layers later when
# `vite build` dereferences rolldown's binding and dies in a four-deep require
# chain that names a dozen files and no cause. A cached layer carries that
# state forward invisibly, so a build can fail on a tree that was poisoned by
# some earlier run.
#
# Importing rolldown is exactly what Vite does, so it is the authoritative
# check, and it belongs here -- at the layer that is actually wrong, where the
# message says so. One reinstall is allowed, because a fresh `npm ci` resolves
# the binding correctly; a second failure is real and stops the build.
RUN npm ci && \
    if ! node --input-type=module -e 'await import("rolldown")' >/dev/null 2>&1; then \
      echo "npm ci left rolldown's native binding uninstalled (npm/cli#4828); reinstalling node_modules" >&2; \
      rm -rf node_modules && npm ci; \
      node --input-type=module -e 'await import("rolldown")'; \
    fi

# Copy application code
COPY plugins/ ./plugins/
COPY . .

# Build the React SPA bundle into app/assets/builds for Propshaft. Jemalloc is
# a runtime Ruby optimization, but Node/Vite native bundler code has crashed
# under it on Linux/arm64 during chunk rendering.
RUN env -u LD_PRELOAD VITE_BUILD_SOURCEMAP=false npm run build

# Precompile bootsnap code for faster boot times.
# -j 1 disable parallel compilation to avoid a QEMU bug: https://github.com/rails/bootsnap/issues/495
RUN bundle exec bootsnap precompile -j 1 app/ lib/

# Precompiling assets for production without requiring runtime secrets.
# These values remain runtime-owned; precompile only needs syntactically valid
# placeholders while Rails initializes production services.
RUN SYRUS_APP_HOST=syrus.invalid \
    S3_ACCESS_KEY_ID=dummy \
    S3_SECRET_ACCESS_KEY=dummy \
    S3_BUCKET=syrus-build-assets \
    S3_ENDPOINT=http://127.0.0.1:9000 \
    SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile && \
    rm -rf node_modules

# Build the same Go CLI shipped by bin/release-cli. Keep this in its own
# source-thin stage so Go module downloads cache independently from Rails and
# asset changes, and so the final app/worker images receive only the static
# binary.
FROM docker.io/library/golang:1.26.5-bookworm AS cli-build

WORKDIR /src

ARG SYRUS_VERSION="latest"

COPY cli/go.mod cli/go.sum ./cli/
COPY plugins/credential_store/cli/go.mod ./plugins/credential_store/cli/

RUN --mount=type=cache,target=/go/pkg/mod \
    cd cli && GOWORK=off go mod download

COPY cli/ ./cli/
COPY plugins/credential_store/cli/ ./plugins/credential_store/cli/

ARG TARGETOS
ARG TARGETARCH
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    set -eu; \
    target_os="${TARGETOS:-linux}"; \
    target_arch="${TARGETARCH:-$(go env GOARCH)}"; \
    cd cli; \
    env GOWORK=off CGO_ENABLED=0 GOOS="$target_os" GOARCH="$target_arch" \
      go build -trimpath -ldflags="-s -w -X github.com/tkadauke/syrus/cli/cmd.cliReleaseVersion=${SYRUS_VERSION:-latest}" -o /usr/local/bin/syrus .; \
    cd ../plugins/credential_store/cli; \
    env GOWORK=off CGO_ENABLED=0 GOOS="$target_os" GOARCH="$target_arch" \
      go build -trimpath -ldflags="-s -w" -o /usr/local/bin/syrus-credential ./cmd/syrus-credential; \
    cp /usr/local/bin/syrus-credential /usr/local/bin/syrus-credential_store

# Final stage for app image
FROM muse-runtime AS app

# rails user already created in `base`; just switch to it.
USER 1000:1000

# Copy built artifacts: gems, application
COPY --chown=root:root --from=cli-build /usr/local/bin/syrus /usr/local/bin/syrus
COPY --chown=root:root --from=cli-build /usr/local/bin/syrus-credential /usr/local/bin/syrus-credential
COPY --chown=root:root --from=cli-build /usr/local/bin/syrus-credential_store /usr/local/bin/syrus-credential_store
RUN /usr/local/bin/syrus --help >/dev/null
COPY --chown=rails:rails --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --chown=rails:rails --from=build /rails /rails

# Bake the git SHA the image was built from. .git/ is excluded via
# .dockerignore so the running container can't compute it itself —
# bin/deploy passes --build-arg GIT_SHA=$(git rev-parse --short HEAD).
# Placed late so re-baking the SHA doesn't bust the asset/gem cache.
ARG GIT_SHA=unknown
ENV GIT_SHA=$GIT_SHA

# Bake the release version too (bin/publish-image X.Y.Z passes it through
# the shared build helpers). Empty for dev/deploy builds — the bootstrap
# payload then omits it and the UI falls back to the git SHA.
ARG SYRUS_VERSION=""
ENV SYRUS_VERSION=$SYRUS_VERSION
ARG SYRUS_VERSION_DESCRIPTION=""
ENV SYRUS_VERSION_DESCRIPTION=$SYRUS_VERSION_DESCRIPTION

# And the build timestamp (UTC ISO-8601), so the UI's BuildBadge can show
# WHEN this image was built — the fastest way to see which part of a
# diverged app/backend pair is older. Passed by bin/publish-image and
# bin/build-local-image; empty for bin/deploy / compose-up builds.
ARG SYRUS_BUILT_AT=""
ENV SYRUS_BUILT_AT=$SYRUS_BUILT_AT

# Entrypoint prepares the database.
ENTRYPOINT ["/rails/bin/docker-entrypoint"]

# Start server via Thruster by default, this can be overwritten at runtime
EXPOSE 80
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 CMD if [ -n "$SYRUS_ROLE" ] && [ "$SYRUS_ROLE" != "web" ]; then exit 0; fi; curl -fsS http://127.0.0.1/readyz >/dev/null || exit 1
CMD ["./bin/thrust", "./bin/rails", "server"]

# Plugin SDK runner. The production app intentionally excludes test gems;
# this companion target keeps RSpec and the test database schema while sharing
# the exact application build and public plugin host surface of the release.
FROM build AS plugin-test

ARG SYRUS_VERSION=""
ENV SYRUS_VERSION=$SYRUS_VERSION \
    RAILS_ENV="test" \
    BUNDLE_WITHOUT="development"

# The production bundle deliberately omits RSpec. Install only the test group
# in this explicit SDK image; it is never used by web or worker deployments.
RUN bundle install && \
    rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git && \
    chmod 0755 /rails/bin/plugin-test && mkdir -p /plugins && chmod 0777 /plugins
ENTRYPOINT ["/rails/bin/plugin-test"]
CMD ["/plugins/plugin"]




# ============================================================================
# Runtime cache stages — pre-compiled language runtimes for the worker.
#
# Ruby installs mise's PRECOMPILED binaries (MISE_RUBY_COMPILE=0), which cuts
# this stage from ~13 min (compiling 3.2.3 + 3.3.11 from source) to seconds.
# The prebuilt binaries are glibc-2.36-compatible — verified running on
# bookworm-slim, amd64 and arm64, with their own bundled OpenSSL/libyaml — and
# mise makes precompiled the default in 2026.8.0 anyway. The apt build deps in
# runtime-base stay: `bundle install` still compiles native gems against them.
# Python still compiles from source (~3 min). Keep each language family in its
# own stage so changing Go/Node/Python pins cannot invalidate the Ruby cache.
#
# Cross-builder cache sharing (e.g. CI on fresh runners) needs `--cache-from
# type=registry,ref=ghcr.io/tkadauke/syrus:cache` plus a matching `--cache-to`.
# The Dockerfile structure is what makes that effective.
# ============================================================================
FROM docker.io/library/debian:bookworm-slim AS runtime-base

ENV DEBIAN_FRONTEND=noninteractive \
    MISE_DATA_DIR=/opt/mise \
    MISE_GLOBAL_CONFIG_FILE=/opt/mise/config.toml

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update -qq && \
    apt-get install --no-install-recommends -y \
      ca-certificates curl \
      build-essential pkg-config \
      libffi-dev libssl-dev libyaml-dev \
      libxml2-dev libxslt-dev \
      zlib1g-dev libreadline-dev && \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*

# Pinned: unpinned installs broke when mise v2026.7.0 moved to a glibc 2.39
# baseline — newer than bookworm's 2.36 — so every cold rebuild of this stage
# started failing with `GLIBC_2.39 not found`. v2026.6.14 is the last release
# built against a bookworm-compatible glibc; bump deliberately (test with
# `docker run --rm debian:bookworm-slim` + this install line) rather than
# floating to latest.
ARG MISE_VERSION="v2026.6.14"
ARG MISE_LINUX_AMD64_SHA256=c5bb4546ba2d5154e9c8236e2774bd8289b64c409330ed41cb6d6b8ebc31fb56
ARG MISE_LINUX_ARM64_SHA256=6d71ba01f20bb7cc7bfffac5214e9e788a08fa517c075eb955a5b31dca667ca7
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
      amd64) mise_arch=x64; mise_sha256="$MISE_LINUX_AMD64_SHA256" ;; \
      arm64) mise_arch=arm64; mise_sha256="$MISE_LINUX_ARM64_SHA256" ;; \
      *) echo "unsupported architecture for mise: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac; \
    mise_tarball=/tmp/mise.tar.gz; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 "https://github.com/jdx/mise/releases/download/${MISE_VERSION}/mise-${MISE_VERSION}-linux-${mise_arch}.tar.gz" -o "$mise_tarball"; \
    echo "$mise_sha256  $mise_tarball" | sha256sum -c -; \
    tar -xzf "$mise_tarball" -C /tmp; \
    install -m 0755 "/tmp/mise/bin/mise" /usr/local/bin/mise; \
    rm -rf "$mise_tarball" /tmp/mise

FROM runtime-base AS runtime-ruby-cache

# Exact patch pins keep cache keys stable and make cold rebuilds reproducible.
# 3.4.10 matches Syrus's own .ruby-version; 3.3.11 remains useful for
# agent workspaces targeting the previous maintained Ruby line.
# MISE_RUBY_COMPILE=0 pulls prebuilt binaries instead of compiling (see the
# stage-header note); bump the mise pin deliberately if a prebuilt is missing.
ARG MISE_RUBIES="3.4.10 3.3.11"
RUN MISE_RUBY_COMPILE=0 /usr/local/bin/mise install $(for v in $MISE_RUBIES; do echo ruby@$v; done) && \
    rm -rf /opt/mise/cache /opt/mise/tmp

FROM runtime-base AS runtime-node-cache

# Use explicit majors instead of "lts lts-1" — mise's Node plugin only
# resolves `lts` (current) and named codenames (lts-iron, lts-jod, ...),
# not `lts-1`. Pinning by major (24, 22) gives us current LTS + Syrus's
# own NODE_MAJOR=22 pin, both stable across upstream LTS rotations.
ARG MISE_NODES="24 22"
RUN /usr/local/bin/mise install $(for v in $MISE_NODES; do echo node@$v; done) && \
    rm -rf /opt/mise/cache /opt/mise/tmp

FROM runtime-base AS runtime-python-cache

ARG MISE_PYTHONS="3.11"
RUN /usr/local/bin/mise install $(for v in $MISE_PYTHONS; do echo python@$v; done) && \
    rm -rf /opt/mise/cache /opt/mise/tmp

FROM runtime-base AS runtime-go-cache

ARG MISE_GO_VERSION="1.26.5"
RUN /usr/local/bin/mise install go@$MISE_GO_VERSION && \
    /usr/local/bin/mise use --global go@$MISE_GO_VERSION && \
    /usr/local/bin/mise reshim go && \
    rm -rf /opt/mise/cache /opt/mise/tmp

FROM runtime-base AS runtime-cache

COPY --from=runtime-ruby-cache /opt/mise/ /opt/mise/
COPY --from=runtime-node-cache /opt/mise/ /opt/mise/
COPY --from=runtime-python-cache /opt/mise/ /opt/mise/
COPY --from=runtime-go-cache /opt/mise/ /opt/mise/
RUN /usr/local/bin/mise reshim && \
    rm -rf /opt/mise/cache /opt/mise/tmp


# ============================================================================
# Lean toolchain stage — the theorem prover the formal models in formal/ (and
# each plugins/<name>/formal/) are checked with, for the `formal` grader and
# for agents changing a mirrored method.
#
# The toolchain stays compressed here: 600 MB, against 3 GB unpacked. The
# worker image carries elan's installer and this tarball in /opt/lean, and
# bin/seed-lean-toolchain unpacks them into the node's worker home once per
# toolchain (the Helm chart's seed-lean init container, bin/docker-entrypoint
# under Docker Compose), so graders never download Lean at grade time and
# work with no network at all.
#
# LEAN_TOOLCHAIN must be what formal/lean-toolchain pins (spec/dockerfile_spec.rb
# checks it). A model change that moves the pin without this one still works:
# bin/check-formal then downloads the new toolchain on first use.
# ============================================================================
FROM runtime-base AS lean-toolchain

ARG ELAN_VERSION=v4.5.0
ARG ELAN_LINUX_AMD64_SHA256=797beeb1244d07a6887942f85b32b5c03339c5a69adbb24ffa6ca747eb6bd5e4
ARG ELAN_LINUX_ARM64_SHA256=bcbd317af7c5b6a14c55cbaa601045f4bd2513ec36ae38cc0764bd894e270695
ARG LEAN_TOOLCHAIN=leanprover/lean4:v4.36.0
ARG LEAN_LINUX_AMD64_SHA256=2b7ab1ed8b92d2e6abfaf41344823b510064dbc9c0260cac73eb496ab2dea6eb
ARG LEAN_LINUX_ARM64_SHA256=35471998152191ef809418ce5bf61f8fc5f209e5e3be05b48bdc4949fdb3e726
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
      amd64) elan_arch=x86_64; elan_sha256="$ELAN_LINUX_AMD64_SHA256"; lean_suffix=linux; lean_sha256="$LEAN_LINUX_AMD64_SHA256" ;; \
      arm64) elan_arch=aarch64; elan_sha256="$ELAN_LINUX_ARM64_SHA256"; lean_suffix=linux_aarch64; lean_sha256="$LEAN_LINUX_ARM64_SHA256" ;; \
      *) echo "unsupported architecture for Lean: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac; \
    lean_version="${LEAN_TOOLCHAIN##*:v}"; \
    mkdir -p /opt/lean; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 "https://github.com/leanprover/elan/releases/download/${ELAN_VERSION}/elan-${elan_arch}-unknown-linux-gnu.tar.gz" -o /tmp/elan.tar.gz; \
    echo "$elan_sha256  /tmp/elan.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/elan.tar.gz -C /opt/lean elan-init; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 "https://github.com/leanprover/lean4/releases/download/v${lean_version}/lean-${lean_version}-${lean_suffix}.tar.zst" -o /opt/lean/lean-toolchain.tar.zst; \
    echo "$lean_sha256  /opt/lean/lean-toolchain.tar.zst" | sha256sum -c -; \
    printf '%s\n' "$LEAN_TOOLCHAIN" > /opt/lean/toolchain; \
    chmod -R a+rX /opt/lean; \
    rm -f /tmp/elan.tar.gz

# ============================================================================
# Worker deps stage — generalist tooling so the in-pod claude-code agent
# can verify its changes against arbitrary external repos (run tests,
# build assets, etc). Only the worker pod
# uses this variant. Web pod stays on the lean `app` stage.
#
# Critically, this stage is `FROM muse-runtime`, NOT `FROM app`. The shared
# parent adds only the Muse CLI required by both web credential probes and
# worker agent runs. The heavy apt
# install + mise copy + npm/pip install layers live ABOVE the rails-code
# COPY (which happens later in `worker-dev`). Result: changing Rails
# code only invalidates the rails-copy layer in `worker-dev`, not the
# heavy stuff here. Cache-from across builds works against this stage's
# stable hash regardless of commit-to-commit code churn.
# ============================================================================
FROM muse-runtime AS worker-deps

USER root

ARG POETRY_VERSION=2.4.1
ARG UV_VERSION=0.12.3
ARG YARN_VERSION=1.22.22
ARG PNPM_VERSION=12.16.1
ARG PIP_VERSION=26.2.1
ARG MISE_GO_VERSION="1.26.5"
ARG MULL_LLVM_VERSION=18
ARG MULL_APT_GPG_FINGERPRINT=6975C1E8A078A727081F4B7541DB35380DE6BD6F


# Native build deps + DB clients (no servers) + CLI tooling. Each tool
# justified by agent use; ripgrep+fd in particular speed
# up the agent dramatically when exploring code. The lib*-dev deps are
# kept here too (not just runtime-cache) so on-demand `mise install`
# of a non-default version inside the worker pod still has them.
#
# C++ / CMake / Qt 6 / Xvfb are included so repos like tkadauke/raytracer
# can run `cmake --preset release && ctest` inside `.syrus.yml` graders
# without sudo apt-get in `prepare:` (the worker runs as uid 1000 with
# no sudo capability). Standard workers include gh. Authenticated agent
# operations require the confirmed, run-scoped GitHub broker.
#
# Mull is included here rather than split to a separate worker capability
# image because the recurring mutation-testing task is still scheduled on the
# normal Linux worker pool. Keep the Mull package and clang package on the
# same LLVM major; mismatches fail when Mull loads the compiler plugin.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    set -eu; \
    apt-get update -qq && \
    apt-get install --no-install-recommends -y \
      build-essential clang clang-${MULL_LLVM_VERSION} clang-format clang-tidy pkg-config \
      libffi-dev libssl-dev libyaml-dev \
      libxml2-dev libxslt-dev \
      zlib1g-dev libreadline-dev \
      default-libmysqlclient-dev libpq-dev libsqlite3-dev \
      libbenchmark-dev libgtest-dev libxkbcommon-dev libxkbcommon-x11-dev \
      sqlite3 postgresql-client default-mysql-client \
      wget unzip zstd openssh-client jq gh ripgrep fd-find less vim \
      python3 python3-pip python3-venv \
      cmake ninja-build \
      qt6-base-dev qt6-declarative-dev libgl1-mesa-dev xvfb xauth \
      doxygen graphviz lcov gcovr \
    && gh --version \
    && rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*

# Mull comes from the mull-project's own Cloudsmith repository, which is the
# only dependency in this image Syrus does not control the availability of. It
# is installed in a step of its own, after the Debian packages above, and that
# step is allowed to fail.
#
# Both halves of that matter. A third-party apt source breaks `apt-get update`
# for *every* source, so leaving it configured alongside the Debian packages
# meant an outage there took the whole toolchain -- clang, cmake, Qt6, the
# MySQL client -- down with it. And mutation testing is one optional grader
# capability: a deploy carrying 33 commits should not be blocked because
# somebody else's package host is rate-limited. That is not hypothetical. This
# layer failed a production deploy with `402 Payment Required` from Cloudsmith,
# a quota on an account Syrus has no relationship with.
#
# The failure is loud and the absence is detectable: no /usr/local/bin/mull-runner
# and a marker file, so a mutation grader reports a missing tool rather than
# mysteriously different results. The repository source is removed on failure
# so it cannot poison a later `apt-get update` in this image.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    set -eu; \
    mkdir -p /opt/syrus; \
    install_mull() { \
      . /etc/os-release; \
      curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 https://dl.cloudsmith.io/public/mull-project/mull-stable/gpg.41DB35380DE6BD6F.key -o /tmp/mull.key || return 1; \
      test "$(gpg --show-keys --with-colons /tmp/mull.key | awk -F: '$1 == "fpr" { print $10; exit }')" = "${MULL_APT_GPG_FINGERPRINT}" || return 1; \
      gpg --dearmor -o /usr/share/keyrings/mull-project-mull-stable-archive-keyring.gpg /tmp/mull.key || return 1; \
      rm -f /tmp/mull.key; \
      echo "deb [signed-by=/usr/share/keyrings/mull-project-mull-stable-archive-keyring.gpg] https://dl.cloudsmith.io/public/mull-project/mull-stable/deb/${ID} ${VERSION_CODENAME} main" \
        > /etc/apt/sources.list.d/mull-project-mull-stable.list || return 1; \
      apt-get update -qq -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/mull-project-mull-stable.list -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 || return 1; \
      apt-get install --no-install-recommends -y "mull-${MULL_LLVM_VERSION}" || return 1; \
      ln -sf "/usr/bin/mull-runner-${MULL_LLVM_VERSION}" /usr/local/bin/mull-runner || return 1; \
    }; \
    if install_mull; then \
      echo "mull-${MULL_LLVM_VERSION} installed" > /opt/syrus/mull-status; \
    else \
      echo "WARNING: mull-${MULL_LLVM_VERSION} is unavailable from dl.cloudsmith.io; building without mutation testing support" >&2; \
      echo "unavailable: dl.cloudsmith.io/mull-project refused the package index at build time" > /opt/syrus/mull-status; \
      rm -f /etc/apt/sources.list.d/mull-project-mull-stable.list; \
    fi; \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*


# sccache — transparent remote compiler cache for C/C++ builds .
# Installed as a real binary, then masqueraded onto PATH under the names
# CMake/Make/Meson/Bazel all resolve host compilers by — no per-repo
# .syrus.yml or CMakeLists.txt changes needed. The shim symlinks land in
# /usr/local/bin, which already precedes /usr/bin (where apt puts the real
# gcc/g++/clang/clang++) on this image's default PATH; sccache finds the
# *real* compiler at invocation time by searching PATH with its own
# directory removed, so the shim dir must stay separate from wherever the
# real toolchain lives. Backend config (S3/MinIO bucket, credentials) is
# environment-driven at grader/prepare time — see
# Steps::Prepare::PREP_ENV_FORWARD — and sccache falls back to a local
# per-pod disk cache when SCCACHE_BUCKET is unset, so this is safe to ship
# before the operator provisions a bucket.
ARG SCCACHE_VERSION=0.17.0
ARG SCCACHE_LINUX_AMD64_SHA256=67c4a96dd237c1f518f6b36083f270f9976d516f1e57fce891755ea782e50006
ARG SCCACHE_LINUX_ARM64_SHA256=821a86343191aa1cbab74bd42f9e93c9a63bf85e4742945f40d3ae84193c1c77
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
      amd64) sccache_arch=x86_64-unknown-linux-musl; sccache_sha256="$SCCACHE_LINUX_AMD64_SHA256" ;; \
      arm64) sccache_arch=aarch64-unknown-linux-musl; sccache_sha256="$SCCACHE_LINUX_ARM64_SHA256" ;; \
      *) echo "unsupported architecture for sccache: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac; \
    sccache_dir="sccache-v${SCCACHE_VERSION}-${sccache_arch}"; \
    sccache_tarball="${sccache_dir}.tar.gz"; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o "/tmp/${sccache_tarball}" \
      "https://github.com/mozilla/sccache/releases/download/v${SCCACHE_VERSION}/${sccache_tarball}"; \
    echo "$sccache_sha256  /tmp/${sccache_tarball}" | sha256sum -c -; \
    tar -xzf "/tmp/${sccache_tarball}" -C /tmp; \
    install -m 0755 "/tmp/${sccache_dir}/sccache" /usr/local/bin/sccache; \
    rm -rf "/tmp/${sccache_tarball}" "/tmp/${sccache_dir}"; \
    for name in cc c++ gcc g++ clang clang++; do \
      ln -sf /usr/local/bin/syrus-sccache-compiler "/usr/local/bin/${name}"; \
    done

COPY <<'EOF' /usr/local/bin/syrus-sccache-compiler
#!/bin/sh
name="$(basename "$0")"
case "$name" in
  clang|clang++) real="/usr/bin/${name}-18" ;;
  *) real="/usr/bin/$name" ;;
esac
err="$(mktemp)"

if /usr/local/bin/sccache "$real" "$@" 2>"$err"; then
  rm -f "$err"
  exit 0
fi

status=$?
if grep -Eiq 'server startup failed|cache storage failed|connection refused|timed out|temporary' "$err"; then
  cat "$err" >&2
  echo "[syrus-sccache] sccache unavailable; falling back to $real" >&2
  rm -f "$err"
  exec "$real" "$@"
fi

cat "$err" >&2
rm -f "$err"
exit "$status"
EOF

RUN chmod 0755 /usr/local/bin/syrus-sccache-compiler

# Helm + kubeconform for the Helm chart grader (`bin/helm-chart-check render`
# and spec/deploy/helm_chart_spec.rb). Helm stays on the v3 line the chart is
# developed and Flux-reconciled against. kubeconform validates offline against
# a checksummed copy of the Kubernetes JSON schemas for the kinds the chart
# renders, pinned to the production cluster's minor version at an immutable
# schema-repository commit, so graders never fetch schemas at grade time
# (Deploy::HelmChartEquivalence picks up /opt/kubeconform/schemas when it
# exists). spec/deploy/helm_chart_spec.rb fails when the chart renders a core kind this
# set does not cover.
ARG HELM_VERSION=3.22.1
ARG HELM_LINUX_AMD64_SHA256=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea
ARG HELM_LINUX_ARM64_SHA256=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d
ARG KUBECONFORM_VERSION=0.8.0
ARG KUBECONFORM_LINUX_AMD64_SHA256=9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883
ARG KUBECONFORM_LINUX_ARM64_SHA256=1f53fc8e81258197a35e8603054162a5af1de8c5af13746c71ab680d9534ed87
ARG KUBERNETES_SCHEMA_COMMIT=e62c03bd5a52fd34ff6ac28d083e2a300e0ae7c1
ARG KUBERNETES_SCHEMA_VERSION=v1.35.3
RUN set -eu; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) helm_sha256="$HELM_LINUX_AMD64_SHA256"; kubeconform_sha256="$KUBECONFORM_LINUX_AMD64_SHA256" ;; \
      arm64) helm_sha256="$HELM_LINUX_ARM64_SHA256"; kubeconform_sha256="$KUBECONFORM_LINUX_ARM64_SHA256" ;; \
      *) echo "unsupported architecture for helm: $arch" >&2; exit 1 ;; \
    esac; \
    helm_tarball="helm-v${HELM_VERSION}-linux-${arch}.tar.gz"; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o "/tmp/${helm_tarball}" "https://get.helm.sh/${helm_tarball}"; \
    echo "$helm_sha256  /tmp/${helm_tarball}" | sha256sum -c -; \
    tar -xzf "/tmp/${helm_tarball}" -C /tmp "linux-${arch}/helm"; \
    install -m 0755 "/tmp/linux-${arch}/helm" /usr/local/bin/helm; \
    rm -rf "/tmp/${helm_tarball}" "/tmp/linux-${arch}"; \
    kubeconform_tarball="kubeconform-linux-${arch}.tar.gz"; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o "/tmp/${kubeconform_tarball}" \
      "https://github.com/yannh/kubeconform/releases/download/v${KUBECONFORM_VERSION}/${kubeconform_tarball}"; \
    echo "$kubeconform_sha256  /tmp/${kubeconform_tarball}" | sha256sum -c -; \
    tar -xzf "/tmp/${kubeconform_tarball}" -C /usr/local/bin kubeconform; \
    chmod 0755 /usr/local/bin/kubeconform; \
    rm -f "/tmp/${kubeconform_tarball}"; \
    schema_dir=/opt/kubeconform/schemas; \
    mkdir -p "$schema_dir"; \
    for entry in \
      cronjob-batch-v1:df6e1fe99d94e35944027b7bc4317039f22f49cff40c4eb1dc0b54f02fcf8940 \
      daemonset-apps-v1:d6adf88a0790ee7c51f240b01712aaafc897fd2212633aa76331c2a38c216789 \
      deployment-apps-v1:46dc7cc4bec2c9a62400491e2b8057635afbfa6838999c518f7bea5c621a989b \
      persistentvolumeclaim-v1:6136871ac0337f11a48da5231a2807407c7386967e3432f344141b902f6a538c \
      service-v1:8bf019854daed511e7c174896a898173fa65d88ec5937c687a37303d4cc9351b; do \
      schema="${entry%%:*}"; \
      curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o "${schema_dir}/${schema}.json" \
        "https://raw.githubusercontent.com/yannh/kubernetes-json-schema/${KUBERNETES_SCHEMA_COMMIT}/${KUBERNETES_SCHEMA_VERSION}-standalone-strict/${schema}.json"; \
      echo "${entry#*:}  ${schema_dir}/${schema}.json" | sha256sum -c -; \
    done; \
    chmod -R a+rX /opt/kubeconform; \
    helm version --short; \
    kubeconform -v

# Pull pre-compiled runtimes + the mise binary from the runtime-cache
# stage. This is the layer that previously ran `mise install ...` and
# took ~13 min cold; now it's a fast COPY of artifacts that were
# compiled once and stay cached.
#
# Ownership is set by the COPY itself. A `chown -R` afterwards would be a
# separate layer that rewrites every file it touches, and these two trees are
# 1.6 GB each -- so the chown stored a third full copy of their bytes, 3.2 GB
# of layer that `--chown` produces for free.
COPY --chown=1000:1000 --from=runtime-cache /opt/mise /opt/mise-seed
COPY --chown=1000:1000 --from=runtime-cache /opt/mise /opt/mise
COPY --from=runtime-cache /usr/local/bin/mise /usr/local/bin/mise

# Lean, still compressed; bin/seed-lean-toolchain unpacks it into the worker
# home (see the lean-toolchain stage).
COPY --from=lean-toolchain /opt/lean /opt/lean
# Under Docker Compose a named volume holds the unpacked toolchain here, and a
# new volume takes its owner from this directory.
RUN install -d -o 1000 -g 1000 /home/rails/.elan

# Package managers that don't ship with their default runtime. Python
# tools live in an isolated venv so `poetry` stays executable without
# relying on Debian's PEP-668-protected system site-packages.
RUN npm install -g "yarn@${YARN_VERSION}" "pnpm@${PNPM_VERSION}" && npm cache clean --force && \
    python3 -m venv /opt/python-tools && \
    /opt/python-tools/bin/pip install --no-cache-dir "pip==${PIP_VERSION}" && \
    /opt/python-tools/bin/pip install --no-cache-dir \
      poetry==${POETRY_VERSION} \
      uv==${UV_VERSION} && \
    ln -s /opt/python-tools/bin/poetry /usr/local/bin/poetry && \
    ln -s /opt/python-tools/bin/uv /usr/local/bin/uv

ENV PATH="/opt/python-tools/bin:/opt/mise/shims:${PATH}" \
    MISE_DATA_DIR=/opt/mise \
    MISE_GLOBAL_CONFIG_FILE=/opt/mise/config.toml \
    SYRUS_MISE_GO_VERSION=${MISE_GO_VERSION}

# Headless Chrome + Playwright, for the SyrusBrowser MCP tool set the
# visual_review agent drives against its own in-step preview (127.0.0.1
# only — see SyrusBrowser::LoopbackGuard). Worker-only: the `app` stage
# (web pod) never spawns a browser, so this stays out of that image. This
# must NOT require any change to a target customer repository being cloned
# into the worker — the browser binary lives only here, in Syrus's own
# image. PLAYWRIGHT_BROWSERS_PATH pins the download to a shared,
# world-readable location instead of $HOME/.cache/ms-playwright, since this
# RUN executes as root but the worker container ultimately runs as uid 1000
# (rails). `--with-deps` also apt-installs the system libraries Chromium
# needs (nss, libatk, libgtk, etc.); `@playwright/mcp` is Microsoft's own
# MCP server, bundled as a stdio subprocess rather than hand-rolled —
# SyrusBrowser::McpToolSet spawns it and re-exposes granular tools.
ARG PLAYWRIGHT_VERSION=1.66.1
ARG PLAYWRIGHT_MCP_VERSION=0.0.86
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright
# Do not use BuildKit apt cache mounts here. Playwright's `install --with-deps`
# drives apt internally, and a full/stale cache mount makes apt fail with
# "No space left on device" before it can refresh package lists.
RUN set -eu; \
    cleanup_apt_cache() { rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*; }; \
    cleanup_apt_cache; \
    trap cleanup_apt_cache EXIT; \
    npm install -g "playwright@${PLAYWRIGHT_VERSION}" "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}" && \
    npx --yes "playwright@${PLAYWRIGHT_VERSION}" install --with-deps chromium && \
    mkdir -p /opt/syrus-browser && \
    ln -s "$(find "${PLAYWRIGHT_BROWSERS_PATH}" -path '*/chrome-linux*/chrome' -type f | sort | tail -n 1)" /opt/syrus-browser/chromium && \
    mkdir -p /opt/google/chrome && \
    ln -s /opt/syrus-browser/chromium /opt/google/chrome/chrome && \
    chmod -R a+rX "${PLAYWRIGHT_BROWSERS_PATH}" && \
    chmod a+rx /opt/syrus-browser/chromium && \
    chmod a+rx /opt/google/chrome/chrome && \
    npm cache clean --force

# ============================================================================
# Worker dev stage — `worker-deps` plus the same rails code + bundle
# the `app` stage gets. Mirrors app's COPY-from-build + GIT_SHA + entry
# wiring; intentionally parallel to `app` so the two diverge only on
# the worker tooling (above) and not on runtime contract.
# ============================================================================
FROM ${WORKER_DEPS_IMAGE} AS worker-dev

# Broker clients must stay outside the worker-writable application tree.
COPY --chown=root:root --chmod=0555 bin/github-broker/gh /opt/syrus-github/gh
COPY --chown=root:root --chmod=0555 bin/github-broker/gh /opt/syrus-github/git

USER 1000:1000
RUN /usr/bin/gh --version && /usr/bin/git --version
RUN test ! -w /opt/syrus-github && test ! -w /opt/syrus-github/gh && test ! -w /opt/syrus-github/git

RUN go version
RUN cd "$(mktemp -d)" && ruby -rmkmf -e 'abort "native compiler smoke check failed" unless try_compile("int main(){return 0;}")'
# clang is required and checked strictly. Mull is optional (see the install
# layer above), so it is verified only when it is actually present -- a smoke
# check that hard-requires it would undo the whole point of letting the install
# fail, which is exactly what happened: the install degraded gracefully and
# then this line failed the build with exit 127.
RUN clang++-18 --version && clang++ --version | grep -q "version 18"
RUN if [ -x /usr/local/bin/mull-runner ]; then \
      mull-runner-18 --version && mull-runner --version; \
    else \
      echo "mull-runner absent; mutation testing unavailable in this image ($(cat /opt/syrus/mull-status 2>/dev/null || echo 'no status recorded'))"; \
    fi

COPY --chown=rails:rails --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --chown=rails:rails --from=build /rails /rails
COPY --chown=root:root --from=cli-build /usr/local/bin/syrus /usr/local/bin/syrus
COPY --chown=root:root --from=cli-build /usr/local/bin/syrus-credential /usr/local/bin/syrus-credential
COPY --chown=root:root --from=cli-build /usr/local/bin/syrus-credential_store /usr/local/bin/syrus-credential_store
RUN /usr/local/bin/syrus --help >/dev/null

# Bake the git SHA the image was built from. .git/ is excluded via
# .dockerignore so the running container can't compute it itself —
# bin/deploy passes --build-arg GIT_SHA=$(git rev-parse --short HEAD).
# Placed late so re-baking the SHA doesn't bust the asset/gem cache.
ARG GIT_SHA=unknown
ENV GIT_SHA=$GIT_SHA

# Bake the release version too (bin/publish-image X.Y.Z passes it through
# the shared build helpers). Empty for dev/deploy builds — the bootstrap
# payload then omits it and the UI falls back to the git SHA.
ARG SYRUS_VERSION=""
ENV SYRUS_VERSION=$SYRUS_VERSION
ARG SYRUS_VERSION_DESCRIPTION=""
ENV SYRUS_VERSION_DESCRIPTION=$SYRUS_VERSION_DESCRIPTION

# And the build timestamp (UTC ISO-8601), so the UI's BuildBadge can show
# WHEN this image was built — the fastest way to see which part of a
# diverged app/backend pair is older. Passed by bin/publish-image and
# bin/build-local-image; empty for bin/deploy / compose-up builds.
ARG SYRUS_BUILT_AT=""
ENV SYRUS_BUILT_AT=$SYRUS_BUILT_AT

ENTRYPOINT ["/rails/bin/docker-entrypoint"]

EXPOSE 80
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 CMD if [ -n "$SYRUS_ROLE" ] && [ "$SYRUS_ROLE" != "web" ]; then exit 0; fi; curl -fsS http://127.0.0.1/readyz >/dev/null || exit 1

# Inherits app's posture (thrust+rails server) by default; the worker
# pod's Deployment overrides the command to `bin/jobs`.
CMD ["./bin/thrust", "./bin/rails", "server"]
