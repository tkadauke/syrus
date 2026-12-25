require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/http_stub"

# Every run records the revision its target is at when it starts.
RSpec.describe Monitors::RunnerApi, "target revision", :monitors do
  let!(:server) { HttpStub.new { [ 200, {}, { "version" => "v9" } ] } }
  let(:source) { { "method" => "GET", "path" => "/version", "json_path" => "$.version" } }
  let(:target) { create_target(name: "rev-#{SecureRandom.hex(3)}", base_url: server.base_url, credential_refs: [], revision_source: source) }
  let(:monitor) { create_monitor_with_version(target: target) }

  after { server.stop }
  # The stub server is on localhost; VCR would otherwise refuse the request.
  around { |example| VCR.turned_off { example.run } }

  it "reads the revision source at the start of the run and records it on the run" do
    run = create_run(monitor)

    outcome = described_class.new(run, worker_hostname: "w1").start

    expect(run.reload.target_revision).to eq("v9")
    expect(outcome.value[:target_revision]).to eq("v9")
  end

  it "keeps the revision a deploy-triggered run was started with" do
    run = create_run(monitor, trigger: "deploy", target_revision: "v8")

    described_class.new(run, worker_hostname: "w1").start

    expect(run.reload.target_revision).to eq("v8")
    expect(server.requests).to be_empty
  end

  it "starts a run whose revision cannot be read, without a revision" do
    server.stop
    run = create_run(monitor)

    outcome = described_class.new(run, worker_hostname: "w1").start

    expect(outcome).to be_ok
    expect(run.reload).to be_running
    expect(run.target_revision).to be_nil
  end

  it "reads nothing for a target without a revision source" do
    plain = create_monitor_with_version
    run = create_run(plain)

    described_class.new(run, worker_hostname: "w1").start

    expect(run.reload.target_revision).to be_nil
  end
end
