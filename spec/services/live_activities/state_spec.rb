require "rails_helper"

RSpec.describe LiveActivities::State do
  it "maps active, blocked, and terminal jobs without exposing job content" do
    job = Struct.new(:state, :start_blocked_reason, :closure_reason).new("running", nil, nil)
    expect(described_class.for(job)).to have_attributes(phase: "Running", outcome: nil, terminal?: false)

    blocked = Struct.new(:state, :start_blocked_reason, :closure_reason).new("queued", "no_capable_worker", nil)
    expect(described_class.for(blocked)).to have_attributes(phase: "Blocked", outcome: "blocked", terminal?: false)

    closed = Struct.new(:state, :start_blocked_reason, :closure_reason).new("closed", nil, nil)
    expect(described_class.for(closed)).to have_attributes(phase: "Completed", outcome: "completed", terminal?: true)

    successful = Struct.new(:state, :start_blocked_reason, :closure_reason).new("closed", nil, "pr_merged")
    expect(described_class.for(successful)).to have_attributes(phase: "Completed", outcome: "completed", terminal?: true)

    failed = Struct.new(:state, :start_blocked_reason, :closure_reason).new("closed", nil, "too_many_failures")
    expect(described_class.for(failed)).to have_attributes(phase: "Finished", outcome: "failed", terminal?: true)
  end
end
