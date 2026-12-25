require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::MonitorStatus, :monitors do
  def ended(monitor, state, at: Time.current, duration: 1.second)
    run = create_run(monitor)
    run.update_columns(state: state, started_at: at, finished_at: at + duration, in_flight_monitor_id: nil, created_at: at)
    run
  end

  def status_of(monitor) = described_class.for([ monitor ]).fetch(monitor.id)

  let(:monitor) { create_monitor_with_version }

  it "is unknown until a run has ended" do
    create_run(monitor)

    expect(status_of(monitor)).to have_attributes(state: "unknown", pass_rate: nil, runs_in_window: 0, in_flight_run: be_present)
  end

  it "is passing when the recent runs passed" do
    3.times { |index| ended(monitor, "passed", at: (index + 1).minutes.ago) }

    expect(status_of(monitor)).to have_attributes(state: "passing", pass_rate: 1.0, runs_in_window: 3)
  end

  it "is failing when the latest ended run failed" do
    ended(monitor, "passed", at: 3.minutes.ago)
    ended(monitor, "failed", at: 1.minute.ago)

    expect(status_of(monitor)).to have_attributes(state: "failing", pass_rate: 0.5)
  end

  it "is flaky when the latest passed but a recent run failed" do
    ended(monitor, "failed", at: 3.minutes.ago)
    ended(monitor, "passed", at: 1.minute.ago)

    expect(status_of(monitor).state).to eq("flaky")
  end

  it "stops being flaky once the failure is older than the recent runs" do
    ended(monitor, "failed", at: 1.hour.ago)
    described_class::RECENT_RUNS.times { |index| ended(monitor, "passed", at: (index + 1).minutes.ago) }

    expect(status_of(monitor).state).to eq("passing")
  end

  it "never counts an interrupted or cancelled run, and keeps dry runs out" do
    ended(monitor, "passed", at: 5.minutes.ago)
    ended(monitor, "interrupted", at: 2.minutes.ago)
    ended(monitor, "cancelled", at: 1.minute.ago)
    Monitors::RunLauncher.new.dry_run(target: monitor.target, definition: monitor.definition)

    expect(status_of(monitor)).to have_attributes(state: "passing", pass_rate: 1.0, runs_in_window: 1)
  end

  it "is disabled while the monitor is off, and enabled again when the disable expired" do
    ended(monitor, "failed")
    monitor.update_columns(enabled: false, disabled_reason: "maintenance", disabled_until: 1.hour.from_now)
    expect(status_of(monitor.reload).state).to eq("disabled")

    monitor.update_columns(disabled_until: 1.minute.ago)
    expect(status_of(monitor.reload).state).to eq("failing")
  end

  it "counts only the 30-day window in the pass rate" do
    ended(monitor, "failed", at: 40.days.ago)
    ended(monitor, "passed", at: 1.day.ago)

    expect(status_of(monitor)).to have_attributes(pass_rate: 1.0, runs_in_window: 1)
  end

  it "keeps the last durations, oldest first, for the sparkline" do
    ended(monitor, "passed", at: 3.minutes.ago, duration: 3.seconds)
    ended(monitor, "passed", at: 2.minutes.ago, duration: 1.second)

    expect(status_of(monitor).durations_ms).to eq([ 3000, 1000 ])
  end

  it "reports the latest run of any state as the last run" do
    ended(monitor, "passed", at: 5.minutes.ago)
    interrupted = ended(monitor, "interrupted", at: 1.minute.ago)

    expect(status_of(monitor).last_run).to eq(interrupted)
  end

  it "finds the ids in a state" do
    other = create_monitor_with_version
    ended(monitor, "failed")
    ended(other, "passed")

    expect(described_class.ids_in_states(%w[failing])).to eq([ monitor.id ])
    expect(described_class.ids_in_states(%w[passing failing])).to contain_exactly(monitor.id, other.id)
  end
end
