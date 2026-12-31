# frozen_string_literal: true

require "yaml"
require "spec_helper"

# The TEST BUILD pipeline (.github/workflows/test-build.yml). Its contract
# is the inverse of release.yml's: every component is DETERMINISTICALLY built —
# the backend image is pushed to GHCR under a collision-proof test tag, and the
# signed desktop app pins that exact tag — while publishing is structurally
# impossible (contents: read, no gh release, :latest untouched). The invariants
# here are the ones that would quietly turn a test build into a shadow release
# (or a broken artifact) if broken.
#
# test-build.yml is a THIN caller of the shared build spine: it computes the
# test identifiers (prepare), publishes the plugin service images under the
# test tag (plugin-images), and calls the reusable _build-app.yml module with
# test parameters. The build/sign steps themselves live in the module, shared
# with release.yml — so assertions about HOW a component is built read the
# module, and assertions about the test-specific inputs read the thin caller.
RSpec.describe "desktop test-build pipeline" do
  let(:repo_root) { File.expand_path("../..", __dir__) }
  let(:workflow_path) { File.join(repo_root, ".github/workflows/test-build.yml") }
  let(:workflow_text) { File.read(workflow_path, encoding: "UTF-8") }
  let(:workflow) { YAML.safe_load(workflow_text) }
  # The shared build spine both Release and Test build call.
  let(:build_path) { File.join(repo_root, ".github/workflows/_build-app.yml") }
  let(:build_text) { File.read(build_path, encoding: "UTF-8") }
  let(:build_yaml) { YAML.safe_load(build_text) }

  def build_step(job, command)
    build_yaml.fetch("jobs").fetch(job).fetch("steps").find { |step| step["run"].to_s.match?(command) } ||
      raise("Missing #{command} in #{job}")
  end

  let(:build_step_backend) { build_step("build-backend", /^\s*bin\/publish-image /) }
  let(:push_step) { build_step("build-backend", /^\s*docker buildx build /) }
  let(:package_step) { build_step("build-mac", /npm --prefix desktop run build/) }

  it "runs on demand and nightly, with a deliberately small input surface" do
    # `on:` parses as the boolean key true.
    triggers = workflow[true]
    # No `push`: a test build is a rehearsal, never something every commit
    # triggers. Adding a trigger beyond these two needs review against that.
    expect(triggers.keys).to contain_exactly("workflow_dispatch", "schedule")
    inputs = triggers.dig("workflow_dispatch", "inputs")
    expect(inputs.keys).to contain_exactly("run_integration_tests")
    expect(inputs.dig("run_integration_tests", "type")).to eq("boolean")
    expect(inputs.dig("run_integration_tests", "default")).to eq(true)

    crons = Array(triggers["schedule"]).map { |entry| entry["cron"] }
    expect(crons.size).to eq(1)
    # Overnight US/Eastern on both sides of the DST shift, and a fixed hour
    # rather than a range -- GitHub spreads load within the hour already.
    expect(crons.first).to match(/\A0 [5-9] \* \* \*\z/)
  end

  # `inputs` is empty on a schedule, so passing `inputs.run_integration_tests`
  # straight through sends "" into a boolean input: the nightly would skip
  # bin/test-docker entirely while still reporting green. The run nobody
  # watches must be the strict one.
  it "keeps the integration gate on for scheduled runs" do
    passed = workflow.dig("jobs", "build", "with", "run_integration_tests").to_s

    expect(passed).to include("github.event_name != 'workflow_dispatch'")
    expect(passed).to include("inputs.run_integration_tests")
    expect(passed).not_to eq("${{ inputs.run_integration_tests }}")
  end

  it "makes publishing structurally impossible: contents read-only, no release, no :latest" do
    # contents: read means creating a tag or GitHub Release cannot happen even
    # if a step tried — the strongest "never publishes" guarantee.
    expect(workflow.dig("permissions", "contents")).to eq("read")
    expect(workflow.dig("permissions", "packages")).to eq("write")
    # No release surface at all in the thin caller.
    expect(workflow_text).not_to include("gh release")
    expect(workflow_text).not_to include("--generate-notes")
    # The module tags both the sha-named primary and the version-named twin
    # (image_extra_tag); :latest never moves — not in the module, not here.
    expect(build_text).to include('docker buildx imagetools create -t "$IMAGE:$VERSION" ${VERSION_TAG:+-t "$IMAGE:$VERSION_TAG"}')
    expect(build_text).not_to match(/imagetools create[^\n]*:latest/)
    expect(workflow_text).not_to match(/imagetools create[^\n]*:latest/)
    # The thin caller passes the version-named twin as the extra tag.
    expect(workflow.dig("jobs", "build", "with", "image_extra_tag")).to eq("${{ needs.prepare.outputs.version_tag }}")
    # Thin caller: prepare, the plugin service images, and the reusable build
    # call. plugin-images pushes to GHCR under the test tag -- the same thing
    # the backend image already does under `packages: write` -- and is NOT a
    # publish job: it creates no release and moves no :latest (asserted above,
    # and --skip-latest is pinned in its own example). Anything beyond these
    # three needs review against this example's premise. `report` only files
    # the nightly-failure issue; its narrower premise is pinned in its own
    # example below.
    expect(workflow["jobs"].keys).to contain_exactly("prepare", "plugin-images", "build", "report")
    # The build spine's jobs live in the shared module.
    expect(build_yaml["jobs"].keys).to include(
      "build-backend", "merge-backend", "build-cli", "build-macos-worker", "build-mac"
    )
  end

  it "reports a red nightly in one tracking issue and closes it on the next green one" do
    report = workflow.dig("jobs", "report")
    script = report.fetch("steps").map { |step| step["run"].to_s }.join("\n")

    # Only scheduled runs report, whatever the build jobs concluded.
    expect(report["if"]).to eq("always() && github.event_name == 'schedule'")
    expect(report["needs"]).to match_array(workflow.fetch("jobs").keys - [ "report" ])
    # The job may touch issues and nothing else -- no contents, no packages.
    expect(report["permissions"]).to eq("issues" => "write")
    # Never the `syrus` trigger label: Syrus must not take the alert as work.
    expect(script).to include('label="nightly-build-failure"')
    expect(script).not_to match(/--label "?syrus/)
    # One open issue at most: comment when it exists, close it when green.
    expect(script).to include("gh issue comment")
    expect(script).to include("gh issue close")
  end

  it "keeps test builds off the release concurrency group and supersedes stale runs" do
    expect(workflow.dig("concurrency", "group")).to include("test-build-")
    expect(workflow.dig("concurrency", "cancel-in-progress")).to eq(true)
  end

  it "only dispatches reviewed main source and gates signing on the protected environment" do
    expect(workflow.dig("jobs", "prepare", "if")).to eq("github.ref == 'refs/heads/main'")
    expect(build_yaml.dig("jobs", "build-mac", "environment")).to eq("release-signing")
    expect(build_text).to include("A signed build is required")
    # The environment is the approval gate; the credentials cross the
    # workflow_call boundary only because this caller passes them. Leaving them
    # to the environment alone resolves every one to the empty string.
    expect(workflow.dig("jobs", "build", "secrets", "CSC_LINK")).to eq("${{ secrets.CSC_LINK }}")
  end

  it "guards the image tag and app version so they can never collide with a release" do
    # test-<short-sha> for the image; the guard step re-asserts the shape and
    # explicitly rejects `latest` and semver-looking tags.
    expect(workflow_text).to include('image_tag="test-$short_sha"')
    expect(workflow_text).to include('^test-[a-f0-9]{7,}$')
    expect(workflow_text).to include('if [ "$IMAGE_TAG" = "latest" ]')
    expect(workflow_text).to include('"$IMAGE_TAG" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+ ]]')
    # The version-named twin tag is guarded to the test- prefix too, so the
    # badge-consistent tag can also never collide with a release tag.
    expect(workflow_text).to include('version_tag="test-$app_version"')
    expect(workflow_text).to include('^test-[0-9]+\.[0-9]+\.[0-9]+-test\.[0-9]+$')
    # The installers carry a -test.<run-number> prerelease over the next
    # patch, so a test app can never be mistaken for a release. (The reverse
    # direction — a test install never auto-updating ONTO a release — is the
    # appUpdates.ts guard, pinned below.)
    expect(workflow_text).to include('-test.$GITHUB_RUN_NUMBER')
    expect(workflow_text).to include('^[0-9]+\.[0-9]+\.[0-9]+-test\.[0-9]+$')
    # The version base mirrors release.yml's prepare: the HIGHER of the newest
    # release tag and the committed desktop/package.json floor, so test builds
    # stay on the right release line during a planned major/minor bump.
    expect(workflow_text).to include(%q{pkg="$(node -p "require('./desktop/package.json').version")"})
    expect(workflow_text).to include(%q{base="$(printf '%s\n%s\n' "${latest_tag:-0.0.0}" "${pkg%%-*}" | sort -V | tail -1)"})
  end

  it "disarms auto-update in both directions" do
    # Direction 1: release installs never see a test build — nothing here is
    # published to the GitHub Releases feed (permissions + the stage_update_feed
    # input pin that below).
    # Direction 2: a test install never replaces ITSELF — a signed test build
    # still carries the baked-in GitHub feed (electron-builder writes
    # app-update.yml regardless of --publish never), and semver orders
    # X.Y.Z-test.N BELOW X.Y.Z, so an armed updater would swap the pinned
    # evaluation for the next published release. The app's updater guard
    # skips auto-update for -test. versions; the classifier's behavior is
    # covered by desktop/src/pinnedTestBuild.test.ts, the wiring is pinned
    # here.
    classifier = File.read(File.join(repo_root, "desktop/electron/pinnedTestBuild.ts"), encoding: "UTF-8")
    expect(classifier).to include('isPinnedTestBuild = (version: string): boolean => /-test\.\d+$/.test(version)')
    app_updates = File.read(File.join(repo_root, "desktop/electron/appUpdates.ts"), encoding: "UTF-8")
    expect(app_updates).to include('import { isPinnedTestBuild } from "./pinnedTestBuild.js"')
    expect(app_updates).to match(/updatesEnabled = \(\)[\s\S]{0,160}!isPinnedTestBuild\(app\.getVersion\(\)\)/)
    expect(File.exist?(File.join(repo_root, "desktop/src/pinnedTestBuild.test.ts"))).to be(true)
  end

  it "builds the backend natively per arch, always pushes by digest, and merges the test tag" do
    # Same native matrix as release.yml — amd64 on ubuntu-latest, arm64 on
    # ubuntu-24.04-arm, NO QEMU. All in the shared module.
    expect(build_text).to include("ubuntu-24.04-arm")
    expect(build_text).not_to include("setup-qemu-action")
    # The legs come from backend_arches (both by default, which is what a test
    # build gets) and each leg's runner follows from its arch.
    expect(build_yaml.dig("jobs", "build-backend", "strategy", "matrix", "arch")).to eq("${{ fromJSON(inputs.backend_arches) }}")
    expect(build_yaml.dig(true, "workflow_call", "inputs", "backend_arches", "default")).to eq('["amd64","arm64"]')
    expect(workflow.dig("jobs", "build", "with")).not_to have_key("backend_arches")
    # A test build passes no backend_runner, so each leg's hosted runner still
    # follows from its arch.
    expect(workflow.dig("jobs", "build", "with")).not_to have_key("backend_runner")
    expect(build_yaml.dig("jobs", "build-backend", "runs-on")).to eq(
      "${{ inputs.backend_runner != '' && fromJSON(inputs.backend_runner) || " \
      "(matrix.arch == 'arm64' && 'ubuntu-24.04-arm' || 'ubuntu-latest') }}"
    )
    # The build goes through bin/publish-image --no-push (integration gate
    # included; run_integration_tests=false maps to its --skip-tests flag).
    expect(build_text).to match(/args=\("\$VERSION" --no-push\)/)
    # Badge consistency (user-reported): the backend must BAKE the app-style
    # version (X.Y.Z-test.N), not the sha tag, and both build sites take it
    # from inputs.version — "app 0.1.4-test.3 · backend 0.1.4-test.3".
    backend_build = build_text[/- name: Build \+ integration-test[\s\S]{0,2400}?bin\/publish-image/]
    expect(backend_build).to match(/VERSION: \$\{\{ inputs\.version \}\}/)
    digest_push = build_text[/- name: Push \$\{\{ matrix\.arch \}\} by digest[\s\S]{0,2400}?SYRUS_VERSION=\$VERSION/]
    expect(digest_push).to match(/VERSION: \$\{\{ inputs\.version \}\}/)
    expect(build_text).to include("--skip-tests")
    # The by-digest push and the manifest merge are gated on the push_image
    # input, not a dry_run flag — and the test caller ALWAYS passes true, so
    # uploading the image is the deterministic outcome this workflow exists for.
    expect(build_text).to include("push-by-digest=true")
    expect(build_text).not_to match(/if:.*dry_run/)
    expect(workflow.dig("jobs", "build", "with", "push_image")).to eq(true)
    push_step = build_yaml.dig("jobs", "build-backend", "steps").find { |s| s["name"] == "Push ${{ matrix.arch }} by digest" }
    # ...for the release image set: the default, and what this caller gets
    # (deploy-images.yml is the only caller asking for image_set: deploy).
    expect(push_step["if"]).to eq("inputs.push_image && inputs.image_set == 'release'")
    expect(build_yaml.dig("jobs", "merge-backend", "if")).to eq("inputs.push_image && inputs.image_set == 'release'")
    expect(build_yaml.dig(true, "workflow_call", "inputs", "image_set", "default")).to eq("release")
    expect(workflow.dig("jobs", "build", "with")).not_to have_key("image_set")
    # The merged manifest is verified pullable through the shared helper.
    expect(build_text).to include('syrus_verify_pushed "$IMAGE" "$VERSION"')
    # Test builds write their OWN registry cache refs. bin/publish-image's
    # --cache-to mode=max REPLACES the tag it writes, so pointing a test build
    # at release.yml's shared buildcache-<arch> tags would let a divergent
    # test branch evict the warm cache the next real release depends on. The
    # module appends -<arch> to whatever cache_ref_prefix the caller passes;
    # the test caller passes the buildcache-test prefix.
    expect(workflow.dig("jobs", "build", "with", "cache_ref_prefix")).to eq("ghcr.io/tkadauke/syrus-backend:buildcache-test")
    cache = "${{ inputs.cache_ref_prefix }}-${{ matrix.arch }}"
    expect(build_step_backend.dig("env", "SYRUS_DOCKER_CACHE_REF")).to eq(cache)
    expect(push_step.dig("env", "CACHE_REF")).to eq(cache)
  end

  it "derives SYRUS_BUILT_AT from the source, never the wall clock, in both build and push" do
    # Same deterministic expression as a release (HEAD's committer date, UTC)
    # in the publish-image build step AND the by-digest push step, so both
    # arch images and the desktop stamp agree on one instant. Shared module.
    git_stamp = %q{SYRUS_BUILT_AT="$(TZ=UTC git show -s --format=%cd --date=format-local:'%Y-%m-%dT%H:%M:%SZ' HEAD)"}
    [ build_step_backend, push_step ].each { |step| expect(step.fetch("run")).to include(git_stamp) }
    expect(build_text).not_to include('SYRUS_BUILT_AT="$(date')
    expect(build_text).not_to include('SYRUS_BUILT_AT=${SYRUS_BUILT_AT:-}')
    # The push rebuild must stay a cache hit of the tested build — identical
    # build args (the lockstep rule, pinned in docker_image_scripts_spec).
    expect(build_text).to include('--build-arg "GIT_SHA=$(git rev-parse --short HEAD)"')
    expect(build_text).to include('--build-arg "SYRUS_VERSION=$VERSION"')
    expect(build_text).to include('--build-arg "SYRUS_BUILT_AT=$SYRUS_BUILT_AT"')
  end

  it "pins the pushed test image into the desktop app and verifies the pin" do
    # The module reads SYRUS_BACKEND_IMAGE from the backend_image_pin input in
    # the desktop build step — overriding stage-backend-assets.mjs's
    # version-derived pin, which would otherwise be :<app_version>, a tag that
    # never exists. The test caller pins the VERSION-NAMED tag so the in-app
    # badge reads identically for app and backend (the module bakes the
    # app-style version as SYRUS_VERSION: app 0.1.4-test.1 · backend
    # 0.1.4-test.1); the version-named tag is registry addressing.
    expect(package_step.dig("env", "SYRUS_BACKEND_IMAGE")).to eq("${{ inputs.backend_image_pin }}")
    expect(workflow.dig("jobs", "build", "with", "backend_image_pin")).to eq(
      "ghcr.io/tkadauke/syrus-backend:${{ needs.prepare.outputs.version_tag }}"
    )
    # Desktop builds in parallel with the backend — the pin is a string, not a
    # pull; merge-backend pushes the image concurrently and it exists by run
    # completion. (Parallelism is pinned in its own example.)
    # ...and each verify step asserts the sealed manifest actually carries it.
    expect(build_text).to include('grep -qF "\"image\": \"$BACKEND_IMAGE\"" "$APP/Contents/Resources/backend/manifest.json"')
  end

  # A test build that bakes a backend pin but publishes no plugin images is not
  # installable: install.sh derives the Plugin Runtime image from the pin's tag
  # (`syrus-plugin-runtime:${IMAGE##*:}` for any ghcr syrus-backend pin), so it
  # asks for a tag only this job creates. The manager failing to pull takes
  # git-mirror, browser and whisper-stt down with it, because it is what starts
  # them.
  it "publishes plugin images under the same tag the baked backend pin derives" do
    plugin_job = workflow.dig("jobs", "plugin-images")
    expect(plugin_job).not_to be_nil, "test builds must publish plugin images or they cannot install"

    publish_step = plugin_job.fetch("steps").find { |step| step["run"].to_s.include?("bin/publish-plugin-images") }
    expect(publish_step).not_to be_nil

    # The tag must be the SAME one backend_image_pin bakes in (version_tag),
    # not the sha-shaped image_tag -- that is the tag install.sh derives from.
    pin = workflow.dig("jobs", "build", "with", "backend_image_pin")
    expect(pin).to include("version_tag")
    expect(publish_step.fetch("env").fetch("VERSION_TAG")).to eq("${{ needs.prepare.outputs.version_tag }}")
    expect(publish_step.fetch("run")).to include('"$VERSION_TAG"')

    # Never move a plugin image's :latest from a test build -- that pointer
    # belongs to the release channel, and imageCleanup keys off it.
    expect(publish_step.fetch("run")).to include("--skip-latest")

    # Attacker-influenceable values reach `run:` through env, never inline
    # interpolation -- the same rule the rest of this workflow follows.
    expect(publish_step.fetch("run")).not_to include("${{")
  end

  it "signs test builds exactly like a release (guards, preflights, forced signing)" do
    # All shared with the release through the module.
    expect(build_text.scan("A signed build is required").length).to be >= 1
    expect(build_text.scan("-c.forceCodeSigning=true").length).to be >= 1
    expect(build_text).to include("Preflight: Apple signing credentials")
    expect(build_text).to include("xcrun stapler validate")
    # SYRUS_RELEASE_BUILD arms stage-cli's hard-fail and release DMG naming in
    # the desktop job, and Go is pinned so the hard-fail never fires.
    expect(package_step.dig("env", "SYRUS_RELEASE_BUILD")).to eq("1")
    # Every job that compiles the CLI pins Go from cli/go.mod -- the CLI and
    # desktop builds, and the backend build's plugin-dev acceptance test.
    %w[build-cli build-mac build-backend].each do |job|
      setup_go = build_yaml.dig("jobs", job, "steps").find { |step| step["uses"].to_s.start_with?("actions/setup-go@") }
      expect(setup_go&.dig("with", "go-version-file")).to eq("cli/go.mod"), "#{job} does not pin Go"
      expect(setup_go.dig("with", "cache-dependency-path")).to eq("cli/go.sum")
    end
    expect(build_text).to include("grep -qF 'stage-cli: Go toolchain not found'")
    # Stage only — nothing ever publishes from a build.
    expect(build_text).to include("--publish never")
    expect(build_text).not_to include("--publish always")
  end

  # `syrus plugin dev` boots the backend image. Its Docker acceptance test
  # must exercise the image this run built -- the published :latest predates
  # the commit, so a CLI change that needs new backend behaviour could never
  # pass a release until it had already shipped.
  it "runs the CLI plugin dev acceptance test against the image it just built" do
    steps = build_yaml.dig("jobs", "build-backend", "steps")
    build_index = steps.index { |step| step["name"].to_s.start_with?("Build + integration-test") }
    acceptance_index = steps.index { |step| step["name"].to_s.start_with?("CLI plugin dev integration test") }
    acceptance = steps.fetch(acceptance_index)

    expect(acceptance_index).to be > build_index
    expect(acceptance.dig("env", "SYRUS_PLUGIN_DEV_INTEGRATION_IMAGE")).to eq("ghcr.io/tkadauke/syrus-backend:latest")
    expect(acceptance["run"]).to include("go test -count=1 -run '^TestPluginDevDockerIntegration'")
    expect(acceptance["if"]).to eq("inputs.image_set == 'release' && inputs.run_integration_tests")
    # In CI the test never pulls a published image on its own.
    test_source = File.read(File.join(repo_root, "cli/cmd/plugin_dev_docker_test.go"), encoding: "UTF-8")
    expect(test_source).not_to include("runtime.Pull(")
  end

  it "cross-compiles and stages the CLI tarballs like a real release" do
    # The Linux CLI is a shippable component too: bin/release-cli runs
    # `go test ./...`, cross-compiles linux/amd64 + arm64 tarballs, and writes
    # SHA256SUMS-cli.txt. A test build must prove it builds. Shared module.
    expect(build_yaml.dig("jobs", "build-cli", "steps")).to be_an(Array)
    expect(build_text).to match(%r{run: bin/release-cli "\$TAG"})
    expect(build_text).to include("TAG: v${{ inputs.version }}")
    expect(build_text).to include("path: dist/releases/v${{ inputs.version }}/cli/")
    # Gated only on build_apps, which defaults to true and which neither the
    # release nor the test caller turns off, so for both build-cli is
    # unconditional. Only deploy-images.yml, which ships no CLI, skips it.
    expect(build_yaml.dig("jobs", "build-cli", "if")).to eq("inputs.build_apps")
    expect(build_yaml.dig(true, "workflow_call", "inputs", "build_apps", "default")).to eq(true)
    expect(workflow.dig("jobs", "build", "with")).not_to have_key("build_apps")
    # The test caller feeds the CLI tag off the -test. app version.
    expect(workflow.dig("jobs", "build", "with", "version")).to eq("${{ needs.prepare.outputs.app_version }}")
  end

  it "uploads versioned artifacts to the run only — no permalinks, no update feed" do
    # The versioned .dmg / CLI tarballs land as workflow-run artifacts with a
    # 14-day retention and hard-fail if the build produced
    # nothing. Retention + hard-fail are module-level; the test caller sets 14.
    expect(workflow.dig("jobs", "build", "with", "artifact_retention_days")).to eq(14)
    expect(workflow.dig("jobs", "build", "with", "artifact_prefix")).to eq("test-staged")
    uploads = build_yaml.fetch("jobs").values.flat_map { |job| Array(job["steps"]) }.select do |step|
      step["uses"].to_s.start_with?("actions/upload-artifact@") &&
        step.dig("with", "name").to_s.start_with?("${{ inputs.artifact_prefix }}-")
    end
    expect(uploads.map { |step| step.dig("with", "name") }).to include("${{ inputs.artifact_prefix }}-mac", "${{ inputs.artifact_prefix }}-cli")
    uploads.each do |step|
      expect(step.fetch("with")).to include("if-no-files-found" => "error", "retention-days" => "${{ inputs.artifact_retention_days }}")
    end
    # A test build stages ONLY the versioned DMG (the else branch of the
    # stage_update_feed gate). Filenames carry the channel product name — the
    # test caller passes channel: test, so $PRODUCT is "Syrus Test" at runtime.
    expect(build_text).to match(%r{cp "desktop/out/\$PRODUCT-\$VERSION-universal\.dmg" "\$RUNNER_TEMP/staged/"})
    # The channel-feeding staging (stable-name aliases + latest-mac.yml /
    # .blockmap) is gated on stage_update_feed, which the test
    # caller turns OFF — so a test build never feeds the update channel.
    expect(workflow.dig("jobs", "build", "with", "stage_update_feed")).to eq(false)
    # …and the module's guard has the right polarity: the permalink aliases +
    # update-feed files are copied ONLY inside the STAGE_FEED=true branch.
    expect(build_step("build-mac", /\$STAGE_FEED/).dig("env", "STAGE_FEED")).to eq("${{ inputs.stage_update_feed }}")
    mac_stage = build_text[/if \[ "\$STAGE_FEED" = "true" \]; then[\s\S]{0,700}?else/]
    expect(mac_stage).to include("latest-mac.yml")
    expect(mac_stage).to include('staged/$PRODUCT.dmg"')

    # The failure-diagnostics artifact must stay OUTSIDE the caller's
    # `<prefix>-*` namespace: release's publish downloads `pattern: staged-*`
    # with merge-multiple and attaches every file to the PUBLIC Release, and
    # artifacts persist across re-run attempts.
    expect(build_text).to include("name: mac-diagnostics-${{ inputs.artifact_prefix }}")
    expect(build_text).not_to include("name: ${{ inputs.artifact_prefix }}-mac-diagnostics")
  end

  it "never inlines the computed tag/version into shell bodies" do
    # Same rule as release.yml: attacker-influenceable values reach run:
    # bodies only via env, never inline ${{ }} interpolation. Walk the parsed
    # YAML of BOTH the thin caller and the shared module so EVERY run: value is
    # covered — the module owns the build bodies that handle the tags/version.
    [ workflow, build_yaml ].each do |wf|
      bodies = wf.fetch("jobs").values.flat_map { |job| Array(job["steps"]).filter_map { |step| step["run"] } }
      expect(bodies).not_to be_empty
      bodies.each { |body| expect(body).not_to match(/\$\{\{\s*(?:needs|inputs)\./) }
    end
  end

  it "documents the test-build runbook next to the release one" do
    runbook = File.read(File.join(repo_root, "docs/releasing.md"), encoding: "UTF-8")
    expect(runbook).to include("test-build.yml")
    expect(runbook).to include("gh workflow run test-build.yml --ref")
    expect(runbook).to include("test-staged-mac")
    expect(runbook).to include("test-staged-cli")
    # The tag scheme and retention are the operator-facing contract.
    expect(runbook).to match(/test-<short-sha>|test-<sha>/)
    expect(runbook).to include("14 days")
  end

  it "builds desktop in parallel with the backend (no merge-backend gate)" do
    # The manifest pin is a string match, not a docker pull, so the desktop
    # job never needs the image to exist yet — gating it on merge-backend
    # serialized ~5 min of pure waiting. In the module build-mac carries NO
    # needs, so it starts immediately alongside build-backend; only merge-backend
    # waits on the backend. Same posture as release.yml.
    expect(build_yaml.dig("jobs", "build-mac", "needs")).to be_nil
    expect(build_yaml.dig("jobs", "merge-backend", "needs")).to eq("build-backend")
  end
end
