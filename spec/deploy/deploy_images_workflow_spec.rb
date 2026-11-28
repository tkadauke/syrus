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

  it "builds every push to main, and any commit on demand" do
    triggers = workflow[true]

    expect(triggers.keys).to contain_exactly("push", "workflow_dispatch")
    expect(triggers.dig("push", "branches")).to eq([ "main" ])
    expect(triggers.dig("workflow_dispatch", "inputs").keys).to eq([ "sha" ])
    expect(workflow.dig("jobs", "resolve", "if")).to eq("github.ref == 'refs/heads/main'")
    resolve = workflow.dig("jobs", "resolve", "steps").map { |step| step["run"].to_s }.join("\n")
    expect(resolve).to include("^[0-9a-f]{40}$", "git merge-base --is-ancestor")
  end

  it "names each run after the full commit, which is how bin/deploy finds it" do
    expect(workflow["run-name"]).to eq("#{Deploy::GithubImages::RUN_TITLE_PREFIX}${{ inputs.sha || github.sha }}")
    expect(Deploy::Config.new(env: {}).github_images_workflow).to eq("deploy-images.yml")
  end

  it "never cancels a commit's build for a newer push" do
    expect(workflow.dig("concurrency", "group")).to eq("deploy-images-${{ inputs.sha || github.sha }}")
    expect(workflow.dig("concurrency", "cancel-in-progress")).to be(false)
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
    expect(step["if"]).to eq("inputs.image_set == 'deploy'")
    expect(step["run"]).to include("bin/build-deploy-images", "$RUNNER_TEMP/#{Deploy::GithubImages::MANIFEST_FILE}")
    expect(File.executable?(File.join(root, "bin/build-deploy-images"))).to be(true)

    upload = backend_steps.find { |s| s["name"] == "Upload the deploy image manifest" }
    expect(upload["if"]).to eq("inputs.image_set == 'deploy'")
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
    expect(checkout.dig("with", "fetch-depth")).to eq("${{ inputs.image_set == 'deploy' && '0' || '1' }}")
  end

  it "skips every release-only job and step for the deploy image set" do
    %w[build-cli build-macos-worker build-mac].each do |job|
      expect(spine.dig("jobs", job, "if")).to eq("inputs.build_apps")
    end
    expect(spine.dig("jobs", "merge-backend", "if")).to eq("inputs.push_image && inputs.image_set == 'release'")
    release_steps = backend_steps.select { |s| s["name"].to_s.match?(/integration-test|by digest|Upload (plugin test )?digest/) }
    expect(release_steps.size).to eq(4)
    release_steps.each { |s| expect(s["if"]).to include("inputs.image_set == 'release'") }
  end

  # The tag GitHub writes is the tag --from-github pins.
  it "tags with the same fixed-length SHA bin/deploy --from-github computes" do
    script = File.read(File.join(root, "bin/build-deploy-images"))

    expect(script).to include('revision: "HEAD"')
    expect(Deploy::Repo::GITHUB_TAG_LENGTH).to eq(10)
  end
end
