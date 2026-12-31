require "rails_helper"

RSpec.describe WorkflowOutcomeOverrides::ReviewVerdict do
  let_it_be(:user) { Factories.user }
  let_it_be(:job) { Factories.job(user:) }
  let(:workflow) { job.workflows.last }
  let(:collector) do
    Step.create!(workflow:, kind: "adversarial_review", position: 10, iteration: 1,
      details: { "reviewed_head_sha" => reviewed_head_sha })
  end
  let(:reviewed_head_sha) { "a" * 40 }
  let(:vote) do
    { "iteration" => 1, "step_id" => 40, "provider" => "codex",
      "model" => "gpt-5", "verdict" => "needs_work", "critique" => "False positive." }
  end

  def record_override
    identity = described_class.gate_identity(review_kind: "adversarial_review", panel_id: nil, vote:)
    digest = described_class.evidence_digest(vote)
    WorkflowOutcomeOverride.record!(
      gate_failure: { outcome: "failed", technically_overridable: true, structural: false,
                      gate_identity: identity, evidence_digest: digest },
      job:, workflow:, step: collector, actor: user, gate_kind: "review",
      gate_identity: identity, candidate_head_sha: reviewed_head_sha,
      prompt_version: "adversarial_review", evidence_digest: digest,
      channel: "ui", reason: "Confirmed false positive",
      permission_decision: { "state" => "allow" }
    )
  end

  it "applies an exact review override only once" do
    override = record_override
    arguments = {
      workflow:, collector_step: collector, review_kind: "adversarial_review",
      panel_id: nil, reviewed_head_sha:, vote:
    }

    first = described_class.apply!(**arguments)
    second = described_class.apply!(**arguments)

    expect(first).to include("effective_verdict" => "approved", "outcome_override_id" => override.id)
    expect(second).to eq(vote)
    expect(override.reload).to be_consumed
  end

  it "does not apply an override bound to another Workflow" do
    override = record_override
    other_workflow = Workflow.create!(
      job:, user: job.user, trigger_kind: workflow.trigger_kind,
      agent_provider: job.agent_provider, priority: job.priority
    )
    other_collector = Step.create!(workflow: other_workflow, kind: "adversarial_review", position: 10,
      iteration: 1, details: { "reviewed_head_sha" => reviewed_head_sha })

    result = described_class.apply!(
      workflow: other_workflow, collector_step: other_collector,
      review_kind: "adversarial_review", panel_id: nil,
      reviewed_head_sha:, vote:
    )

    expect(result).to eq(vote)
    expect(override.reload).not_to be_consumed
  end
end
