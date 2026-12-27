require "rails_helper"

RSpec.describe Syrus::Host::Invariants do
  def violation(**attrs)
    InvariantViolation.create!({ invariant_key: "retry_storms", severity: "critical", subject_type: "Job", subject_id: 1,
      message_params: { job: "JOB-1", step: "implement", count: 6, window_minutes: 60, classification: "deterministic" },
      details: { "count" => 6 }, first_detected_at: 2.hours.ago, last_detected_at: 1.minute.ago }.merge(attrs))
  end

  it "reads open and resolved episodes as plain hashes" do
    open = violation(fingerprint: "retry_storms:Job:1")
    resolved = violation(fingerprint: "retry_storms:Job:2", subject_id: 2, resolved_at: 1.hour.ago)

    expect(described_class.open_violations).to contain_exactly(include(id: open.id, invariant: "retry_storms", details: { "count" => 6 }, message: include("JOB-1")))
    expect(described_class.resolved_violations(limit: 10)).to contain_exactly(include(id: resolved.id, resolved_at: resolved.resolved_at.iso8601))
    expect(described_class.open_violations.first).to be_a(Hash)
  end

  it "names each registered invariant and only the rolling-sighting one carries a window" do
    catalog = described_class.catalog.index_by { |entry| entry[:key] }

    expect(catalog.keys).to match_array(Invariants.keys)
    expect(catalog.fetch("proved_unreachable")).to include(window_seconds: 24.hours.to_i, title: be_present)
    expect(catalog.fetch("retry_storms")[:window_seconds]).to be_nil
  end

  it "reads reconciler activity events by id, ignoring ids that are gone" do
    event = WorkEngineReconcilerActivityEvent.create!(event_type: "repair_executed", source: "spec", issue_kind: "some_kind",
      repair_action: "cancel", repair_status: "succeeded", job_id: 4, message: "repaired", details: { "target_id" => 9 }, occurred_at: 1.hour.ago)

    events = described_class.reconciler_events([ event.id, event.id + 1000, "junk" ])

    expect(events).to contain_exactly(include(id: event.id, event_type: "repair_executed", repair_status: "succeeded", job_id: 4, details: { "target_id" => 9 }))
    expect(described_class.reconciler_events([])).to eq([])
  end
end
