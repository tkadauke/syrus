require "rails_helper"
require Rails.root.join("lib/syrus/formal_coverage")

RSpec.describe SyrusDev::InvariantViolationsPayload do
  let(:now) { Time.zone.parse("2026-12-27 15:00:00") }
  let(:kind) do
    items = Syrus::FormalCoverage.load(Rails.root.join("formal/coverage")).fetch("items")
    items.find { |item| item["expected"] == "never" && Array(item["issue_kinds"]).any? }.fetch("issue_kinds").first
  end

  def reconciler_event(at:, event_type: "issues_detected", repair_status: nil, details: {})
    WorkEngineReconcilerActivityEvent.create!(event_type:, source: "spec", issue_kind: kind, job_id: 42, workflow_id: 7,
      repair_action: repair_status && "cancel_work_unit", repair_status:, message: "#{event_type} #{kind}", details:, occurred_at: at)
  end

  # Runs the real monitor (evaluate + record) at `now`, the way InvariantMonitorJob does.
  def monitor!
    Invariants::Recorder.record!(Invariants.evaluate(now:, only: [ "proved_unreachable" ]))
  end

  def open_row = described_class.new(now:).as_json[:open].sole

  it "labels a proved-unreachable sighting from hours ago as historical and repaired, even though the episode is still open" do
    reconciler_event(at: now - 18.hours, details: { "affected_ids" => { "work_unit_ids" => [ 9 ] } })
    reconciler_event(at: now - 18.hours, event_type: "repair_executed", repair_status: "succeeded",
      details: { "target_type" => "WorkUnit", "target_id" => 9 })
    monitor!

    row = open_row

    expect(row).to include(invariant: "proved_unreachable", window_seconds: 24.hours.to_i)
    expect(row[:sighting]).to include(
      freshness: "historical",
      repair: "repaired",
      last_seen_at: (now - 18.hours).iso8601,
      age_seconds: 18.hours.to_i,
      clears_at: (now + 6.hours).iso8601,
      count: 2
    )
    expect(row[:sample_events].map { |event| event[:event_type] }).to contain_exactly("issues_detected", "repair_executed")
    expect(row[:sample_events]).to all(include(job_id: 42, workflow_id: 7, work_unit_ids: [ 9 ]))
  end

  it "labels a sighting from the last monitor runs as happening now" do
    reconciler_event(at: now - 5.minutes)
    monitor!

    expect(open_row[:sighting]).to include(freshness: "happening_now", repair: "unknown")
  end

  it "reports a failed repair on a historical sighting" do
    reconciler_event(at: now - 3.hours, event_type: "repair_executed", repair_status: "failed")
    monitor!

    expect(open_row[:sighting]).to include(freshness: "historical", repair: "repair_failed")
  end

  it "gives state-checking invariants no sighting and lists resolved episodes" do
    InvariantViolation.create!(invariant_key: "retry_storms", fingerprint: "retry_storms:Job:5", severity: "critical",
      subject_type: "Job", subject_id: 5, message_params: { job: "JOB-5", step: "implement", count: 4, window_minutes: 30, classification: "deterministic" },
      details: {}, first_detected_at: now - 1.hour, last_detected_at: now)
    InvariantViolation.create!(invariant_key: "slot_holders", fingerprint: "slot_holders:Epic:11", severity: "warning",
      subject_type: "Epic", subject_id: 11, message_params: { unit: "WorkUnit 3", slot: "landing", repository: "o/r", reason: "cancelled" }, details: {},
      first_detected_at: now - 3.hours, last_detected_at: now - 2.hours, resolved_at: now - 2.hours)

    payload = described_class.new(now:).as_json

    expect(payload[:open].sole).to include(invariant: "retry_storms", window_seconds: nil, sighting: nil, sample_events: [])
    expect(payload[:resolved].sole).to include(invariant: "slot_holders", subject_type: "Epic", resolved_at: (now - 2.hours).iso8601)
    expect(payload[:invariants]).to include(include(key: "proved_unreachable", window_seconds: 24.hours.to_i))
  end
end
