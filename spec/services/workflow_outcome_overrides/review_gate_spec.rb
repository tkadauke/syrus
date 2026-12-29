require "rails_helper"

RSpec.describe WorkflowOutcomeOverrides::ReviewGate do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:job) { Factories.job_record(user:, repository:, state: "failed") }
  let(:workflow) { Workflow.create!(job:, trigger_kind: "initial", state: "failed", started_at: 1.minute.ago) }
  let(:head) { "a" * 40 }
  let!(:implementation) do
    workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
      .runs.create!(job:, trigger_kind: "initial", state: "succeeded", head_sha: head)
  end
  let(:details) { { "reviewed_head_sha" => head, "required" => false, "failure_code" => "review_evidence_capture_failed" } }
  let(:review) { workflow.steps.create!(kind: "adversarial_review", position: 2, state: "failed", details:) }
  let!(:run) { review.runs.create!(job:, trigger_kind: "initial", state: "failed") }

  def candidate
    WorkflowOutcomeOverrides::CandidateResolver.for_job(job.reload).find { |value| value.gate_failure[:gate_kind].in?(%w[optional_review review_panel]) }
  end

  def record
    WorkflowOutcomeOverrides::Recorder.call(job:, fingerprint_digest: candidate.fingerprint.digest, actor: user,
      channel: "ui", reason: "Verified the reviewer outage", permission_decision: { "decision" => "confirmed" })
  end

  it "skips an unavailable optional review once and keeps the failed evidence" do
    continuation = workflow.steps.create!(kind: "summarize", state: "cancelled", position: 3)
    review.update!(next_step: continuation)
    override = record
    2.times { WorkflowOutcomeOverrides::Resumer.call(override:) }
    expect(review.reload).to be_skipped
    expect(run.reload).to be_failed
    expect(override.reload).to be_consumed
    expect(continuation.reload.runs.count).to eq(1)
  end

  it "rejects required, unclassified and stale review evidence" do
    review.update!(details: details.merge("required" => true))
    expect(candidate).to be_nil
    review.update!(details: details.except("failure_code"))
    expect(candidate).to be_nil
    review.update!(details:)
    override = record
    implementation.update!(head_sha: "b" * 40)
    expect { WorkflowOutcomeOverrides::Resumer.call(override:) }.to raise_error(WorkflowOutcomeOverrides::Resumer::ResumeFailed)
    expect(override.reload).not_to be_consumed
    expect(review.reload).to be_failed
  end

  context "with an active panel" do
    let(:vote) { { "iteration" => 1, "panel_id" => "panel", "verdict" => "needs_work", "provider" => "claude", "reviewed_head_sha" => head } }
    let(:aggregate) { vote.merge("aggregate" => true) }

    before do
      job.update_columns(state: "running")
      workflow.update_columns(state: "running")
      review.update_columns(kind: "review_panel_collect", state: "succeeded", loop_id: "review",
        details: { "reviewed_head_sha" => head, "panel_id" => "panel", "panel_review_kind" => "adversarial_review" })
      repair = workflow.steps.create!(kind: "implement", position: 3, loop_id: "review", iteration: 2)
      review.update!(next_step: repair)
      workflow.set_artifact!("adversarial_review_iterations", [ vote, aggregate ])
    end

    it "applies one panel decision without replacing any member vote" do
      other_job = Factories.job_record(user:, repository:, state: "failed")
      expect { WorkflowOutcomeOverrides::CandidateResolver.new(other_job).find!(candidate.fingerprint.digest) }
        .to raise_error(WorkflowOutcomeOverrides::CandidateResolver::NotFound)
      override = record
      WorkflowOutcomeOverrides::Resumer.call(override:)
      entries = workflow.reload.artifact("adversarial_review_iterations")
      expect(entries.first).to eq(vote)
      expect(entries.last).to include("effective_verdict" => "approved", "outcome_override_id" => override.id)
      expect(override.reload).to be_consumed
      expect(WorkflowOutcomeOverrides::CandidateResolver.for_job(job.reload)).to be_empty
      expect(other_job.reload).to be_failed
    end

    it "cannot consume a panel decision after a vote changes" do
      override = record
      workflow.set_artifact!("adversarial_review_iterations", [ vote.merge("critique" => "new"), aggregate ])
      expect { WorkflowOutcomeOverrides::Resumer.call(override:) }.to raise_error(WorkflowOutcomeOverrides::Resumer::ResumeFailed)
      expect(override.reload).not_to be_consumed
    end
  end
end
