require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::Incident, :monitors do
  let(:monitor) { create_monitor_with_version }
  let(:run) { finish_run(monitor, "assertion_failed") }

  def open_incident(fingerprint: "health:assertion_failed", **attributes)
    step_id, outcome = fingerprint.split(":")
    described_class.create!({
      monitor: monitor, fingerprint: fingerprint, step_id: step_id, outcome_code: outcome, first_run: run, last_run: run,
      opened_at: Time.current, last_failure_at: Time.current
    }.merge(attributes))
  end

  it "builds a fingerprint from the failing step and the outcome code" do
    expect(described_class.fingerprint_for("health", "timeout")).to eq("health:timeout")
  end

  it "holds its fingerprint as the open fingerprint only while it is open" do
    incident = open_incident

    expect(incident.open_fingerprint).to eq("health:assertion_failed")
    expect(described_class.open_with(monitor, "health:assertion_failed")).to eq(incident)

    incident.update!(state: "closed", closed_at: Time.current)

    expect(incident.open_fingerprint).to be_nil
    expect(described_class.open_with(monitor, "health:assertion_failed")).to be_nil
  end

  it "refuses a second open incident for one fingerprint of a monitor in the database" do
    open_incident

    expect { open_incident }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "allows the same fingerprint on another monitor, and again once the first is closed" do
    first = open_incident
    other = create_monitor_with_version
    other_run = finish_run(other, "assertion_failed")

    expect { described_class.create!(monitor: other, fingerprint: first.fingerprint, step_id: "health", outcome_code: "assertion_failed", first_run: other_run, last_run: other_run, opened_at: Time.current, last_failure_at: Time.current) }.not_to raise_error
    first.update!(state: "closed", closed_at: Time.current)
    expect { open_incident }.not_to raise_error
  end

  it "validates its state and counters" do
    expect(open_incident).to be_valid
    expect(described_class.new(state: "paused")).not_to be_valid
    expect { open_incident(fingerprint: "a:timeout", failure_count: 0) }.to raise_error(ActiveRecord::RecordInvalid) do |error|
      expect(error.record.errors.of_kind?(:failure_count, :greater_than_or_equal_to)).to be(true)
    end
  end

  it "counts passes, closes at the second and ignores a closed incident" do
    incident = open_incident
    now = Time.current

    incident.record_pass!(now: now)
    expect(incident).to have_attributes(state: "open", consecutive_passes: 1)
    incident.record_failure!
    expect(incident.consecutive_passes).to eq(0)
    incident.record_pass!(now: now)
    incident.record_pass!(now: now)
    expect(incident).to have_attributes(state: "closed", consecutive_passes: 2, closed_at: now.change(usec: incident.closed_at.usec))
    incident.record_pass!(now: now)
    incident.record_failure!

    expect(incident.reload.consecutive_passes).to eq(2)
  end

  it "extends with a run, counting the failure and resetting the passes" do
    incident = open_incident(consecutive_passes: 1)
    later = finish_run(monitor, "assertion_failed")

    incident.extend_with!(later)

    expect(incident.reload).to have_attributes(failure_count: 2, consecutive_passes: 0, last_run_id: later.id)
  end
end
