require "rails_helper"
require_relative "../../support/monitor_deploys"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::DeploysBetween, :monitors do
  include MonitorDeploys
  let(:target) { create_target(name: "between-#{SecureRandom.hex(3)}") }
  let(:monitor) { create_monitor_with_version(target: target) }
  let(:base) { Time.zone.local(2027, 1, 4, 12, 0, 0) }

  def deploy(minutes, new_revision, old_revision = nil)
    record_deploy(target, from: old_revision, to: new_revision, at: base + minutes.minutes, source: old_revision ? "detected" : "announced")
  end

  def run_at(minutes, state)
    run = create_run(monitor, state: state)
    run.update_columns(started_at: base + minutes.minutes, finished_at: base + minutes.minutes + 10.seconds)
    run
  end

  it "returns the deploys between the last passing run and the failing run, oldest first" do
    deploy(-30, "r0")
    run_at(0, "passed")
    deploy(5, "r1", "r0")
    run_at(10, "failed").tap { |_| run_at(11, "failed") }
    deploy(12, "r2", "r1")
    failing = run_at(20, "failed")
    deploy(30, "r3", "r2")

    deploys = described_class.for_run(failing)

    expect(deploys.map { |entry| entry[:new_revision] }).to eq(%w[r1 r2])
    expect(deploys.first).to include(old_revision: "r0", source: "detected")
  end

  it "is empty when nothing deployed since the last pass" do
    run_at(0, "passed")

    expect(described_class.for_run(run_at(5, "failed"))).to eq([])
  end

  it "is limited to the most recent deploys for a monitor that never passed" do
    (described_class::LIMIT + 3).times { |index| deploy(index, "r#{index}") }

    deploys = described_class.for_run(run_at(100, "failed"))

    expect(deploys.size).to eq(described_class::LIMIT)
    expect(deploys.last[:new_revision]).to eq("r#{described_class::LIMIT + 2}")
  end

  it "does not show another target's deploys" do
    other = create_target(name: "other-#{SecureRandom.hex(3)}")
    record_deploy(other, from: nil, to: "x", source: "announced", at: base + 1.minute)
    run_at(0, "passed")

    expect(described_class.for_run(run_at(5, "failed"))).to eq([])
  end

  it "shows them on the run inspection, the incident and the monitor page" do
    run_at(0, "passed")
    deploy(2, "r1")
    root = travel_to(base + 5.minutes) { confirm_failure(monitor) }
    incident = monitor.incidents.sole

    inspected = Monitors::RunInspection.new(root).call
    detail = Monitors::MonitorDetail.new(monitor, now: base + 6.minutes).call

    expect(inspected.dig(:run, :deploys).map { |entry| entry[:new_revision] }).to eq([ "r1" ])
    expect(Monitors::MonitorIncidents.entry(incident)[:deploys].map { |entry| entry[:new_revision] }).to eq([ "r1" ])
    expect(detail[:deploys_since_last_pass].map { |entry| entry[:new_revision] }).to eq([ "r1" ])
    expect(detail[:deploys].map { |entry| entry[:new_revision] }).to eq([ "r1" ])
  end

  it "shows no deploys on a run that did not fail" do
    deploy(-5, "r1")
    passed = run_at(0, "passed")

    expect(Monitors::RunInspection.new(passed).call.dig(:run, :deploys)).to eq([])
  end
end
