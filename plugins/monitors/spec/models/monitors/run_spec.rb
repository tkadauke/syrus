require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::Run, :monitors do
  let(:monitor) { create_monitor_with_version }

  def record(run, step_id, outcome, fields, phase: "steps", position: 0)
    run.step_results.create!(step_id: step_id, phase: phase, position: position, outcome: outcome, fields: fields, duration_ms: 5)
  end

  def passing_fields = {}
  def failing_fields = { "assertion" => "status_ok", "expected" => 200, "actual" => 500, "observed_at" => "response" }

  it "starts queued and in flight" do
    run = create_run(monitor)

    expect(run).to be_queued
    expect(run).to be_in_flight
    expect(run.in_flight_monitor_id).to eq(monitor.id)
  end

  describe "legal transitions" do
    it "queued -> running" do
      run = create_run(monitor)

      expect(run.begin_execution!).to be(true)
      expect(run).to be_running
      expect(run.started_at).to be_present
      expect(run.in_flight_monitor_id).to eq(monitor.id)
    end

    it "running -> passed when no step failed" do
      run = create_run(monitor, state: "running")
      record(run, "health", "passed", passing_fields)

      expect(run.record_pass!).to be(true)
      expect(run).to be_passed
      expect(run.finished_at).to be_present
      expect(run.in_flight_monitor_id).to be_nil
    end

    it "running -> failed when a step failed" do
      run = create_run(monitor, state: "running")
      record(run, "health", "assertion_failed", failing_fields)

      expect(run.record_failure!).to be(true)
      expect(run).to be_failed
      expect(run.in_flight_monitor_id).to be_nil
    end

    it "queued or running -> cancelled" do
      %w[queued running].each do |state|
        run = create_run(create_monitor_with_version(name: "m-#{state}"), state: state)

        expect(run.record_cancellation!).to be(true)
        expect(run).to be_cancelled
        expect(run.in_flight_monitor_id).to be_nil
      end
    end

    it "queued or running -> interrupted" do
      %w[queued running].each do |state|
        run = create_run(create_monitor_with_version(name: "i-#{state}"), state: state)
        run.interruption_reason = "worker_lost"

        expect(run.record_interruption!).to be(true)
        expect(run).to be_interrupted
        expect(run.in_flight_monitor_id).to be_nil
      end
    end
  end

  describe "guards" do
    it "does not pass a run with a failing step result" do
      run = create_run(monitor, state: "running")
      record(run, "health", "timeout", { "deadline" => 5000, "last_state" => "waiting" })

      expect(run.may_record_pass?).to be(false)
      expect(run.may_record_failure?).to be(true)
    end

    it "does not fail a run whose steps all passed or were skipped" do
      run = create_run(monitor, state: "running")
      record(run, "a", "passed", passing_fields)
      record(run, "b", "skipped", { "reason" => "step_disabled" }, position: 1)

      expect(run.may_record_failure?).to be(false)
      expect(run.may_record_pass?).to be(true)
    end

    it "ignores a failing teardown step when deciding" do
      run = create_run(monitor, state: "running")
      record(run, "a", "passed", passing_fields)
      record(run, "cleanup", "script_error", { "error_class" => "Error", "stack" => "x" }, phase: "teardown", position: 1)

      expect(run.may_record_pass?).to be(true)
    end
  end

  describe "illegal transitions" do
    it "cannot start a run that is not queued" do
      %w[running passed failed cancelled interrupted].each do |state|
        run = create_run(create_monitor_with_version(name: "s-#{state}"), state: state)
        expect(run.may_begin_execution?).to be(false), "#{state} must not start"
      end
    end

    it "cannot pass, fail, cancel or interrupt a run that already ended" do
      %w[passed failed cancelled interrupted].each do |state|
        run = create_run(create_monitor_with_version(name: "e-#{state}"), state: state)
        %i[may_record_pass? may_record_failure? may_record_cancellation? may_record_interruption?].each do |event|
          expect(run.public_send(event)).to be(false), "#{state} must not allow #{event}"
        end
      end
    end

    it "cannot pass or fail a run that is still queued" do
      run = create_run(monitor)

      expect(run.may_record_pass?).to be(false)
      expect(run.may_record_failure?).to be(false)
    end

    it "does not move when an illegal event fires" do
      run = create_run(monitor, state: "passed")

      expect(run.record_cancellation).to be(false)
      expect(run.reload).to be_passed
    end
  end

  it "ends in exactly one terminal state" do
    expect(described_class::TERMINAL_STATES).to contain_exactly("passed", "failed", "cancelled", "interrupted")
    expect(described_class.aasm.states.map(&:name).map(&:to_s)).to match_array(%w[queued running] + described_class::TERMINAL_STATES)
  end

  describe "failure counting" do
    it "counts only failed runs as failures, never an interrupted one" do
      %w[passed failed cancelled interrupted].each { |state| create_run(create_monitor_with_version(name: "c-#{state}"), state: state) }

      expect(described_class.failures.map(&:state)).to eq([ "failed" ])
      expect(described_class.where(state: "interrupted").first.counts_as_failure?).to be(false)
    end
  end

  describe "one run in flight per monitor" do
    it "refuses a second in-flight run of the same monitor in the database" do
      create_run(monitor)

      expect { create_run(monitor) }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it "allows a new run once the earlier one ended" do
      first = create_run(monitor)
      first.record_cancellation!

      expect { create_run(monitor) }.not_to raise_error
    end

    it "allows in-flight runs of different monitors" do
      create_run(monitor)

      expect { create_run(create_monitor_with_version(name: "other")) }.not_to raise_error
    end
  end

  describe "a dry run" do
    let(:target) { create_target }
    let(:definition_hash) { definition }

    def dry_run(**attributes)
      described_class.new({ trigger: "dry_run", target: target, dry_run_definition: definition_hash, definition_digest: Monitors::DefinitionDigest.of(definition_hash), queued_at: Time.current }.merge(attributes))
    end

    it "belongs to a target and a definition, not to a monitor or a version" do
      run = dry_run
      run.save!

      expect(run).to be_dry_run
      expect(run.monitor).to be_nil
      expect(run.in_flight_monitor_id).to be_nil
      expect(run.execution_target).to eq(target)
      expect(run.execution_version.steps).to eq(definition_hash["steps"])
      expect(run.execution_version).not_to be_persisted
    end

    it "needs a target, a definition and its digest" do
      expect(dry_run(target: nil)).not_to be_valid
      expect(dry_run(dry_run_definition: nil)).not_to be_valid
      expect(dry_run(definition_digest: nil)).not_to be_valid
    end

    it "cannot belong to a monitor" do
      expect(dry_run(monitor: monitor)).not_to be_valid
      expect(dry_run(monitor_version: monitor.current_version)).not_to be_valid
    end

    it "takes no monitor's in-flight slot, so several can be in flight" do
      create_run(monitor)
      2.times { dry_run.save! }

      expect(described_class.in_flight.count).to eq(3)
      expect(described_class.in_flight.where(monitor_id: monitor.id).count).to eq(1)
    end

    it "is left out of history" do
      kept = create_run(monitor)
      dry = dry_run.tap(&:save!)

      expect(described_class.history).to contain_exactly(kept)
      expect(described_class.dry_runs).to contain_exactly(dry)
      expect(monitor.runs).to contain_exactly(kept)
    end

    it "passes and fails on its step results like any run" do
      run = dry_run.tap(&:save!)
      run.begin_execution!
      run.step_results.create!(step_id: "health", position: 0, outcome: "assertion_failed", fields: failing_fields, duration_ms: 1)

      expect(run.record_failure!).to be(true)
      expect(run.finished_at).to be_present
    end
  end

  it "needs a monitor and a version unless it is a dry run" do
    expect(described_class.new(trigger: "manual", queued_at: Time.current)).not_to be_valid
  end

  describe "validation" do
    it "needs a known trigger" do
      expect(described_class.new(monitor: monitor, monitor_version: monitor.current_version, trigger: "cron", queued_at: Time.current)).not_to be_valid
    end

    it "accepts every documented trigger" do
      expect(described_class::TRIGGERS).to eq(%w[schedule deploy manual dry_run confirmation_repeat])
    end

    it "needs the original run for a confirmation repeat" do
      run = described_class.new(monitor: monitor, monitor_version: monitor.current_version, trigger: "confirmation_repeat", queued_at: Time.current)

      expect(run).not_to be_valid
      expect(run.errors[:repeat_of_run_id]).to be_present
    end

    it "refuses a version of another monitor" do
      other = create_monitor_with_version(name: "other")
      run = described_class.new(monitor: monitor, monitor_version: other.current_version, trigger: "manual", queued_at: Time.current)

      expect(run).not_to be_valid
    end

    it "refuses an unknown interruption reason" do
      run = create_run(monitor)
      run.interruption_reason = "gremlins"

      expect(run).not_to be_valid
    end
  end
end
