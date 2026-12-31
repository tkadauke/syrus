# frozen_string_literal: true

require_relative "deploy_helper"
require "yaml"

# .github/workflows/deploy-images.yml and the half of the shared build spine it
# uses. bin/deploy --from-github finds the run by its name, downloads its
# artifact by name and checks tags of a fixed length, so the workflow and
# lib/deploy have to agree on all three -- asserted here rather than trusted.
RSpec.describe "the deploy-images workflow" do
  let(:root) { DeploySpec::ROOT }
  let(:text) { File.read(File.join(root, ".github/workflows/deploy-images.yml")) }
  let(:workflow) { YAML.safe_load(text) }
  let(:spine_text) { File.read(File.join(root, ".github/workflows/_build-app.yml")) }
  let(:spine) { YAML.safe_load(spine_text) }
  let(:build) { workflow.dig("jobs", "build") }
  let(:backend_steps) { spine.dig("jobs", "build-backend", "steps") }

  # bin/deploy --from-github dispatches the build of the commit it deploys;
  # nothing else starts one, so commits nobody deploys are never built.
  it "builds only on dispatch, for a full sha of a commit on main" do
    triggers = workflow[true]

    expect(triggers.keys).to eq([ "workflow_dispatch" ])
    sha = triggers.dig("workflow_dispatch", "inputs", "sha")
    expect(triggers.dig("workflow_dispatch", "inputs").keys).to eq([ "sha" ])
    expect(sha).to include("required" => true, "type" => "string")
    expect(sha).not_to have_key("default")
    expect(workflow.dig("jobs", "resolve", "if")).to eq("github.ref == 'refs/heads/main'")
    resolve = workflow.dig("jobs", "resolve", "steps").map { |step| step["run"].to_s }.join("\n")
    expect(resolve).to include("^[0-9a-f]{40}$", "git merge-base --is-ancestor")
    expect(resolve).not_to include("GITHUB_SHA")
  end

  it "names each run after the full commit, which is how bin/deploy finds it" do
    expect(workflow["run-name"]).to eq("#{Deploy::GithubImages::RUN_TITLE_PREFIX}${{ inputs.sha }}")
    expect(Deploy::Config.new(env: {}).github_images_workflow).to eq("deploy-images.yml")
  end

  # One group per commit, never cancelled: a second dispatch of a commit waits
  # for the first rather than building beside it; other commits queue.
  it "never builds one commit twice at once, and never cancels a build" do
    expect(workflow.dig("concurrency", "group")).to eq("deploy-images-${{ inputs.sha }}")
    expect(workflow.dig("concurrency", "cancel-in-progress")).to be(false)
  end

  describe "the dedicated self-hosted runner" do
    let(:labels) { %w[self-hosted linux x64 syrus-deploy-images] }

    it "runs both jobs there, so a deploy never waits for a hosted runner" do
      expect(workflow.dig("jobs", "resolve", "runs-on")).to eq(labels)
      expect(JSON.parse(build.dig("with", "backend_runner"))).to eq(labels)
    end

    it "keeps the spine's matrix and arch logic, overriding only the runner" do
      backend = spine.dig("jobs", "build-backend")
      expect(backend.dig("strategy", "matrix", "arch")).to eq("${{ fromJSON(inputs.backend_arches) }}")
      expect(backend["runs-on"]).to eq(
        "${{ inputs.backend_runner != '' && fromJSON(inputs.backend_runner) || " \
        "(matrix.arch == 'arm64' && 'ubuntu-24.04-arm' || 'ubuntu-latest') }}"
      )
      expect(spine.dig(true, "workflow_call", "inputs", "backend_runner", "default")).to eq("")
    end

    # Release and test builds pass no runner, so they stay on hosted runners.
    it "is never asked for by the release or test-build callers" do
      %w[release.yml test-build.yml].each do |file|
        caller_workflow = YAML.safe_load(File.read(File.join(root, ".github/workflows", file)))
        expect(caller_workflow.dig("jobs", "build", "with")).not_to have_key("backend_runner")
      end
      label_users = Dir[File.join(root, ".github/workflows/*.yml")].select { |f| File.read(f).include?("syrus-deploy-images") }
      expect(label_users.map { |f| File.basename(f) }).to contain_exactly("deploy-images.yml", "cluster-images.yml")
    end

    it "skips the hosted-runner disk reclaim, which would wipe the warm Docker cache" do
      reclaim = backend_steps.find { |s| s["name"] == "Free disk space" }
      expect(reclaim["if"]).to eq("runner.environment == 'github-hosted'")

      tidy = backend_steps.find { |s| s["name"] == "Tidy the self-hosted Docker cache" }
      expect(tidy["if"]).to eq("runner.environment == 'self-hosted'")
      expect(tidy["run"]).to include("docker image prune", "docker buildx rm --keep-state syrus-persistent")
      expect(tidy["run"]).not_to include("volume prune", "system prune")
    end

    it "keeps a persistent buildx builder there, and a throwaway one on hosted runners" do
      buildx = backend_steps.find { |s| s["uses"].to_s.start_with?("docker/setup-buildx-action") }
      expect(buildx["with"]).to eq(
        "name" => "${{ runner.environment == 'self-hosted' && 'syrus-persistent' || '' }}",
        "keep-state" => "${{ runner.environment == 'self-hosted' }}"
      )
      step = backend_steps.find { |s| s["id"] == "deploy-images" }
      expect(step.dig("env", "KEEP_BUILD_CACHE")).to eq("${{ runner.environment == 'self-hosted' }}")
      expect(step["run"]).to include("--keep-build-cache")
      expect(File.read(File.join(root, "bin/build-deploy-images"))).to include('when "--keep-build-cache"')
    end

    it "installs the Ruby bin/build-deploy-images needs when the runner has none" do
      names = backend_steps.map { |s| s["name"] }
      ruby = backend_steps.find { |s| s["name"] == "Ensure Ruby for bin/build-deploy-images" }
      expect(ruby["if"]).to eq("inputs.image_set != 'release'")
      expect(ruby["run"]).to include('Gem::Version.new("3.1")', "apt-get install", "ruby")
      expect(names.index(ruby["name"])).to be < names.index("Build + push the bin/deploy image set (native ${{ matrix.arch }})")
    end
  end

  it "can push packages and nothing else" do
    expect(workflow["permissions"]).to eq("contents" => "read", "packages" => "write")
  end

  # One build definition: the release spine's backend job, asked for the
  # deploy image set, amd64 only, with the apps and their signing switched off.
  it "is a thin caller of the shared spine's backend job" do
    expect(build["uses"]).to eq("./.github/workflows/_build-app.yml")
    expect(build["with"]).to include(
      "image_set" => "deploy", "backend_arches" => '["amd64"]', "build_apps" => false,
      "push_image" => true, "ref" => "${{ needs.resolve.outputs.sha }}"
    )
    expect(build).not_to have_key("secrets")
    expect(text).not_to match(/docker (buildx )?build/)
  end

  it "reads the release build cache without writing it" do
    expect(build.dig("with", "cache_ref_prefix")).to eq("ghcr.io/tkadauke/syrus-backend:buildcache")
    step = backend_steps.find { |s| s["id"] == "deploy-images" }
    expect(step["env"]["RELEASE_CACHE_PREFIX"]).to eq("${{ inputs.cache_ref_prefix }}")
    expect(step["run"]).to include("--release-cache-prefix")
  end

  it "builds through bin/build-deploy-images and uploads the manifest bin/deploy downloads" do
    step = backend_steps.find { |s| s["id"] == "deploy-images" }
    expect(step["if"]).to eq("inputs.image_set != 'release'")
    expect(step["run"]).to include("bin/build-deploy-images", "$RUNNER_TEMP/#{Deploy::GithubImages::MANIFEST_FILE}")
    expect(File.executable?(File.join(root, "bin/build-deploy-images"))).to be(true)

    upload = backend_steps.find { |s| s["name"] == "Upload the deploy image manifest" }
    expect(upload["if"]).to eq("inputs.image_set != 'release'")
    expect(upload.dig("with", "name")).to eq("${{ inputs.artifact_prefix }}-images")
    expect("#{build.dig("with", "artifact_prefix")}-images").to eq(Deploy::GithubImages::ARTIFACT)
    expect(upload.dig("with", "path")).to end_with("/#{Deploy::GithubImages::MANIFEST_FILE}")
    expect(upload.dig("with", "if-no-files-found")).to eq("error")
  end

  it "exposes the digests as a workflow output too" do
    expect(spine.dig("jobs", "build-backend", "outputs", "deploy_manifest")).to eq("${{ steps.deploy-images.outputs.manifest }}")
    expect(spine.dig(true, "workflow_call", "outputs", "deploy_manifest", "value"))
      .to eq("${{ jobs.build-backend.outputs.deploy_manifest }}")
  end

  it "builds the requested commit with the history git describe needs" do
    checkout = backend_steps.first
    expect(checkout["uses"]).to eq("actions/checkout@v7")
    expect(checkout.dig("with", "ref")).to eq("${{ inputs.ref }}")
    expect(checkout.dig("with", "fetch-depth")).to eq("${{ inputs.image_set != 'release' && '0' || '1' }}")
  end

  it "skips every release-only job and step for the deploy image set" do
    %w[build-cli build-macos-worker build-mac].each do |job|
      expect(spine.dig("jobs", job, "if")).to eq("inputs.build_apps")
    end
    expect(spine.dig("jobs", "merge-backend", "if")).to eq("inputs.push_image && inputs.image_set == 'release'")
    roles = [ /integration-test/, /by digest/, /Upload digest/, /Upload plugin test digest/ ]
    release_steps = backend_steps.select { |step| Regexp.union(roles).match?(step["name"]) }
    roles.each { |role| expect(release_steps.map { |step| step["name"] }).to include(a_string_matching(role)) }
    release_steps.each { |s| expect(s["if"]).to include("inputs.image_set == 'release'") }
  end

  # The tag GitHub writes is the tag --from-github pins.
  it "tags with the same fixed-length SHA bin/deploy --from-github computes" do
    script = File.read(File.join(root, "bin/build-deploy-images"))

    expect(script).to include('revision: "HEAD"')
    expect(Deploy::Repo::GITHUB_TAG_LENGTH).to eq(10)
  end
end
