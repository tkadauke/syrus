require "rails_helper"

RSpec.describe App::WorkStatus do
  it "classifies every registered closure and alias, including contributed successes" do
    success = Job::ClosureReason.entry("custom_success", "bookkeeping", success: true)
    allow(Job::ClosureReason).to receive(:by_reason).and_return(Job::ClosureReason.by_reason.merge(success.reason => success))
    (Job::ClosureReason.values + Job::ClosureReason::LEGACY_ALIASES.keys + [ nil, "unknown" ]).each do |reason|
      canonical = Job::ClosureReason.normalize(reason)
      entry = Job::ClosureReason.find(canonical)
      expected = if %w[pr_merged external_pr_merged].include?(canonical)
        "merged"
      elsif entry&.success
        "success"
      elsif entry&.category == "gave_up"
        "gave_up"
      else
        "neutral"
      end
      expect(described_class.classify("closed", reason, running: true, blocker: "paused")[:outcome]).to eq(expected), reason.inspect
    end
  end

  it "distinguishes preemption, external closure, successful completion and merging" do
    { "cancelled" => "cancelled", "operator_cancelled" => "cancelled",
      "preempted" => "preempted", "external_pr_closed" => "closed", "external_pr_merged" => "merged",
      "promotion_landed" => "merged", "no_changes" => "no_change_needed", "investigation_reported" => "completed",
      "repair_exhausted" => "gave_up", nil => "closed" }.each do |reason, key|
      expect(described_class.classify("closed", reason)[:effective_state]).to eq(key)
    end
  end

  it "keeps each lifecycle state without runtime evidence" do
    Job.aasm.states.each do |state|
      expect(described_class.classify(state.name)[:effective_state]).to eq(state.name.to_s)
    end
    Epic::STATES.each do |state|
      expect(described_class.epic(state, landing: false)[:effective_state]).to eq(state)
      expect(described_class.epic(state, landing: true)[:effective_state]).to eq(state.in?(%w[done archived]) ? state : "landing")
    end
  end

  it "uses supplied evidence without loading associations" do
    job = Job.new(state: "approved")
    workflow = Workflow.new(state: "running", trigger_kind: "auto_merge")
    expect(described_class.job(job, workflow:)[:effective_state]).to eq("landing")
    expect(described_class.job(job, workflow:, repairing: true)[:effective_state]).to eq("repairing")
    expect(described_class.job(job, workflow:, blocked_reason: "dependency_failed")[:effective_state]).to eq("dependency_failed")
    workflow.assign_attributes(trigger_kind: "ci_failure", state: "queued")
    expect(described_class.job(job, workflow:)[:effective_state]).to eq("repairing")
    workflow.state = "succeeded"
    expect(described_class.job(job, workflow:)[:effective_state]).to eq("approved")
    job.manual_paused = true
    expect(described_class.job(job, running: true)[:effective_state]).to eq("paused")
    job.landing_failure_reason = "failure details"
    expect(described_class.job(job, running: true)[:effective_state]).to eq("landing_failed")
    expect(described_class.classify("restricted", "pr_merged", running: true, blocker: "paused")).to eq(
      state: "restricted", effective_state: "restricted", outcome: nil
    )
  end
end
