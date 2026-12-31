# frozen_string_literal: true

require_relative "deploy_helper"
require "yaml"

# .github/workflows/cluster-images.yml builds the homelab clusters' images for
# every commit on main; Flux in the infrastructure repo deploys them. These pin
# what keeps that path agent-free and safe: it runs on push, only from main,
# never cancels a running build, and builds through the one shared spine.
RSpec.describe "the cluster-images workflow" do
  let(:root) { DeploySpec::ROOT }
  let(:workflow) { YAML.safe_load(File.read(File.join(root, ".github/workflows/cluster-images.yml"))) }
  let(:spine) { YAML.safe_load(File.read(File.join(root, ".github/workflows/_build-app.yml"))) }
  let(:build) { workflow.dig("jobs", "build") }
  let(:backend_steps) { spine.dig("jobs", "build-backend", "steps") }
  let(:labels) { %w[self-hosted linux x64 syrus-deploy-images] }

  it "builds every push to main, and on dispatch, but never a pull request" do
    triggers = workflow[true]
    expect(triggers.keys).to contain_exactly("push", "workflow_dispatch")
    expect(triggers.dig("push", "branches")).to eq([ "main" ])
    expect(workflow.dig("jobs", "resolve", "if")).to eq("github.ref == 'refs/heads/main'")
  end

  it "builds only full shas already on main" do
    script = workflow.dig("jobs", "resolve", "steps").find { |s| s["id"] == "resolve" }["run"]
    expect(script).to include("^[0-9a-f]{40}$")
    expect(script).to include('git merge-base --is-ancestor "$sha" origin/main')
  end

  it "lets a running build finish and keeps only the newest pending one" do
    expect(workflow["concurrency"]).to eq("group" => "cluster-images", "cancel-in-progress" => false)
  end

  it "runs on the dedicated self-hosted runner" do
    expect(workflow.dig("jobs", "resolve", "runs-on")).to eq(labels)
    expect(JSON.parse(build.dig("with", "backend_runner"))).to eq(labels)
  end

  it "is a thin caller of the shared spine's backend job, for the cluster image set" do
    expect(build["uses"]).to eq("./.github/workflows/_build-app.yml")
    expect(build["with"]).to include(
      "image_set" => "cluster", "registry_root" => "registry.internal.green-acres.estate/tkadauke",
      "backend_arches" => '["amd64"]', "build_apps" => false, "push_image" => true,
      "run_integration_tests" => false, "ref" => "${{ needs.resolve.outputs.sha }}"
    )
    expect(build).not_to have_key("secrets")
  end

  it "can push packages and nothing else" do
    expect(workflow["permissions"]).to eq("contents" => "read", "packages" => "write")
  end

  describe "the spine's cluster steps" do
    it "logs in to the cluster registry with the runner's credentials, only for the cluster set" do
      login = backend_steps.find { |s| s["name"] == "Log in to the cluster registry" }
      expect(login["if"]).to eq("inputs.image_set == 'cluster'")
      expect(login.dig("env", "CREDENTIALS")).to eq("${{ inputs.registry_credentials_dir }}")
      expect(login["run"]).to include("--password-stdin")
      expect(spine.dig(true, "workflow_call", "inputs", "registry_credentials_dir", "default")).to eq("/etc/image-builder/registry")
    end

    it "builds the cluster set through bin/build-deploy-images" do
      step = backend_steps.find { |s| s["id"] == "deploy-images" }
      expect(step["if"]).to eq("inputs.image_set != 'release'")
      expect(step["run"]).to include('args+=(--image-set cluster --registry-root "$REGISTRY_ROOT")')
    end
  end
end
