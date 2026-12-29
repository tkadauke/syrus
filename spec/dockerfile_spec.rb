require "rails_helper"

RSpec.describe "Dockerfile" do
  def dockerfile
    Rails.root.join("Dockerfile").read
  end

  def worker_deps_stage
    dockerfile.match(/FROM muse-runtime AS worker-deps(?<stage>.*?)FROM \$\{WORKER_DEPS_IMAGE\} AS worker-dev/m)[:stage]
  end

  # bin/deploy builds worker-dev on a prebuilt, digest-tagged toolchain image;
  # every other build keeps using the in-file stage.
  it "builds worker-dev on the toolchain image argument, defaulting to the in-file stage" do
    expect(dockerfile).to match(/^ARG WORKER_DEPS_IMAGE=worker-deps$/)
    expect(dockerfile).to include("FROM ${WORKER_DEPS_IMAGE} AS worker-dev")
    expect(dockerfile.index("ARG WORKER_DEPS_IMAGE")).to be < dockerfile.index(/^FROM /)
  end

  it "installs and verifies the GitHub CLI in the standard worker image" do
    expect(worker_deps_stage).to match(/apt-get install --no-install-recommends -y [^&]*\bgh\b[^&]*&& gh --version/)
  end

  it "ships both GitHub clients outside the worker-writable Rails tree" do
    worker = dockerfile.split("FROM ${WORKER_DEPS_IMAGE} AS worker-dev").last
    expect(worker).to include("RUN /usr/bin/gh --version && /usr/bin/git --version")
    %w[gh git].each do |client|
      expect(worker).to include("COPY --chown=root:root --chmod=0555 bin/github-broker/gh /opt/syrus-github/#{client}")
    end
  end

  def stage(name, until_stage = nil)
    pattern =
      if until_stage
        /FROM .* AS #{Regexp.escape(name)}(?<stage>.*?)(?=FROM #{Regexp.escape(until_stage)})/m
      else
        /FROM .* AS #{Regexp.escape(name)}(?<stage>.*?)(?=FROM )/m
      end
    dockerfile.match(pattern)[:stage]
  end

  it "creates the data root with rails ownership before runtime stages drop privileges" do
    user_setup = dockerfile.match(/RUN groupadd --system --gid 1000 rails(?<setup>.*?)FROM base AS build/m)[:setup]
    app_stage = dockerfile.match(/FROM muse-runtime AS app(?<stage>.*?)FROM docker\.io\/library\/debian:bookworm-slim AS runtime-base/m)[:stage]
    worker_stage = dockerfile.match(/FROM \$\{WORKER_DEPS_IMAGE\} AS worker-dev(?<stage>.*)\z/m)[:stage]

    expect(user_setup).to include("mkdir -p /home/rails/.syrus")
    expect(user_setup).to include("chown 1000:1000 /home/rails/.syrus")
    expect(app_stage.index("USER 1000:1000")).to be < app_stage.index("ENTRYPOINT")
    expect(worker_stage.index("USER 1000:1000")).to be < worker_stage.index("ENTRYPOINT")
  end

  it "uses a Debian base that has a populated Mull package suite" do
    expect(dockerfile).to include("FROM docker.io/library/ruby:$RUBY_VERSION-slim-trixie AS base")
  end

  it "keeps plugin container builders on the repository Go toolchain" do
    plugin_dockerfiles = %w[browser git_mirror plugin_runtime tailscale whisper_stt].map do |plugin|
      Rails.root.join("plugins", plugin, "container", "Dockerfile").read
    end

    plugin_dockerfiles.each do |contents|
      expect(contents).to include("FROM --platform=$BUILDPLATFORM docker.io/library/golang:1.26.5-alpine")
    end
  end

  it "probes readiness only for web/default image roles" do
    healthchecks = dockerfile.scan(/^HEALTHCHECK .+$/)

    expect(healthchecks.size).to eq(2)
    healthchecks.each do |healthcheck|
      expect(healthcheck).to include('curl -fsS http://127.0.0.1/readyz')
      expect(healthcheck).to include('[ -n "$SYRUS_ROLE" ] && [ "$SYRUS_ROLE" != "web" ]')
    end
  end

  it "installs Poetry as an executable worker tool" do
    stage = worker_deps_stage

    expect(stage).to include("ARG POETRY_VERSION=")
    expect(stage).to include("ARG UV_VERSION=")
    expect(stage).to include("python3 python3-pip python3-venv")
    expect(stage).to include("python3 -m venv /opt/python-tools")
    expect(stage).to include("poetry==${POETRY_VERSION}")
    expect(stage).to include("uv==${UV_VERSION}")
    expect(stage).to include("ln -s /opt/python-tools/bin/poetry /usr/local/bin/poetry")
    expect(stage).to include("/opt/python-tools/bin:/opt/mise/shims:${PATH}")
  end

  it "pins a Codex CLI version with current model metadata support" do
    expect(dockerfile).to include("ARG CODEX_CLI_VERSION=0.174.0")
    expect(dockerfile).to include("@openai/codex@${CODEX_CLI_VERSION}")
  end

  it "shares one checksum-pinned Muse installation between app and worker images" do
    muse_stage = stage("muse-runtime")

    expect(dockerfile).to include("FROM muse-runtime AS app")
    expect(dockerfile).to include("FROM muse-runtime AS worker-deps")
    expect(muse_stage).to include("ARG MUSE_LAUNCHER_SHA256=")
    expect(muse_stage).to include("ARG MUSE_VERSION=1.4.9-R6297.1")
    expect(muse_stage).to include("ARG MUSE_LINUX_AMD64_SHA256=")
    expect(muse_stage).to include("ARG MUSE_LINUX_ARM64_SHA256=")
    expect(muse_stage).to include('echo "$MUSE_LAUNCHER_SHA256  /opt/muse/bin/muse" | sha256sum -c -')
    expect(muse_stage).to include('echo "$muse_sha256  $muse_binary" | sha256sum -c -')
    expect(muse_stage).to include('printf \'%s\\n\' "$MUSE_VERSION" > /opt/muse/bin/.muse-version')
    expect(muse_stage).to include("MUSE_NO_AUTO_UPDATE=1 /opt/muse/bin/muse --version")
    expect(muse_stage).to include('PATH="/opt/muse/bin:${PATH}"')
    expect(muse_stage).to include('MUSE_NO_AUTO_UPDATE="1"')
    expect(muse_stage).not_to include("MUSE_LAUNCHER_INSTALL=1")
    expect(muse_stage).not_to include("muse login")
    expect(muse_stage).not_to include("muse auth")
  end

  it "configures NodeSource with its verified signing key instead of a remote setup script" do
    browser_dockerfile = Rails.root.join("plugins/browser/container/Dockerfile").read

    [ dockerfile, browser_dockerfile ].each do |contents|
      expect(contents).to include("ARG NODESOURCE_GPG_FINGERPRINT=6F71F525282841EEDAF851B42F59B5F99B1BE0B4")
      expect(contents).to include("gpg --show-keys --with-colons /tmp/nodesource.key")
      expect(contents).to include("signed-by=/usr/share/keyrings/nodesource.gpg")
      expect(contents).not_to include("deb.nodesource.com/setup_")
    end
  end

  it "installs a pinned Antigravity CLI binary into the base image" do
    expect(dockerfile).to include("ARG ANTIGRAVITY_CLI_VERSION=1.2.1")
    expect(dockerfile).to include("ARG ANTIGRAVITY_CLI_BUILD=5123043593420800")
    expect(dockerfile).to include("ARG ANTIGRAVITY_CLI_LINUX_AMD64_SHA512=0629fe69e6949b35707935ef35da016074ea29a5d989a05f740713e0a9e927bf52ff1eada0204d3338779a469c938b6b7c5c44de2d296e5e8db255d26568de38")
    expect(dockerfile).to include("ARG ANTIGRAVITY_CLI_LINUX_ARM64_SHA512=f6dd6057a82dcbc4ab0878d99c4b84cfc45c3e2f12647eaf435322ecdd18d0190620bca943185f542431b93f34f5ea19cf84e8fdb902e64529e110bfa0a5a46f")
    expect(dockerfile).to include("amd64) antigravity_dir=x64; antigravity_arch=x64;")
    expect(dockerfile).to include("arm64) antigravity_dir=arm; antigravity_arch=arm64;")
    expect(dockerfile).to include("linux-${antigravity_dir}/cli_linux_${antigravity_arch}.tar.gz")
    expect(dockerfile).to include("sha512sum -c -")
    expect(dockerfile).to include("install -m 0755 /tmp/antigravity /usr/local/bin/agy")
  end

  it "installs the checksum-pinned runtime image scanner on both worker architectures" do
    expect(dockerfile).to include("ARG TRIVY_VERSION=0.76.2")
    expect(dockerfile).to include("ARG TRIVY_LINUX_AMD64_SHA256=")
    expect(dockerfile).to include("ARG TRIVY_LINUX_ARM64_SHA256=")
    expect(dockerfile).to include('echo "${trivy_sha256}  ${trivy_tarball}" | sha256sum -c -')
    expect(dockerfile).to include('tar -xzf "${trivy_tarball}" -C /usr/local/bin trivy')
  end

  it "builds and installs the Syrus CLI into app and worker runtime images" do
    cli_stage = stage("cli-build", "muse-runtime AS app")
    app_stage = dockerfile.match(/FROM muse-runtime AS app(?<stage>.*?)FROM docker\.io\/library\/debian:bookworm-slim AS runtime-base/m)[:stage]
    worker_stage = dockerfile.match(/FROM \$\{WORKER_DEPS_IMAGE\} AS worker-dev(?<stage>.*)\z/m)[:stage]

    expect(dockerfile).to include("FROM docker.io/library/golang:1.26.5-bookworm AS cli-build")
    expect(cli_stage).to include("COPY cli/go.mod cli/go.sum ./cli/")
    expect(cli_stage).to include("cd cli && GOWORK=off go mod download")
    expect(cli_stage).to include('env GOWORK=off CGO_ENABLED=0 GOOS="$target_os" GOARCH="$target_arch"')
    expect(cli_stage).to include('go build -trimpath -ldflags="-s -w -X github.com/tkadauke/syrus/cli/cmd.cliReleaseVersion=${SYRUS_VERSION:-latest}" -o /usr/local/bin/syrus .')

    expect(cli_stage).not_to match(%r{COPY plugins/(?!credential_store/cli)\S+/cli})

    expect(app_stage).to include("COPY --chown=root:root --from=cli-build /usr/local/bin/syrus /usr/local/bin/syrus")
    expect(app_stage).to include("RUN /usr/local/bin/syrus --help >/dev/null")
    expect(worker_stage).to include("COPY --chown=root:root --from=cli-build /usr/local/bin/syrus /usr/local/bin/syrus")
    expect(worker_stage).to include("RUN /usr/local/bin/syrus --help >/dev/null")
  end

  it "keeps Ruby runtimes in their own exact-pinned cache stage, installed prebuilt" do
    ruby_stage = stage("runtime-ruby-cache")
    node_stage = stage("runtime-node-cache")
    python_stage = stage("runtime-python-cache")
    go_stage = stage("runtime-go-cache")
    assembly_stage = stage("runtime-cache", "muse-runtime AS worker-deps")

    expect(ruby_stage).to include('ARG MISE_RUBIES="3.4.10 3.3.11"')
    expect(ruby_stage).to include("mise install $(for v in $MISE_RUBIES")
    # Prebuilt Ruby binaries (glibc-2.36-compatible), not a ~13-min source
    # compile. The env override must sit on the install RUN itself.
    expect(ruby_stage).to match(/MISE_RUBY_COMPILE=0 \S*mise install \$\(for v in \$MISE_RUBIES/)
    expect(ruby_stage).not_to include("MISE_NODES")
    expect(ruby_stage).not_to include("MISE_PYTHONS")
    expect(ruby_stage).not_to include("MISE_GO_VERSION")

    expect(node_stage).to include("ARG MISE_NODES=")
    expect(python_stage).to include("ARG MISE_PYTHONS=")
    expect(go_stage).to include("ARG MISE_GO_VERSION=")
    expect(assembly_stage).to include("COPY --from=runtime-ruby-cache /opt/mise/ /opt/mise/")
    expect(assembly_stage).to include("COPY --from=runtime-go-cache /opt/mise/ /opt/mise/")
    expect(assembly_stage).to include("/usr/local/bin/mise reshim")
  end

  it "installs mise from an architecture-specific checksum-pinned release" do
    runtime_stage = stage("runtime-base")

    expect(runtime_stage).to include("ARG MISE_LINUX_AMD64_SHA256=")
    expect(runtime_stage).to include("ARG MISE_LINUX_ARM64_SHA256=")
    expect(runtime_stage).to include('echo "$mise_sha256  $mise_tarball" | sha256sum -c -')
    expect(runtime_stage).to include("github.com/jdx/mise/releases/download/\${MISE_VERSION}")
    expect(runtime_stage).not_to include("install.sh")
  end

  it "preinstalls Go for the worker image" do
    runtime_stage = stage("runtime-go-cache")
    worker_deps = worker_deps_stage
    worker_dev = dockerfile.match(/FROM \$\{WORKER_DEPS_IMAGE\} AS worker-dev(?<stage>.*)\z/m)[:stage]

    expect(runtime_stage).to include("ARG MISE_GO_VERSION=\"1.26.5\"")
    expect(runtime_stage).to include("/usr/local/bin/mise install go@$MISE_GO_VERSION")
    expect(runtime_stage).to include("/usr/local/bin/mise use --global go@$MISE_GO_VERSION")
    expect(runtime_stage).to include("/usr/local/bin/mise reshim go")
    expect(worker_deps).to include("ARG MISE_GO_VERSION=\"1.26.5\"")
    expect(worker_deps).to include("/opt/python-tools/bin:/opt/mise/shims:${PATH}")
    expect(worker_deps).to include("MISE_GLOBAL_CONFIG_FILE=/opt/mise/config.toml")
    expect(worker_deps).to include("SYRUS_MISE_GO_VERSION=${MISE_GO_VERSION}")
    expect(worker_dev).to include("RUN go version")
  end

  it "installs version-matched Mull tools when available without blocking the worker image" do
    stage = worker_deps_stage
    worker_dev = dockerfile.match(/FROM \$\{WORKER_DEPS_IMAGE\} AS worker-dev(?<stage>.*)\z/m)[:stage]
    app_stage = dockerfile.match(/FROM muse-runtime AS app(?<stage>.*?)FROM docker\.io\/library\/debian:bookworm-slim AS runtime-base/m)[:stage]

    expect(stage).to include("ARG MULL_LLVM_VERSION=18")
    expect(stage).to include("mull-project-mull-stable-archive-keyring.gpg")
    expect(stage).to include("ARG MULL_APT_GPG_FINGERPRINT=6975C1E8A078A727081F4B7541DB35380DE6BD6F")
    expect(stage).to include("gpg --show-keys --with-colons /tmp/mull.key")
    expect(stage).to include("mull-project/mull-stable/deb/${ID} ${VERSION_CODENAME} main")
    expect(stage).to include("clang-${MULL_LLVM_VERSION}")
    expect(stage).to include("mull-${MULL_LLVM_VERSION}")
    expect(stage).to include('ln -sf "/usr/bin/mull-runner-${MULL_LLVM_VERSION}" /usr/local/bin/mull-runner')
    expect(stage).to include('clang|clang++) real="/usr/bin/${name}-18"')
    expect(worker_dev).to include('RUN clang++-18 --version && clang++ --version | grep -q "version 18"')
    expect(worker_dev).to include("RUN if [ -x /usr/local/bin/mull-runner ]; then")
    expect(worker_dev).to include("mull-runner-18 --version && mull-runner --version")
    expect(worker_dev).to include("mull-runner absent; mutation testing unavailable in this image")

    expect(app_stage).not_to include("mull-runner")
    expect(app_stage).not_to include("mull-project")
  end

  # Android support was removed after every Android grader run in production
  # failed `no_capable_worker` -- 51 runs, zero successes -- because no worker
  # in the fleet ever had the SDK. The failure was classified non-retryable, so
  # each one tore down a whole merge-train assembly. This asserts the SDK does
  # not come back by accident: reinstating it without reinstating a worker that
  # advertises the capability recreates that exact outage.
  # Nothing Android remains, not even in prose: the JRE that was installed for
  # `sdkmanager` is gone too, so there is no longer a reason for the word to
  # appear anywhere in this file. Reinstating the SDK without also reinstating
  # a worker that advertises the capability recreates the outage that led to
  # its removal -- 51 grader runs in a day, every one `no_capable_worker`.
  it "provisions no Android SDK in any image" do
    expect(dockerfile).not_to match(/android/i)
    expect(dockerfile).not_to include("sdkmanager")
    expect(dockerfile).not_to include("commandlinetools-linux")
  end

  it "fails worker image builds when native compilation is unavailable as the rails user" do
    worker_dev = dockerfile.match(/FROM \$\{WORKER_DEPS_IMAGE\} AS worker-dev(?<stage>.*)\z/m)[:stage]

    expect(worker_dev.index("USER 1000:1000")).to be < worker_dev.index("try_compile")
    expect(worker_dev).to include(%q{cd "$(mktemp -d)" && ruby -rmkmf -e 'abort "native compiler smoke check failed" unless try_compile("int main(){return 0;}")'})
  end

  it "installs headless Chromium via Playwright, only in the worker image" do
    stage = worker_deps_stage
    app_stage = dockerfile.match(/FROM muse-runtime AS app(?<stage>.*?)FROM docker\.io\/library\/debian:bookworm-slim AS runtime-base/m)[:stage]
    browser_container = Rails.root.join("plugins/browser/container/Dockerfile").read

    expect(stage).to include("ARG PLAYWRIGHT_VERSION=1.66.1")
    expect(stage).to include("ARG PLAYWRIGHT_MCP_VERSION=0.0.86")
    expect(browser_container).to include("ARG PLAYWRIGHT_VERSION=1.66.1")
    expect(browser_container).to include("ARG PLAYWRIGHT_MCP_VERSION=0.0.86")
    expect(stage).to include('ENV PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright')
    expect(stage).to include('npm install -g "playwright@${PLAYWRIGHT_VERSION}" "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}"')
    expect(stage).to include('npx --yes "playwright@${PLAYWRIGHT_VERSION}" install --with-deps chromium')
    expect(stage).to include('chmod -R a+rX "${PLAYWRIGHT_BROWSERS_PATH}"')

    # The `app` stage is the web pod image — it never spawns a browser, so
    # Chromium and Playwright must not leak into it.
    expect(app_stage).not_to include("playwright")
    expect(app_stage).not_to include("PLAYWRIGHT_BROWSERS_PATH")
  end

  it "keeps apt archives on BuildKit cache mounts to avoid layer space exhaustion" do
    dockerfile.scan(/RUN(?<body>.*?apt-get install.*?)(?=\n\n|FROM|\z)/m).flatten.each do |body|
      expect(body).to include("--mount=type=cache,target=/var/cache/apt,sharing=locked")
      expect(body).to include("--mount=type=cache,target=/var/lib/apt/lists,sharing=locked")
      expect(body).to include("rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*")
    end
  end

  it "installs sccache and masquerades it as the C/C++ compiler toolchain, only in the worker image" do
    stage = worker_deps_stage
    app_stage = dockerfile.match(/FROM muse-runtime AS app(?<stage>.*?)FROM docker\.io\/library\/debian:bookworm-slim AS runtime-base/m)[:stage]

    expect(stage).to include("ARG SCCACHE_VERSION=")
    expect(stage).to include('"https://github.com/mozilla/sccache/releases/download/v${SCCACHE_VERSION}/${sccache_tarball}"')
    expect(stage).to include("amd64) sccache_arch=x86_64-unknown-linux-musl")
    expect(stage).to include("arm64) sccache_arch=aarch64-unknown-linux-musl")
    expect(stage).to include("ARG SCCACHE_LINUX_AMD64_SHA256=")
    expect(stage).to include("ARG SCCACHE_LINUX_ARM64_SHA256=")
    expect(stage).to include('echo "$sccache_sha256  /tmp/${sccache_tarball}" | sha256sum -c -')
    expect(stage).to include("install -m 0755 \"/tmp/${sccache_dir}/sccache\" /usr/local/bin/sccache")

    expect(stage).to include("COPY <<'EOF' /usr/local/bin/syrus-sccache-compiler")
    expect(stage).to include('exec "$real" "$@"')
    expect(stage).to include("sccache unavailable; falling back")
    expect(stage).to include("for name in cc c++ gcc g++ clang clang++; do")
    expect(stage).to include('ln -sf /usr/local/bin/syrus-sccache-compiler "/usr/local/bin/${name}"')

    # The `app` stage is the web pod image — it never compiles C/C++, so the
    # compiler cache has no reason to ship there.
    expect(app_stage).not_to include("sccache")
  end

  it "installs checksum-pinned helm, kubeconform and offline schemas for the Helm chart grader, only in the worker image" do
    stage = worker_deps_stage
    app_stage = dockerfile.match(/FROM muse-runtime AS app(?<stage>.*?)FROM docker\.io\/library\/debian:bookworm-slim AS runtime-base/m)[:stage]

    %w[HELM_LINUX_AMD64_SHA256 HELM_LINUX_ARM64_SHA256 KUBECONFORM_LINUX_AMD64_SHA256 KUBECONFORM_LINUX_ARM64_SHA256].each do |arg|
      expect(stage).to match(/^ARG #{arg}=\h{64}$/)
    end
    expect(stage).to match(/^ARG HELM_VERSION=3\.\d+\.\d+$/)
    expect(stage).to match(/^ARG KUBERNETES_SCHEMA_COMMIT=\h{40}$/)
    expect(stage).to include('echo "$helm_sha256  /tmp/${helm_tarball}" | sha256sum -c -')
    expect(stage).to include('echo "$kubeconform_sha256  /tmp/${kubeconform_tarball}" | sha256sum -c -')
    expect(stage).to include('echo "${entry#*:}  ${schema_dir}/${schema}.json" | sha256sum -c -')
    expect(stage).to include("install -m 0755 \"/tmp/linux-${arch}/helm\" /usr/local/bin/helm")
    expect(stage).to include("schema_dir=/opt/kubeconform/schemas;")

    # Every schema the image bakes is named the way kubeconform looks it up.
    baked = stage.scan(/^\s+([a-z]+(?:-[a-z0-9]+)+):\h{64}/).flatten
    expect(baked).to include("deployment-apps-v1", "service-v1")

    expect(app_stage).not_to include("helm")
  end

  it "pins worker package-manager versions" do
    stage = worker_deps_stage

    expect(stage).to include("ARG YARN_VERSION=1.22.22")
    expect(stage).to include("ARG PNPM_VERSION=12.16.1")
    expect(stage).to include("ARG PIP_VERSION=26.2.1")
    expect(stage).to include('npm install -g "yarn@${YARN_VERSION}" "pnpm@${PNPM_VERSION}"')
    expect(stage).to include('/opt/python-tools/bin/pip install --no-cache-dir "pip==${PIP_VERSION}"')
  end

  it "does not install the tailscale package in the worker image" do
    # Regression: the worker-deps stage used to apt-get install the
    # tailscale/tailscaled binaries so the connectivity plugin could spawn
    # tailscaled directly inside the worker. That daemon now runs in its own
    # privileged container started by Plugin Runtime (see
    # docs/plans/tailscale-privileged-service-lane.md); the worker image has
    # no remaining reason to carry the Tailscale apt source, keyring, or
    # package.
    expect(dockerfile).not_to include("pkgs.tailscale.com")
    expect(dockerfile).not_to include("tailscale-archive-keyring")
    expect(dockerfile).not_to include("apt-get install --no-install-recommends -y tailscale")
  end

  it "does not bundle a speech-to-text subprocess backend in the core image" do
    deleted_stage = "whisper" + "-build"
    deleted_install_path = File.join("/opt", "whisper" + ".cpp")
    deleted_skip_arg = "SYRUS_SKIP_" + "WHISPER_BUILD"

    expect(dockerfile).not_to include(" AS #{deleted_stage}")
    expect(dockerfile).not_to include(deleted_install_path)
    expect(dockerfile).not_to include(deleted_skip_arg)
  end

  # A build that fails two layers later with a four-deep require chain and no
  # cause costs more to diagnose than it costs to prevent. The check runs where
  # the fault actually is, and `import("rolldown")` is what Vite itself does, so
  # it cannot drift from the thing it is guarding.
  it "verifies the native bundler binding at the layer that installs it" do
    build = stage("build", "docker.io/library/golang")

    expect(build).to match(/RUN npm ci &&/)
    expect(build).to include(%q{node --input-type=module -e 'await import("rolldown")'})
    expect(build.index("npm ci")).to be < build.index("npm run build")
  end

  # Both mise trees are ~1.6 GB. A `chown -R` over them is a layer that rewrites
  # every file it touches, so it stored a third full copy of those bytes -- 3.2
  # GB, the second-largest layer in the published worker image, for ownership
  # that `COPY --chown` sets for free.
  it "sets mise ownership during the copy rather than rewriting both trees afterwards" do
    expect(worker_deps_stage).not_to match(%r{chown -R [^\n]*/opt/mise})
  end

  # Agent worktrees are full checkouts of this repository, each with its own
  # node_modules, vendor/bundle and built assets. Three of them were 3.2 GB --
  # the largest single thing in the worker image. The root-anchored exclusions
  # for those directories do not match them when they are nested inside a
  # worktree, so the tree itself has to be excluded.
  it "keeps agent worktrees out of the build context" do
    dockerignore = Rails.root.join(".dockerignore").read.lines.map(&:strip)

    expect(dockerignore).to include("/.claude/worktrees/")
    # The skills and reference docs under .claude are read by agents at runtime
    # inside the image; excluding all of .claude would take them with it.
    expect(dockerignore).not_to include("/.claude/", "/.claude")
  end

  it "seeds /opt/mise from /opt/mise-seed on first boot via the entrypoint" do
    worker_deps = worker_deps_stage
    entrypoint = Rails.root.join("bin/docker-entrypoint").read

    expect(worker_deps).to include("COPY --chown=1000:1000 --from=runtime-cache /opt/mise /opt/mise-seed")
    expect(worker_deps).to include("COPY --chown=1000:1000 --from=runtime-cache /opt/mise /opt/mise")

    expect(entrypoint).to include("[ -d /opt/mise-seed ]")
    expect(entrypoint).to include("cp -rn /opt/mise-seed/. /opt/mise/")
    expect(entrypoint).to include("mise reshim")
    expect(entrypoint).to include("/opt/mise/installs/go/${SYRUS_MISE_GO_VERSION}")
    expect(entrypoint).to include("mise use --global \"go@${SYRUS_MISE_GO_VERSION}\"")
  end

  describe "the Lean toolchain" do
    def lean_stage
      dockerfile.match(/FROM runtime-base AS lean-toolchain(?<stage>.*?)\n# =====/m)[:stage]
    end

    # The formal grader builds every model package with its own pin; a pin
    # the image does not ship would download Lean at grade time.
    it "ships the toolchain every formal model package pins" do
      pins = Dir[Rails.root.join("formal/lean-toolchain"), Rails.root.join("plugins/*/formal/lean-toolchain")]
        .map { |path| File.read(path).strip }.uniq

      expect(pins).to eq([ lean_stage[/^ARG LEAN_TOOLCHAIN=(.+)$/, 1] ])
    end

    it "verifies both downloads against pinned checksums" do
      expect(lean_stage).to match(/^ARG ELAN_VERSION=v\d+\.\d+\.\d+$/)
      %w[ELAN_LINUX_AMD64_SHA256 ELAN_LINUX_ARM64_SHA256 LEAN_LINUX_AMD64_SHA256 LEAN_LINUX_ARM64_SHA256].each do |arg|
        expect(lean_stage).to match(/^ARG #{arg}=\h{64}$/)
      end
      expect(lean_stage).to include('echo "$elan_sha256  /tmp/elan.tar.gz" | sha256sum -c -')
      expect(lean_stage).to include('echo "$lean_sha256  /opt/lean/lean-toolchain.tar.zst" | sha256sum -c -')
    end

    it "gives the worker image what bin/seed-lean-toolchain unpacks with" do
      expect(worker_deps_stage).to include("COPY --from=lean-toolchain /opt/lean /opt/lean")
      expect(worker_deps_stage).to match(/apt-get install[^&]*\bzstd\b/m)
      expect(worker_deps_stage).to include("RUN install -d -o 1000 -g 1000 /home/rails/.elan")
      expect(lean_stage).to include("/opt/lean/toolchain")
      expect(File.read(Rails.root.join("bin/seed-lean-toolchain"))).to include(
        '"$seed/elan-init"', '"$seed/lean-toolchain.tar.zst"', '"$seed/toolchain"'
      )
    end

    it "stays out of the web image" do
      app_stage = dockerfile.match(/FROM muse-runtime AS app(?<stage>.*?)\nFROM /m)[:stage]

      expect(app_stage).not_to include("lean-toolchain", "/opt/lean")
    end
  end

  # A build fetches a dozen artifacts over the network; one dropped
  # connection used to fail a 20-minute release build on a single attempt.
  it "retries every download" do
    downloads = File.read(Rails.root.join("Dockerfile")).scan(/^.*\bcurl -[A-Za-z]*f[A-Za-z]* .*$/)
      .reject { |line| line.start_with?("HEALTHCHECK") } # a probe must fail fast

    expect(downloads).not_to be_empty
    downloads.each do |line|
      expect(line).to include("--retry 5 --retry-all-errors"), "download without retries: #{line.strip}"
    end
  end
end
