require "rails_helper"

RSpec.describe LiveActivities::State do
  it "maps active, blocked, and terminal Jobs to redacted content state" do
    job = Factories.job_record(state: "running", issue_title: "sensitive title", issue_body: "secret prompt")
    state = described_class.new(job, now: Time.zone.parse("2026-11-29 12:00:00")).as_json
    expect(state).to include(phase: "Running", terminal: false)
    expect(state.to_json).not_to include("sensitive", "secret")

    job.update!(needs_attention: true, needs_attention_reason: "agent_cannot_proceed")
    expect(described_class.new(job).as_json).to include(phase: "Blocked", outcome: "Blocked")

    job.update!(needs_attention: false, needs_attention_reason: nil, state: "failed")
    expect(described_class.new(job).as_json).to include(phase: "Failed", outcome: "Failed", terminal: true)
  end
end
