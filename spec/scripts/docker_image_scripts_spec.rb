require "spec_helper"
require "yaml"

RSpec.describe "Docker image scripts" do
  let(:root) { File.expand_path("../..", __dir__) }
  let(:helper) { File.read(File.join(root, "bin/docker-image-lib")) }
  let(:compose_up) { File.read(File.join(root, "bin/compose-up")) }
  let(:publish_image) { File.read(File.join(root, "bin/publish-image")) }
  let(:release) { File.read(File.join(root, "bin/release")) }
  let(:release_macos_worker) { File.read(File.join(root, "bin/release-macos-worker")) }
  let(:deploy) { File.read(File.join(root, "bin/deploy-legacy")) }
  let(:test_docker) { File.read(File.join(root, "bin/test-docker")) }
  let(:compose_yml) { File.read(File.join(root, "docker-compose.yml")) }
  let(:persistent_mcp_daemon) { File.read(File.join(root, "app/services/persistent_mcp_daemon.rb")) }
  let(:dockerignore) { File.read(File.join(root, ".dockerignore")) }

  # A shell function's body with its comment lines stripped. An assertion about
  # what a helper does must not be satisfied -- or broken -- by a comment
  # explaining what it deliberately does not do.
  def shell_function(source, name)
    body = source[/^#{Regexp.escape(name)}\(\)[\s\S]*?\n\}/]
    raise "no shell function #{name} in source" if body.nil?

    body.lines.reject { |line| line.strip.start_with?("#") }.join
  end

  it "waits for the release stack and uses an enabled provider in chat smoke tests" do
    expect(test_docker).to include('curl -fsS "http://127.0.0.1:${PORT}/readyz"')
    expect(test_docker).to include('Web container did not become ready within 90s.')
    expect(test_docker).not_to match(/setup service \(depends_on: completed\).*sleep 3/m)
    expect(test_docker).to include('PluginRecord.find_or_create_by!(name: "claude_agent").update!(enabled: true)')
    expect(test_docker).to include("provider = User.chat_providers.first")
    expect(test_docker).to include('ChatSession.create!(repository: r, user: u, chat_provider: provider)')
  end

  # The arm64 release build failed here: the stack pulled
  # ghcr.io/tkadauke/syrus-plugin-runtime:latest, which the release only moves
  # at go-live, so the test ran against the last successful release's image --
  # built before plugin images went multi-arch, with no linux/arm64 manifest.
  # Nothing in this smoke test asserts on the sidecar manager, so it does not
  # belong in the stack.
  it "leaves the plugin sidecar manager out of the integration stack" do
    # `--scale plugin-runtime=0` was not enough: Compose still resolves and
    # pulls the image of a service scaled to zero, which is how the arm64
    # build kept failing on a manifest it never needed.
    expect(test_docker).to include(%(config --services | grep -v '^plugin-runtime$'))
    expect(test_docker).to include('compose -p "$PROJECT" up -d $itest_services')
    expect(test_docker).not_to match(/up -d --scale plugin-runtime=0/)
    expect(compose_yml).to include("ghcr.io/tkadauke/syrus-plugin-runtime:latest")
  end

  # Chat reaches MCP through bin/syrus-mcp-proxy, a secret-free bridge to the
  # worker-owned daemon, so the daemon is the server that answers a chat
  # handshake. Pinning the old per-tier sidecar names failed the amd64 release
  # build on a handshake that had in fact succeeded (exit=0).
  it "accepts the persistent daemon as the server that answers a chat handshake" do
    expect(test_docker).to include("PersistentMcpDaemon::SERVER_NAME")
    # This spec reads scripts rather than booting Rails, so the constant is
    # checked at its source: the two have to name the same server.
    expect(persistent_mcp_daemon).to include(%(SERVER_NAME = "syrus-persistent-mcp-daemon"))
    expect(test_docker).to include("served=#{'#'}{served.inspect}")
  end

  # Compose names the service and the reason it could not start; claiming
  # db:prepare errored buried a manifest failure under the wrong log.
  it "does not blame the setup service for every failure to come up" do
    expect(test_docker).to include("Compose's own error is above.")
    expect(test_docker).not_to include("the setup service (db:prepare) likely errored")
  end

  it "disables host-native whisper tuning in portable plugin images" do
    dockerfile = File.read(File.join(root, "plugins/whisper_stt/container/Dockerfile"))

    expect(dockerfile).to include("-DBUILD_SHARED_LIBS=OFF")
    expect(dockerfile).to include("-DGGML_NATIVE=OFF")
  end

  it "stages native macOS worker artifacts alongside release components" do
    build_yml = File.read(File.join(root, ".github/workflows/_build-app.yml"))
    releasing = File.read(File.join(root, "docs/releasing.md"))

    expect(release).to include("--macos-worker")
    expect(release).to include("SELECTED=(cli desktop macos-worker)")
    expect(release).to include('"$ROOT/bin/release-macos-worker" "$VERSION"')

    expect(release_macos_worker).to include('NAME="syrus-worker-macos-arm64-${GIT_SHA}"')
    expect(release_macos_worker).to include('"git_sha": "$GIT_SHA"')
    expect(release_macos_worker).to include('"dependency_policy": "host_activation"')
    expect(release_macos_worker).to include("SHA256SUMS-macos-worker.txt")
    expect(release_macos_worker).to include(%(git archive --format=tar "$FULL_GIT_SHA"))

    expect(build_yml).to include("build-macos-worker:")
    expect(build_yml).to include('run: bin/release-macos-worker "$TAG"')
    expect(build_yml).to include("name: ${{ inputs.artifact_prefix }}-macos-worker")
    expect(build_yml).to include("path: dist/releases/v${{ inputs.version }}/macos-worker/")

    expect(releasing).to include("syrus-worker-macos-arm64-<git_sha>.tar.gz")
    expect(releasing).to match(/Mac workers must\s+not run migrations\./)
  end

  it "centralizes Docker build, login, and registry cache helpers" do
    expect(helper).to include("syrus_docker_cache_ref()")
    expect(helper).to include("SYRUS_DOCKER_CACHE_REF")
    expect(helper).to include("syrus_registry_cache_enabled()")
    expect(helper).to include("SYRUS_DOCKER_REGISTRY_CACHE")
    expect(helper).to include("syrus_ghcr_login()")
    expect(helper).to include("syrus_verify_pushed()")
    expect(helper).to include("syrus_worker_native_build_smoke()")
    expect(helper).to include("syrus_muse_runtime_smoke()")
    expect(helper).to include("syrus_docker_build_image()")
    expect(helper).to include("syrus_docker_buildx_image()")
  end

  # The post-build prune only runs after every build, push and verify has
  # succeeded, so a deploy that dies partway leaves its own ~16GB worker-dev
  # image AND the previous deploy's behind. Two failures fill a 100GB volume,
  # and the next deploy then dies on ENOSPC extracting a layer inside the
  # native-toolchain smoke check -- running out of disk prevents the cleanup
  # that would free the disk. Pruning before the build breaks that ratchet.
  it "reclaims the previous deploy's tags before building, not only after" do
    build_block = deploy[/if \[ "\$SKIP_BUILD" = false \]; then.*?\nelse/m]
    expect(build_block).not_to be_nil

    expect(build_block.rindex("syrus_docker_prune_old_repo_tags")).to be > build_block.rindex("syrus_docker_build_image")

    first_build = build_block.index("syrus_docker_build_image app")
    expect(build_block.index("syrus_docker_prune_old_repo_tags")).to be < first_build
  end

  it "fails fast when the daemon volume cannot hold a build" do
    expect(helper).to include("syrus_docker_require_free_space()")
    # Measured inside the daemon: on Colima/Lima or any remote context the
    # host's free space is unrelated to the VM's.
    expect(helper).to include("DockerRootDir")
    # `df -k` is the only form busybox and GNU coreutils agree on; `-BG`
    # silently misreported under Alpine's busybox.
    expect(helper).to include("df -k")
    expect(helper).not_to include("df -BG")
    # A preflight that cannot measure must not block a deploy: an unreadable
    # daemon root and an unreadable `df` both surface as an empty measurement,
    # which skips rather than fails.
    expect(helper).to match(/disk preflight: skipped \(could not measure/)
    preflight = shell_function(helper, "syrus_docker_require_free_space")
    expect(preflight).to match(/skipped \(could not measure[\s\S]*?return 0/)
    # Same figure the post-build prune targets, so a successful deploy never
    # leaves the volume in a state its own preflight rejects.
    expect(helper).to include("SYRUS_DOCKER_MIN_BUILD_FREE_GB:-20")
    expect(helper).to include("SYRUS_DOCKER_POST_BUILD_MIN_FREE_SPACE:-20gb")
    expect(deploy).to include("syrus_docker_require_free_space")
  end

  it "lets local compose builds opt into the shared registry cache" do
    # The base build (with its registry-cache branches) lives in the shared
    # lib now — compose-up calls it and keeps its historical cache-write
    # default; bin/build-local-image reuses the same helper read-only.
    expect(compose_up).to include(". ./bin/docker-image-lib")
    expect(compose_up).to include('SYRUS_DOCKER_CACHE_PUSH="${SYRUS_DOCKER_CACHE_PUSH:-1}"')
    expect(compose_up).to include("syrus_build_local_base_image dev")
    expect(helper).to include("if syrus_registry_cache_enabled; then")
    expect(helper).to include('cache_ref="$(syrus_docker_cache_ref)"')
    expect(helper).to include("--cache-from \"type=registry,ref=${cache_ref}\"")
    # ignore-error keeps a cache-export failure (403 / disk) from killing the build.
    expect(helper).to include("--cache-to \"type=registry,ref=${cache_ref},mode=max,ignore-error=true\"")
    expect(helper).to include("syrus_docker_build_image worker-dev \"$git_sha\"")
  end

  it "uses the same cache helper for publishing and deploying images" do
    expect(publish_image).to include(". ./bin/docker-image-lib")
    expect(publish_image).to include('CACHE_REF="$(syrus_docker_cache_ref)"')
    expect(publish_image).to include("syrus_docker_buildx_image worker-dev \"$GIT_SHA\"")
    expect(publish_image).to include("syrus_docker_build_image worker-dev \"$GIT_SHA\"")

    expect(deploy).to include('. "${SCRIPT_DIR}/docker-image-lib"')
    expect(deploy).to include("syrus_docker_build_image app \"$SHA\"")
    expect(deploy).to include("syrus_docker_build_image worker-dev \"$SHA\"")
    expect(deploy).to include('syrus_worker_native_build_smoke "${WORKER_DEV_REGISTRY}:${SHA}"')
    expect(deploy).to include("syrus_verify_pushed \"$1\" \"$2\"")
  end

  # Exporting inline cache metadata is off by default. It has to record a
  # compressed digest for every layer, so BuildKit gzips any layer whose
  # compressed form it does not already know -- and one deploy spent 4491 of
  # its 4497 export seconds in "preparing layers for inline cache" and had to
  # be killed. The pull, the `--cache-from` and the build arg are one feature
  # and switch together, because `--cache-from` against a registry image does
  # nothing unless that image carries the metadata.
  it "still seeds deploy builds from the last published images" do
    expect(deploy).to include('pull_build_cache "${REGISTRY}:latest"')
    expect(deploy).to include('pull_build_cache "${WORKER_DEV_REGISTRY}:latest"')
    expect(deploy).to include('pull_build_cache "${plugin_registry}:latest"')
  end

  it "makes registry-backed build cache opt-in for every image it builds" do
    expect(deploy).to include('INLINE_CACHE="${SYRUS_DEPLOY_INLINE_CACHE:-0}"')
    expect(deploy).to include('$(inline_cache_args "${REGISTRY}:latest")')
    expect(deploy).to include('$(inline_cache_args "${WORKER_DEV_REGISTRY}:latest")')
    expect(deploy).to include('$(inline_cache_args "${plugin_registry}:latest")')

    # The build arg and --cache-from appear only inside the helper, so nothing
    # can reintroduce them on an individual build and pay the export cost
    # unconditionally.
    helper_body = deploy[/inline_cache_args\(\)[\s\S]*?\n}/]
    expect(helper_body).to include('[ "$INLINE_CACHE" = "1" ] || return 0')
    expect(helper_body).to include("--build-arg BUILDKIT_INLINE_CACHE=1")
    outside = deploy.sub(helper_body, "").lines.reject { |line| line.strip.start_with?("#") }.join
    expect(outside).not_to include("BUILDKIT_INLINE_CACHE=1")
    expect(outside).not_to match(/--cache-from\s/)
  end

  it "skips the registry cache pull when inline cache is disabled" do
    pull = deploy[/pull_build_cache\(\)[\s\S]*?\n}/]

    expect(pull).to include('if [ "$INLINE_CACHE" != "1" ]; then')
    expect(pull).to include("SYRUS_DEPLOY_INLINE_CACHE=1 to enable")
    expect(pull).to include("return 0")
  end

  it "smoke-checks native compilation as the worker UID before publishing and after rollout" do
    smoke = helper[/syrus_worker_native_build_smoke\(\)[\s\S]*?\n}/]

    expect(smoke).to include('docker run --rm --entrypoint bash "$image"')
    expect(smoke).to include('test "$(id -u)" = "1000"')
    expect(smoke).to include("command -v gcc")
    expect(smoke).to include("command -v make")
    expect(smoke).to include('cd "$(mktemp -d)"')
    expect(smoke).to include("ruby -rmkmf -e")
    expect(smoke).to include("try_compile")
    expect(smoke).to include("int main(){return 0;}")

    expect(publish_image).to include('syrus_worker_native_build_smoke "$TEST_TAG"')
    expect(publish_image.index('syrus_worker_native_build_smoke "$TEST_TAG"')).to be < publish_image.index("if [ \"$SKIP_TESTS\" = 1 ]; then")
    expect(deploy.index('syrus_worker_native_build_smoke "${WORKER_DEV_REGISTRY}:${SHA}"')).to be < deploy.index("docker push \"${WORKER_DEV_REGISTRY}:${SHA}\"")

    # The list is env-overridable, so assert the default rather than the
    # literal array: both worker workloads must still be smoke-checked when
    # the operator has not narrowed the set.
    expect(deploy).to include("SYRUS_WORKER_WORKLOADS:-deployment/syrus-worker-home daemonset/syrus-worker-compute")
    expect(deploy).to include('verify_worker_native_toolchain "$label" "$kubeconfig" "$namespace"')
    expect(deploy.index('verify_sha "$label" "$kubeconfig" "$namespace"')).to be < deploy.index('verify_worker_native_toolchain "$label" "$kubeconfig" "$namespace"')

    live_smoke = deploy[/verify_worker_native_toolchain\(\)[\s\S]*?\n}/]
    expect(live_smoke).to include('kubectl exec -n "$namespace" "$workload" -- bash -c')
    expect(live_smoke).to include('test "$(id -u)" = "1000"')
    expect(live_smoke).to include("command -v gcc")
    expect(live_smoke).to include("command -v make")
    expect(live_smoke).to include('cd "$(mktemp -d)"')
    expect(live_smoke).to include("try_compile")
  end

  it "runs and compares Muse in the distinct app and worker-dev images" do
    smoke = helper[/syrus_muse_runtime_smoke\(\)[\s\S]*?\n}/]

    expect(smoke).to include('test "$(command -v muse)" = /opt/muse/bin/muse')
    expect(smoke).to include('test "$MUSE_NO_AUTO_UPDATE" = 1')
    expect(smoke).to include("muse --version")
    expect(smoke).to include("sha256sum /opt/muse/bin/muse /opt/muse/bin/muse-bin-")
    expect(smoke).to include('docker run --rm --entrypoint bash "$app_image"')
    expect(smoke).to include('docker run --rm --entrypoint bash "$worker_image"')
    expect(smoke).to include('[ "$app_muse" != "$worker_muse" ]')
    expect(deploy).to include(
      'syrus_muse_runtime_smoke "${REGISTRY}:${SHA}" "${WORKER_DEV_REGISTRY}:${SHA}"'
    )
  end

  it "restores the local bundle before deploy's eager-load preflight" do
    eager_load_preflight = deploy[/echo "→ eager_load probe"[\s\S]*?bin\/check-eager-load --quiet/]

    expect(eager_load_preflight).to include("bundle check >/dev/null || bundle install")
    expect(eager_load_preflight.index("bundle check")).to be < eager_load_preflight.index("bin/check-eager-load --quiet")
  end

  def expect_image_metadata(variable, option, value, stages)
    dockerfile = File.read(File.join(root, "Dockerfile"))
    stages.each do |stage|
      body = dockerfile.split(/^FROM /).find { |part| part.lines.first.strip.end_with?(" AS #{stage}") }
      expect(body).to include(%(ARG #{variable}=""), "ENV #{variable}=$#{variable}"), "Dockerfile must expose #{variable} in #{stage}"
    end

    %w[syrus_docker_build_image syrus_docker_buildx_image].each do |name|
      body = shell_function(helper, name)
      expect(body).to include("--#{option}=*)")
      builds = body.lines.grep(/^\s*docker (?:buildx )?build /)
      expect(builds).not_to be_empty
      expect(builds).to all(include(%(--build-arg "#{variable}=$#{variable.downcase}")))
    end

    builds = publish_image.lines.grep(/^\s*syrus_docker_buildx?_image /)
    expect(builds).to include(a_string_including(" worker-dev "), a_string_including(" plugin-test "))
    expect(builds).to all(include(%(--#{option}="$#{value}")))
  end

  it "bakes the release version into published images via the shared helpers" do
    # The Dockerfile declares SYRUS_VERSION next to GIT_SHA in BOTH runnable
    # stages (app for web pods, worker-dev for the distribution image), the
    # helpers always forward it, and non-release build paths derive the nearest
    # reachable release tag for plugin compatibility.
    expect_image_metadata("SYRUS_VERSION", "version", "VERSION", %w[app plugin-test worker-dev])

    build_local_image = File.read(File.join(root, "bin/build-local-image"))
    expect(build_local_image).to include('--version="$SYRUS_RELEASE_VERSION"')
    expect(File.read(File.join(root, "lib/deploy/images.rb"))).to include('"--version=#{repo.release_version}"')
  end

  it "bakes the build timestamp into published and locally built images" do
    # SYRUS_BUILT_AT rides the same plumbing as SYRUS_VERSION (both Dockerfile
    # stages, all three helper invocations) and feeds the BuildBadge's hover
    # tooltip — the fastest read on which part of a diverged app/backend pair
    # is older. publish-image derives ONE timestamp up front FROM THE SOURCE
    # (HEAD's committer date, UTC — deterministic, so release.yml's two
    # native-arch legs bake the identical value into the single released
    # manifest; SYRUS_BUILT_AT still overrides, non-git trees fall back to
    # "now") and every build site bakes that same value; build-local-image
    # stamps dev images with the wall clock. deploy/compose-up pass nothing
    # and stay tooltip-less.
    expect_image_metadata("SYRUS_BUILT_AT", "built-at", "BUILT_AT", %w[app worker-dev])

    expect(publish_image).to include(
      %q{BUILT_AT="${SYRUS_BUILT_AT:-$(TZ=UTC git show -s --format=%cd --date=format-local:'%Y-%m-%dT%H:%M:%SZ' HEAD 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)}"}
    )

    build_local_image = File.read(File.join(root, "bin/build-local-image"))
    expect(build_local_image).to include('BUILT_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"')
    expect(build_local_image).to include('--built-at="$BUILT_AT"')
    expect(deploy).not_to include("--built-at=")
  end

  it "keeps the shared build module's by-digest rebuild in lockstep with publish-image's build args" do
    # The backend build lives in the reusable _build-app.yml module now (called
    # by both release.yml and test-build.yml). It pushes each arch with a raw
    # `docker buildx build` that must be a pure cache hit of what
    # bin/publish-image built and tested. A missing build-arg there silently
    # rebuilds a DIFFERENT image (empty SYRUS_VERSION / SYRUS_BUILT_AT) than the
    # one the integration gate validated. The timestamp is DERIVED FROM THE
    # SOURCE (HEAD's committer date, UTC) with the identical expression in the
    # build step and the push step — and, because it is deterministic, in BOTH
    # matrix legs, so the two arch images in the single released multi-arch
    # manifest carry one timestamp. No GITHUB_ENV hand-off, no wall clock
    # anywhere in the release image path.
    build_yml = File.read(File.join(root, ".github/workflows/_build-app.yml"))
    expect(build_yml).to include('--build-arg "GIT_SHA=$(git rev-parse --short HEAD)"')
    expect(build_yml).to include('--build-arg "SYRUS_VERSION=$VERSION"')
    expect(build_yml).to include('--build-arg "SYRUS_BUILT_AT=$SYRUS_BUILT_AT"')
    git_stamp = %q{SYRUS_BUILT_AT="$(TZ=UTC git show -s --format=%cd --date=format-local:'%Y-%m-%dT%H:%M:%SZ' HEAD)"}
    scripts = YAML.safe_load(build_yml).dig("jobs", "build-backend", "steps").filter_map { |step| step["run"] }
    [ /^\s*bin\/publish-image /, /^\s*docker buildx build / ].each do |command|
      expect(scripts.grep(command)).not_to be_empty
      expect(scripts.grep(command)).to all(include(git_stamp))
    end
    expect(build_yml).not_to include('SYRUS_BUILT_AT="$(date')
    expect(build_yml).not_to include('SYRUS_BUILT_AT=${SYRUS_BUILT_AT:-}')
  end

  it "verifies pushes through imagetools, not a hand-rolled base64 bearer token" do
    # Regression: syrus_verify_pushed used to base64-encode the token into an
    # `Authorization: Bearer` header for a raw curl. GNU `base64` wraps at 76
    # columns, so a >57-byte token (the Actions GITHUB_TOKEN) gained an embedded
    # newline that broke the request on Linux runners (curl exit 43) — invisible
    # on macOS (no wrapping) and never exercised by the --no-push dry run. It
    # now authenticates through the docker credential store that just pushed.
    verify = helper[/syrus_verify_pushed\(\)[\s\S]*?\n}/]
    # Assert on the code, not the comment that explains the removed bug.
    code = verify.lines.reject { |l| l.strip.start_with?("#") }.join
    expect(code).to include('docker buildx imagetools inspect "${repo}:${tag}"')
    expect(code).not_to include("base64")
    expect(code).not_to include("curl")
    expect(code).not_to match(/Authorization:\s*Bearer/)
  end

  it "lets Docker integration tests run without a checked-in local env file" do
    expect(test_docker).to include("ensure_compose_env()")
    expect(test_docker).to include("if [ -e .env ] || [ -L .env ]; then")
    expect(test_docker).to include('ln -s "$ITEST_ENV_FILE" .env')
    expect(test_docker).to include('rm -f .env')
    expect(test_docker).to include('rm -f "$ITEST_ENV_FILE"')
    expect(test_docker).to include("compose.env.example")
  end

  it "keeps the search database writable for web boot paths" do
    expect(compose_yml).to include("      - syrus-search:/home/rails/.syrus-search\n")
    expect(compose_yml).not_to include("syrus-search:/home/rails/.syrus-search:ro")
  end

  it "publishes the web port on loopback unless remote access is explicitly enabled" do
    compose_env = File.read(File.join(root, "compose.env.example"))

    expect(compose_yml).to include('"${SYRUS_BIND:-127.0.0.1}:${SYRUS_PORT:-3000}:80"')
    expect(compose_yml).not_to include('"${SYRUS_PORT:-3000}:80"')
    expect(compose_env).to include("SYRUS_BIND=127.0.0.1")
  end

  it "sets SYRUS_ROLE on web, worker, and preview so instance telemetry populates" do
    web_section = compose_yml[/^  web:.*?(?=^  \w)/m] || ""
    worker_section = compose_yml[/^  worker:.*?(?=^  \w)/m] || ""
    preview_section = compose_yml[/^  preview:.*?(?=^  \w)/m] || ""

    expect(web_section).to include("SYRUS_ROLE: web")
    expect(worker_section).to include("SYRUS_ROLE: worker")
    expect(preview_section).to include("SYRUS_ROLE: preview")
  end

  # An unlimited worker makes the kernel choose a global OOM victim, and it once
  # chose dockerd -- taking the whole stack down instead of the one container
  # whose agent run blew up.
  it "caps worker memory so a runaway run cannot trigger a VM-wide OOM" do
    worker_section = compose_yml[/^  worker:.*?(?=^  \w)/m] || ""

    expect(worker_section).to match(/mem_limit: \$\{SYRUS_WORKER_MEM_LIMIT:-\d+[gm]\}/)
  end

  it "mounts the mise cache as a named volume on the worker service only" do
    expect(compose_yml).to include("      - syrus-mise-cache:/opt/mise\n")
    expect(compose_yml).to include("  syrus-mise-cache:\n")

    # Scope: only the worker needs the mise cache; setup and web do not.
    web_section = compose_yml[/^  web:.*?(?=^  \w)/m] || ""
    setup_section = compose_yml[/^  setup:.*?(?=^  \w)/m] || ""
    expect(web_section).not_to include("syrus-mise-cache")
    expect(setup_section).not_to include("syrus-mise-cache")
  end

  it "mounts the Kubernetes mise cache on worker pods only, not web or preview" do
    expect(deploy).to include('ensure_mise_cache "$label" "$kubeconfig" "$namespace"')
    expect(deploy).to include('patch_mise_mount "$kubeconfig" "$namespace" "deployment" "syrus-worker-home"')
    expect(deploy).to include('patch_mise_mount "$kubeconfig" "$namespace" "daemonset" "syrus-worker-compute"')
    expect(deploy).to include('MISE_CACHE_HOST_PATH="${MISE_CACHE_HOST_PATH:-/data/syrus-mise-cache}"')
    expect(deploy).to include('"hostPath"')
    expect(deploy).to include('"mountPath": "/opt/mise"')
    expect(deploy).to include('"readOnly": false')
    expect(deploy).not_to include('patch_mise_mount "$kubeconfig" "$namespace" "deployment" "syrus-web"')
    expect(deploy).not_to include('patch_mise_mount "$kubeconfig" "$namespace" "deployment" "syrus-preview"')
  end

  it "suspends mysql backups and prints rollout diagnostics during deploys" do
    expect(deploy).to include('MYSQL_BACKUP_CRONJOB="${MYSQL_BACKUP_CRONJOB:-syrus-mysql-backup}"')
    expect(deploy).to include('suspend_mysql_backup "$kubeconfig" "$namespace" "$label"')
    expect(deploy).to include('resume_mysql_backup "$kubeconfig" "$namespace" "$label"')
    expect(deploy).to include('drain_mysql_backup_pods "$kubeconfig" "$namespace" "$label"')
    expect(deploy).to include('running_mysql_backup_jobs()')
    expect(deploy).to include('kubectl patch cronjob "$MYSQL_BACKUP_CRONJOB"')
    expect(deploy).to include('active mysql backup still running')
    expect(deploy).to include('wait_for_rollout_target "$label" "$kubeconfig" "$namespace" "$dep"')
    expect(deploy).to include("set +e\n    KUBECONFIG=\"$kubeconfig\" kubectl rollout status")
    expect(deploy).to include("status=$?\n    set -e")
    expect(deploy).to include('diagnose_rollout_target_full "$label" "$kubeconfig" "$namespace" "$target"')
    expect(deploy).to include('kubectl describe pods')
    expect(deploy).to include('kubectl logs')
  end

  it "keeps the worker free of the Tailscale-only privileges/devices now owned by the privileged service lane" do
    # Regression: the worker used to carry cap_add: [NET_ADMIN, NET_RAW] and a
    # /dev/net/tun device grant solely so it could spawn tailscaled in-process.
    # That daemon now runs in its own container, started through Plugin
    # Runtime's privileged lane (plugins/plugin_runtime/container/internal/privileged),
    # which grants those capabilities dynamically via the Docker API -- never
    # through a compose-declared cap_add/devices block. No service in this
    # file should statically request them, and the worker specifically must
    # stay unprivileged. (Explanatory prose mentioning NET_ADMIN/NET_RAW in
    # comments is fine -- only real YAML keys are asserted against here.)
    expect(compose_yml).not_to include("cap_add:")
    expect(compose_yml).not_to include("devices:")
    expect(compose_yml).not_to include("privileged: true")
    expect(compose_yml).not_to include("/dev/net/tun")

    worker_section = compose_yml[/^  worker:.*?(?=^  \w)/m] || ""
    expect(worker_section).not_to be_empty
    expect(worker_section).not_to include("cap_add")
    expect(worker_section).not_to include("NET_ADMIN")
    expect(worker_section).not_to include("NET_RAW")
    expect(worker_section).not_to include("privileged")
  end

  # verify_pushed authenticates through the docker credential store, so a
  # --skip-build run that never logs in fails on every tag -- including tags an
  # earlier run definitely pushed -- and reports them as missing from GHCR.
  it "logs into the registry on the --skip-build path before verifying tags" do
    marker = deploy.index("skipping build/push (--skip-build)")
    expect(marker).not_to be_nil

    branch_start = deploy.rindex("\nelse\n", marker)
    branch_end = deploy.index("\nfi\n", marker)
    skip_block = deploy[branch_start...branch_end]

    expect(skip_block).to include('syrus_ghcr_login "$GHCR_USER" "$GHCR_TOKEN"')
    expect(skip_block.index("syrus_ghcr_login")).to be < skip_block.index('verify_pushed "${REGISTRY}"')
  end

  # The post-build prune only runs when the build succeeds, so a failed deploy
  # used to leave its cache behind and tighten the next preflight -- a 12GB
  # cache refilled across two failed builds and took the volume from 31GB free
  # to 14GB, at which point no deploy could start. Running out of disk is what
  # prevents the cleanup that would free the disk.
  it "reclaims build cache before the preflight, not only after a successful build" do
    build = deploy[/if \[ "\$SKIP_BUILD" = false \]; then.*?\nelse/m]

    expect(build).to include("syrus_docker_reclaim_for_preflight")
    expect(build.index("syrus_docker_reclaim_for_preflight")).to be < build.index("syrus_docker_require_free_space")
  end

  # Gated on the same figure the preflight demands, so a deploy with room to
  # spare keeps its warm cache instead of paying for a cold build every time.
  it "only reclaims when the measured free space is below the preflight's target" do
    reclaim = shell_function(helper, "syrus_docker_reclaim_for_preflight")

    expect(reclaim).to include("SYRUS_DOCKER_MIN_BUILD_FREE_GB")
    expect(reclaim).to include("syrus_docker_available_gb")
    expect(reclaim).to match(/avail_gb.*-ge.*target_gb/)
  end

  # `--min-free-space` was tried and does not reach the target: measured on a
  # volume with 15GB free and an 11.4GB fully-reclaimable cache it freed 0.67GB
  # and stopped, because BuildKit applies the figure to its own accounting
  # rather than the filesystem. An `until` window is wrong for the same reason
  # it exists -- it excludes cache a build that just failed wrote.
  it "reclaims unconditionally once it has decided to, rather than by a cache-size hint" do
    reclaim = shell_function(helper, "syrus_docker_reclaim_for_preflight")

    expect(reclaim).to include("docker builder prune -f")
    expect(reclaim).not_to include("--min-free-space")
    expect(reclaim).not_to include("--filter")
  end

  # The reclaim and the preflight must never disagree about how much room there
  # is, or one will prune for a target the other does not recognise.
  it "measures free space the same way the preflight does" do
    expect(helper).to include("syrus_docker_available_gb()")

    preflight = shell_function(helper, "syrus_docker_require_free_space")
    expect(preflight).to include("syrus_docker_available_gb")
    # Not a second, independently drifting measurement of its own.
    expect(preflight).not_to include("df -k")
  end

  # A FIFO in the build context stalls `docker build` forever during context
  # transfer: it opens the pipe, waits for a writer that never comes, and
  # reports nothing -- no error, no progress, no CPU. A killed ProcessRunner
  # leaves exactly that behind, and git never lists non-regular files, so the
  # debris is invisible to `git status` and to anything reasoning about the
  # context from git. One such leftover cost a full night of deploys.
  #
  # Driven off ProcessRunner's own prefixes so the two cannot drift: a new
  # pipe-directory prefix without a matching exclusion fails here.
  it "excludes ProcessRunner's named-pipe scratch directories from the build context" do
    # Read from source rather than loading the class: this file runs on
    # spec_helper, without Rails autoloading.
    declared = File.read(File.join(root, "app/services/process_runner.rb"))[/STALE_PIPE_DIR_PREFIXES = %w\[(.*?)\]/m, 1]
    prefixes = declared.to_s.split

    expect(prefixes).not_to be_empty, "could not read STALE_PIPE_DIR_PREFIXES from ProcessRunner"
    prefixes.each do |prefix|
      expect(dockerignore).to include("#{prefix}*"), "`.dockerignore` does not exclude #{prefix}*"
    end
  end

  it "tracks suspended rollout controls so failures resume them" do
    expect(deploy).to include("trap cleanup_rollout_controls EXIT")
    expect(deploy).to include('ACTIVE_FLUX_KUBECONFIG="$kubeconfig"')
    expect(deploy).to include('ACTIVE_BACKUP_KUBECONFIG="$kubeconfig"')
    expect(deploy).to include('ACTIVE_FLUX_KUBECONFIG=""')
    expect(deploy).to include('ACTIVE_BACKUP_KUBECONFIG=""')
  end
end
