require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/monitor_ui"

RSpec.describe Monitors::MonitorSummaries, :monitors do
  let(:now) { Time.current }
  let(:monitor) { create_monitor_with_version }

  def summary_for(subject_monitor) = described_class.new([ subject_monitor ], now: now).call.fetch(subject_monitor.id)

  it "reports the flake count of each monitor" do
    monitor.update!(flake_count: 3, last_flake_at: now)

    expect(summary_for(monitor)).to have_attributes(flake_count: 3)
  end

  it "returns nothing for no monitors" do
    expect(described_class.new([], now: now).call).to eq({})
  end

  describe ".state_for" do
    it "reads the newest decided run first" do
      expect(described_class.state_for(monitor, %w[failed passed passed], now: now)).to eq("failing")
      expect(described_class.state_for(monitor, %w[passed failed passed], now: now)).to eq("flaky")
      expect(described_class.state_for(monitor, %w[passed passed], now: now)).to eq("passing")
      expect(described_class.state_for(monitor, [], now: now)).to eq("unknown")
    end

    it "reads a monitor with a recent flake as flaky even when its newest runs passed" do
      monitor.update!(flake_count: 1, last_flake_at: now - 2.hours)

      expect(described_class.state_for(monitor, %w[passed passed], now: now)).to eq("flaky")
      expect(described_class.state_for(monitor, %w[failed passed], now: now)).to eq("failing")
    end

    it "forgets a flake older than the flaky window" do
      monitor.update!(flake_count: 4, last_flake_at: now - described_class::FLAKY_WINDOW - 1.minute)

      expect(described_class.state_for(monitor, %w[passed passed], now: now)).to eq("passing")
    end

    it "forgets failures older than the window" do
      older_failure = [ "passed" ] * described_class::STATE_WINDOW + [ "failed" ]

      expect(described_class.state_for(monitor, older_failure, now: now)).to eq("passing")
    end

    it "reports a disabled monitor as disabled whatever its runs say" do
      monitor.update!(enabled: false, disabled_reason: "maintenance")

      expect(described_class.state_for(monitor, %w[failed], now: now)).to eq("disabled")
    end

    it "reads an expired disable as enabled" do
      monitor.update!(enabled: false, disabled_reason: "maintenance", disabled_until: 1.hour.from_now)

      expect(described_class.state_for(monitor, %w[passed], now: 2.hours.from_now)).to eq("passing")
    end
  end

  it "keeps only the newest sparkline runs, oldest first" do
    (described_class::SPARKLINE_RUNS + 5).times { |index| finished_run(monitor, "passed", ago: (100 - index).minutes, duration: index + 1) }

    durations = summary_for(monitor).durations_ms

    expect(durations.size).to eq(described_class::SPARKLINE_RUNS)
    expect(durations).to eq(durations.sort)
    expect(durations.last).to eq((described_class::SPARKLINE_RUNS + 5) * 1000)
  end

  it "computes each monitor from its own runs only" do
    other = create_monitor_with_version(name: "other")
    finished_run(monitor, "failed", ago: 2.hours)
    finished_run(other, "passed", ago: 2.hours)

    summaries = described_class.new([ monitor, other ], now: now).call

    expect(summaries.fetch(monitor.id)).to have_attributes(state: "failing", pass_rate: 0.0, decided_runs: 1)
    expect(summaries.fetch(other.id)).to have_attributes(state: "passing", pass_rate: 1.0, decided_runs: 1)
  end

  it "lets an in-flight run be the last run without counting towards state or pass rate" do
    finished_run(monitor, "passed", ago: 2.hours)
    running = create_run(monitor, state: "running")

    summary = summary_for(monitor)

    expect(summary.last_run).to eq(running)
    expect(summary).to have_attributes(state: "passing", decided_runs: 1)
  end

  it "leaves dry runs out of every figure" do
    finished_run(monitor, "passed")
    Monitors::RunLauncher.new.dry_run(target: monitor.target, definition: definition)

    expect(summary_for(monitor)).to have_attributes(decided_runs: 1)
  end

  describe ".ids_in_states" do
    it "returns the ids of the monitors in the wanted states" do
      failing = create_monitor_with_version(name: "failing")
      finished_run(failing, "failed")
      finished_run(monitor, "passed")

      scope = Monitors::Monitor.where(id: [ failing.id, monitor.id ])

      expect(described_class.ids_in_states(scope, "failing", now: now)).to eq([ failing.id ])
      expect(described_class.ids_in_states(scope, %w[passing failing], now: now)).to match_array([ failing.id, monitor.id ])
    end
  end
end
