require "rails_helper"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"

# Conformance (formal/ORACLE.md): plugins/monitors/formal/fixtures/
# monitor_run_transitions.json and monitor_run_launch.json are MonitorRuns over
# every state and event, and over a monitor's runs for a due launch, generated
# by `monitors_oracle fixture <name>` (formal/regenerate-fixtures).
#
# Transitions: each case puts a real Monitors::Run in the state, gives it a
# failing or a passing step result and fires the real AASM event, comparing
# `may_<event>?`, the state after and Run#counts_as_failure?. Launch: each case
# gives a real monitor the runs the case names and launches a scheduled run
# through RunLauncher, comparing what was queued, the skip count and how many
# runs are in flight afterwards. Scheduler tick (monitor_scheduler_tick): each
# case gives a real monitor to Scheduler#call, enabled or disabled, due or not,
# with nothing, a queued run or a running run in flight, and compares how many
# runs the tick queued, the skip count and the runs in flight afterwards.
RSpec.describe "MonitorRuns model conformance", :monitors do
  failing_fields = { "assertion" => "a", "expected" => 1, "actual" => 2, "observed_at" => "body" }
  transitions = FormalConformance.cases("monitor_run_transitions")
  launches = FormalConformance.cases("monitor_run_launch")
  ticks = FormalConformance.cases("monitor_scheduler_tick")

  include ActiveJob::TestHelper

  it "covers every state, event and result combination" do
    states = Monitors::Run.aasm.states.map { |state| state.name.to_s }
    events = Monitors::Run.aasm.events.map { |event| event.name.to_s }
    flags = [ true, false ]
    in_flight = %w[none queued running]

    expect(transitions.map { |item| item.values_at("state", "event", "has_failing") }).to match_array(states.product(events, flags))
    expect(launches.map { |item| item.values_at("in_flight", "ended_run") }).to include(*in_flight.product(flags))
    expect(ticks.map { |item| item.values_at("enabled", "due", "in_flight") }).to include(*flags.product(flags, in_flight))
  end

  transitions.each do |example|
    it "#{example['state']} + #{example['event']} (failing result: #{example['has_failing']})" do
      monitor = create_monitor_with_version
      run = create_run(monitor, state: example["state"])
      run.step_results.create!(step_id: "health", position: 0, duration_ms: 1,
        outcome: example["has_failing"] ? "assertion_failed" : "passed", fields: example["has_failing"] ? failing_fields : {})

      allowed = run.public_send("may_#{example['event']}?")
      run.public_send("#{example['event']}!") if allowed

      expect(allowed).to eq(example.fetch("allowed"))
      expect(run.reload.state).to eq(example["next"])
      expect(run.counts_as_failure?).to eq(example["counts_as_failure"])
      expect(run.in_flight_monitor_id.nil?).to eq(run.terminal?)
    end
  end

  launches.each do |example|
    it "a due run with #{example['in_flight']} in flight and #{example['ended_run'] ? 'an' : 'no'} ended run" do
      monitor = create_monitor_with_version
      create_run(monitor, state: "passed") if example["ended_run"]
      create_run(monitor, state: example["in_flight"]) unless example["in_flight"] == "none"
      before = Monitors::Run.where(monitor_id: monitor.id).count

      Monitors::RunLauncher.new.call(monitor, trigger: "schedule")

      expect(Monitors::Run.where(monitor_id: monitor.id).count > before).to eq(example["queued"])
      expect(monitor.reload.skipped_runs_count).to eq(example["skipped_added"])
      expect(Monitors::Run.in_flight.where(monitor_id: monitor.id).count).to eq(example["in_flight_after"])
    end
  end

  ticks.each do |example|
    it "a tick for a monitor that is #{example['enabled'] ? 'enabled' : 'disabled'} and #{example['due'] ? 'due' : 'not due'} with #{example['in_flight']} in flight" do
      now = Time.zone.local(2027, 1, 4, 12, 0, 0)
      travel_to(now) do
        monitor = create_monitor_with_version
        monitor.update!(interval_minutes: 5)
        monitor.update!(enabled: false, disabled_reason: "maintenance") unless example["enabled"]
        anchor = example["due"] ? now - 6.minutes : now - 1.minute
        # The last scheduled run, ended or still in flight, was queued at `anchor`.
        create_run(monitor, state: "passed", trigger: "schedule", queued_at: anchor - 30.minutes)
        create_run(monitor, state: (example["in_flight"] == "none" ? "passed" : example["in_flight"]), trigger: "schedule", queued_at: anchor)
        before = Monitors::Run.where(monitor_id: monitor.id).count

        Monitors::Scheduler.new.call(now: now)

        expect(Monitors::Run.where(monitor_id: monitor.id).count - before).to eq(example["runs_started"])
        expect(monitor.reload.skipped_runs_count).to eq(example["skipped_added"])
        expect(Monitors::Run.in_flight.where(monitor_id: monitor.id).count).to eq(example["in_flight_after"])
      end
    end
  end
end
