require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::DeployTracker, :monitors do
  include ActiveJob::TestHelper

  let(:target) { create_target(name: "tracked-#{SecureRandom.hex(3)}") }
  let!(:monitor) { create_monitor_with_version(target: target).tap { |created| created.update!(after_deploy: true) } }
  let(:tracker) { described_class.new }

  def observe(revision, source: "detected", at: Time.current) = tracker.call(target, revision, source: source, now: at)

  it "treats the first revision it sees as a baseline, not a deploy" do
    result = observe("r1")

    expect(result).to be_ok
    expect(result.value.event).to be_nil
    expect(target.reload.observed_revision).to eq("r1")
    expect(Monitors::DeployEvent.count).to eq(0)
    expect(Monitors::Run.where(trigger: "deploy")).to be_empty
  end

  it "records no event when the revision did not change" do
    observe("r1")

    expect { observe("r1") }.not_to change(Monitors::DeployEvent, :count)
    expect(Monitors::Run.where(trigger: "deploy")).to be_empty
  end

  it "records an event with the old and new revision and starts after-deploy monitors at the new revision" do
    observe("r1")
    at = Time.zone.local(2027, 1, 4, 12, 0, 0)

    result = nil
    expect { result = observe("r2", at: at) }.to have_enqueued_job(Monitors::ExecuteRunJob)

    event = result.value.event
    expect(event).to have_attributes(old_revision: "r1", new_revision: "r2", source: "detected", occurred_at: at, target_id: target.id)
    run = Monitors::Run.find_by!(trigger: "deploy")
    expect(run).to have_attributes(monitor_id: monitor.id, target_revision: "r2")
    expect(target.reload.observed_revision).to eq("r2")
  end

  it "starts only enabled monitors of the target that run after a deploy" do
    other = create_monitor_with_version(target: target).tap { |created| created.update!(after_deploy: false) }
    disabled = create_monitor_with_version(target: target).tap { |created| created.update!(after_deploy: true, enabled: false, disabled_reason: "maintenance") }
    elsewhere = create_monitor_with_version.tap { |created| created.update!(after_deploy: true) }
    observe("r1")

    observe("r2")

    expect(Monitors::Run.where(trigger: "deploy").pluck(:monitor_id)).to eq([ monitor.id ])
    expect(Monitors::Run.where(monitor_id: [ other.id, disabled.id, elsewhere.id ])).to be_empty
  end

  it "records an announced deploy even as the first revision, with no old revision" do
    result = observe("r1", source: "announced")

    expect(result.value.event).to have_attributes(old_revision: nil, new_revision: "r1", source: "announced")
    expect(Monitors::Run.where(trigger: "deploy").count).to eq(1)
  end

  it "does not record the same deploy twice when it is announced and then detected" do
    observe("r1")
    observe("r2", source: "announced")

    expect { observe("r2", source: "detected") }.not_to change(Monitors::DeployEvent, :count)
    expect(Monitors::DeployEvent.pluck(:source)).to eq([ "announced" ])
  end

  it "counts a skipped start when the monitor already has a run in flight" do
    observe("r1")
    create_run(monitor, state: "running")

    result = observe("r2")

    expect(result.value.launches.map(&:skipped)).to eq([ true ])
    expect(monitor.reload.skipped_runs_count).to eq(1)
  end

  it "refuses a blank or oversized revision with a typed reason" do
    expect(observe("  ").refusals.first.to_h).to include(code: :revision_invalid, fields: { reason: "blank" })
    expect(observe("x" * 256).refusals.first.fields).to eq(reason: "too_long")
    expect(target.reload.observed_revision).to be_nil
  end

  it "keeps recorded events immutable" do
    observe("r1")
    event = observe("r2").value.event

    expect { event.update!(new_revision: "other") }.to raise_error(ActiveRecord::ReadOnlyRecord)
  end
end
