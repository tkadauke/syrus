require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/http_stub"

RSpec.describe Monitors::DeployDetector, :monitors do
  include ActiveJob::TestHelper

  let(:revision) { Struct.new(:value).new("r1") }
  let!(:server) { HttpStub.new { [ 200, {}, { "revision" => revision.value } ] } }
  let(:target) do
    create_target(name: "watched-#{SecureRandom.hex(3)}", base_url: server.base_url, credential_refs: [],
                  revision_source: { "method" => "GET", "path" => "/version", "json_path" => "$.revision" })
  end
  let!(:monitor) { create_monitor_with_version(target: target).tap { |created| created.update!(after_deploy: true) } }

  after { server.stop }
  # The stub server is on localhost; VCR would otherwise refuse the request.
  around { |example| VCR.turned_off { example.run } }

  it "reads each watched target and starts its monitors once the revision changes" do
    first = described_class.new.call
    revision.value = "r2"
    second = nil
    expect { second = described_class.new.call }.to have_enqueued_job(Monitors::ExecuteRunJob)

    expect(first).to have_attributes(read: 1, deploys: 0, unreadable: 0)
    expect(second).to have_attributes(read: 1, deploys: 1)
    expect(Monitors::DeployEvent.pluck(:old_revision, :new_revision)).to eq([ %w[r1 r2] ])
    expect(Monitors::Run.find_by!(trigger: "deploy")).to have_attributes(monitor_id: monitor.id, target_revision: "r2")
  end

  it "records no event while the revision stays the same" do
    2.times { described_class.new.call }

    expect(Monitors::DeployEvent.count).to eq(0)
    expect(Monitors::Run.where(trigger: "deploy")).to be_empty
  end

  it "does not read a target that has no after-deploy monitor, or whose monitor is disabled" do
    monitor.update!(after_deploy: false)
    expect(described_class.new.call.read).to eq(0)

    monitor.update!(after_deploy: true, enabled: false, disabled_reason: "maintenance")
    expect(described_class.new.call.read).to eq(0)
    expect(server.requests).to be_empty
  end

  it "does not read a target without a revision source" do
    create_monitor_with_version.tap { |created| created.update!(after_deploy: true) }

    expect(described_class.new.call.read).to eq(1)
  end

  it "counts a revision that cannot be read and changes nothing" do
    described_class.new.call
    server.stop

    result = described_class.new.call

    expect(result).to have_attributes(read: 1, unreadable: 1, deploys: 0)
    expect(target.reload.observed_revision).to eq("r1")
  end

  it "runs on every scheduler tick without stopping the schedule when it fails" do
    scheduler = Monitors::Scheduler.new(deploy_detector: instance_double(described_class, call: nil).tap { |detector| allow(detector).to receive(:call).and_raise("boom") })

    expect(scheduler.call.deploys).to eq(0)
    tick = Monitors::Scheduler.new.call
    expect(tick.deploys).to eq(0)
    expect(target.reload.observed_revision).to eq("r1")
  end
end
