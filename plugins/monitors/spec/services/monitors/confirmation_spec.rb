require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::Confirmation, :monitors do
  include ActiveJob::TestHelper

  let(:monitor) { create_monitor_with_version }

  def incidents = Monitors::Incident.where(monitor_id: monitor.id)

  describe "a failed run" do
    it "schedules the repeats 30 seconds and 2 minutes after the failed run" do
      now = Time.current
      root = finish_run(monitor, "assertion_failed")

      ats = enqueued_jobs.select { |job| job["job_class"] == "Monitors::ConfirmationRepeatJob" }.map { |job| job[:at] }
      expect(ats.size).to eq(2)
      expect(ats.first).to be_within(5).of((now + 30.seconds).to_f)
      expect(ats.last).to be_within(5).of((now + 2.minutes).to_f)
      expect(root.confirmation_state).to eq("pending")

      finish_repeat(root, "assertion_failed")
      expect(incidents).to be_empty
      expect(enqueued_jobs.count { |job| job["job_class"] == "Monitors::ConfirmationRepeatJob" }).to eq(2)
    end

    it "still makes the 2 minute attempt when the first repeat was cancelled" do
      root = finish_run(monitor, "assertion_failed")
      Monitors::ConfirmationRepeatJob.perform_now(root.id)
      Monitors::Run.in_flight.find_by(monitor_id: monitor.id).record_cancellation!

      expect(root.reload.confirmation_state).to eq("pending")
      finish_repeat(root, "assertion_failed")

      expect(root.reload.confirmation_state).to eq("confirmed")
      expect(incidents.sole.fingerprint).to eq("health:assertion_failed")
    end

    it "records a flake and nothing else when a repeat passes" do
      root = finish_run(monitor, "assertion_failed")

      repeat = finish_repeat(root, "passed")

      expect(repeat.trigger).to eq("confirmation_repeat")
      expect(repeat.repeat_of_run).to eq(root)
      expect(root.reload.confirmation_state).to eq("flake")
      expect(monitor.reload).to have_attributes(flake_count: 1, last_flake_at: be_present)
      expect(incidents).to be_empty
    end

    it "records a flake when the second repeat passes" do
      root = finish_run(monitor, "assertion_failed")
      finish_repeat(root, "assertion_failed")

      finish_repeat(root, "passed")

      expect(root.reload.confirmation_state).to eq("flake")
      expect(monitor.reload.flake_count).to eq(1)
      expect(incidents).to be_empty
    end

    it "opens one incident once the repeats fail too" do
      root = confirm_failure(monitor)

      incident = incidents.sole
      expect(root.confirmation_state).to eq("confirmed")
      expect(incident).to have_attributes(state: "open", step_id: "health", outcome_code: "assertion_failed", fingerprint: "health:assertion_failed", failure_count: 1, consecutive_passes: 0)
      expect(incident.first_run_id).to eq(incident.last_run_id)
      expect(incident.last_run.trigger).to eq("confirmation_repeat")
      expect(monitor.reload.flake_count).to eq(0)
    end

    it "takes the failing step and outcome code from the failing step result, in step order" do
      root = finish_run(monitor, "timeout", step_id: "login")
      2.times { finish_repeat(root, "timeout", step_id: "login") }

      expect(incidents.sole).to have_attributes(fingerprint: "login:timeout", step_id: "login", outcome_code: "timeout")
    end

    it "extends the open incident when a later confirmed failure has the same fingerprint" do
      confirm_failure(monitor)
      incident = incidents.sole

      confirm_failure(monitor)

      expect(incidents.count).to eq(1)
      expect(incident.reload).to have_attributes(failure_count: 2, state: "open")
      expect(incident.last_run_id).to be > incident.first_run_id
    end

    it "opens a second incident for a different fingerprint" do
      confirm_failure(monitor, outcome: "assertion_failed")
      confirm_failure(monitor, outcome: "timeout")
      confirm_failure(monitor, outcome: "assertion_failed", step_id: "login")

      expect(incidents.opened.pluck(:fingerprint)).to contain_exactly("health:assertion_failed", "health:timeout", "login:assertion_failed")
      expect(incidents.pluck(:failure_count)).to eq([ 1, 1, 1 ])
    end

    it "counts a repeat that is not decided towards nothing" do
      root = finish_run(monitor, "assertion_failed")
      Monitors::ConfirmationRepeatJob.perform_now(root.id)
      Monitors::Run.in_flight.find_by(monitor_id: monitor.id).record_cancellation!

      expect(root.reload.confirmation_state).to eq("pending")
      expect(incidents).to be_empty
      expect(monitor.reload.flake_count).to eq(0)
    end
  end

  describe "closing an incident" do
    before { confirm_failure(monitor) }

    let(:incident) { incidents.sole }

    it "closes after two passing runs in a row" do
      finish_run(monitor, "passed")
      expect(incident.reload).to have_attributes(state: "open", consecutive_passes: 1, closed_at: nil)

      finish_run(monitor, "passed")

      expect(incident.reload).to have_attributes(state: "closed", consecutive_passes: 2, open_fingerprint: nil, closed_at: be_present)
    end

    it "does not close after one passing run" do
      finish_run(monitor, "passed")

      expect(incident.reload).to have_attributes(state: "open", consecutive_passes: 1)
    end

    it "starts the count again when a run fails between the passes" do
      finish_run(monitor, "passed")
      finish_run(monitor, "assertion_failed")
      finish_run(monitor, "passed")

      expect(incident.reload).to have_attributes(state: "open", consecutive_passes: 1)
    end

    it "counts a repeat that passes as no pass towards closing" do
      finish_run(monitor, "passed")
      root = finish_run(monitor, "assertion_failed")
      finish_repeat(root, "passed")

      expect(incident.reload).to have_attributes(state: "open", consecutive_passes: 0)
      expect(monitor.reload.flake_count).to eq(1)
    end

    it "opens a new incident when the same fingerprint fails again after the incident closed" do
      2.times { finish_run(monitor, "passed") }
      closed = incident.reload

      confirm_failure(monitor)

      expect(incidents.count).to eq(2)
      expect(incidents.opened.sole.id).not_to eq(closed.id)
      expect(closed.reload).to be_closed
    end

    it "keeps an incident of another fingerprint open when it is the one that is passing" do
      confirm_failure(monitor, outcome: "timeout")

      2.times { finish_run(monitor, "passed") }

      expect(incidents.opened).to be_empty
      expect(incidents.closed.count).to eq(2)
    end
  end

  describe "runs that never count" do
    it "ignores an interrupted run, even one with a failing result" do
      run = create_run(monitor, state: "running")
      run.step_results.create!(step_id: "health", position: 0, duration_ms: 1, outcome: "assertion_failed", fields: MonitorRuns::FAILING_FIELDS.fetch("assertion_failed"))

      expect { run.record_interruption! }.not_to have_enqueued_job(Monitors::ConfirmationRepeatJob)

      expect(run.reload.confirmation_state).to be_nil
      expect(incidents).to be_empty
    end

    it "ignores a cancelled run" do
      run = create_run(monitor, state: "running")

      expect { run.record_cancellation! }.not_to have_enqueued_job(Monitors::ConfirmationRepeatJob)

      expect(run.reload.confirmation_state).to be_nil
    end

    it "does not close an incident or break its streak" do
      confirm_failure(monitor)
      finish_run(monitor, "passed")
      interrupted = create_run(monitor, state: "running")
      interrupted.record_interruption!
      cancelled = create_run(monitor, state: "running")
      cancelled.record_cancellation!

      expect(incidents.sole).to have_attributes(state: "open", consecutive_passes: 1)
    end

    it "does not count a dry run" do
      run = Monitors::Run.create!(
        trigger: "dry_run", target: monitor.target, dry_run_definition: definition, definition_digest: "digest", required_capabilities: {}, queued_at: Time.current
      )
      run.begin_execution!
      run.step_results.create!(step_id: "health", position: 0, duration_ms: 1, outcome: "assertion_failed", fields: MonitorRuns::FAILING_FIELDS.fetch("assertion_failed"))

      expect { run.record_failure! }.not_to have_enqueued_job(Monitors::ConfirmationRepeatJob)

      expect(incidents).to be_empty
      expect(described_class.call(run)).to be_nil
    end

    it "does not give a run that is not decided to confirmation" do
      run = create_run(monitor, state: "running")

      expect(described_class.call(run)).to be_nil
      expect(run.reload.confirmation_state).to be_nil
    end
  end

  it "confirms through the runner API that finishes a run" do
    run = create_run(monitor, trigger: "schedule")
    api = Monitors::RunnerApi.new(run)
    api.start
    api.record_step_result(step_id: "health", outcome: "assertion_failed", fields: MonitorRuns::FAILING_FIELDS.fetch("assertion_failed"), duration_ms: 3, position: 0)

    expect { api.finish(outcome: "completed") }.to have_enqueued_job(Monitors::ConfirmationRepeatJob).with(run.id).exactly(2).times
    expect(run.reload).to have_attributes(state: "failed", confirmation_state: "pending")
  end

  it "never fails the run it was given when recording fails" do
    allow(described_class).to receive(:call).and_raise(StandardError, "boom")
    run = create_run(monitor, state: "running")
    run.step_results.create!(step_id: "health", position: 0, duration_ms: 1, outcome: "assertion_failed", fields: MonitorRuns::FAILING_FIELDS.fetch("assertion_failed"))
    allow(Rails.logger).to receive(:error)

    expect { run.record_failure! }.not_to raise_error

    expect(run.reload.state).to eq("failed")
    expect(Rails.logger).to have_received(:error).with(/Confirmation.*boom/)
  end

  def root_id_of(monitor) = satisfy { |id| Monitors::Run.find(id).monitor_id == monitor.id }
end
