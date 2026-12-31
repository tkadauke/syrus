require "rails_helper"

RSpec.describe PendingActions::WorkflowOutcomeOverride do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:job) { Factories.job(user:, repository:) }
  let_it_be(:chat_session) { ChatSession.create!(user:, repository:) }

  def pending_action
    chat_session.pending_actions.create!(
      action: "workflow_outcome_override", requested_by: "agent", reason: "Known false positive",
      payload: {
        "job_id" => job.id, "fingerprint_digest" => "f" * 64,
        "gate_kind" => "implementation_grader", "gate_identity" => "//:grade/rspec",
        "candidate_head_sha" => "a" * 40, "evidence_digest" => "e" * 64,
        "consequence" => "The failure remains visible.",
        "permission_role" => AgentRole::CHAT_PLANNER,
        "subject_selector_type" => "interactive_chat"
      }
    )
  end

  it "lets a permission-authorized non-admin confirm without optional guidance fields" do
    action = pending_action
    workflow = job.workflows.last
    workflow.steps.create!(kind: "grader", position: 10, state: "failed", details: {
      "name" => "rspec", "required" => true, "technically_overridable" => true,
      "command" => "bin/rspec", "exit_code" => 1, "output" => "known false positive"
    })
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "a" * 40)
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "plan-v1")
    candidate = WorkflowOutcomeOverrides::CandidateResolver.for_job(job).sole
    action.update!(payload: action.payload.merge(candidate.as_json.stringify_keys))
    allow(WorkflowOutcomeOverrides::Authority).to receive(:call).and_call_original
    allow(WorkflowOutcomeOverrides::Resumer).to receive(:call).and_call_original

    expect(action.confirm!(user:)).to be(true)
    expect(WorkflowOutcomeOverrides::Authority).to have_received(:call).with(hash_including(
      role: AgentRole::CHAT_PLANNER, subject_selector_type: "interactive_chat",
      subject_selector_id: nil
    ))
    override = WorkflowOutcomeOverride.find(action.reload.payload.fetch("workflow_outcome_override_id"))
    expect(override).to have_attributes(
      actor: user, reason: action.reason, evidence_digest: candidate.gate_failure.fetch(:evidence_digest),
      permission_decision: include("operation" => "syrus.workflow_outcome_overrides/execute@v1", "pending_action_id" => action.id)
    )
    expect(WorkflowOutcomeOverrides::Resumer).to have_received(:call).with(hash_including(override:))
  end

  it "refuses a chat owned by a collaborator with only read access to the Job" do
    reader = Factories.user
    repository.repository_memberships.create!(user: reader, role: "read")
    reader_chat = ChatSession.create!(user: reader, repository:)
    action = reader_chat.pending_actions.create!(
      action: "workflow_outcome_override", requested_by: "agent", reason: "Known false positive",
      payload: pending_action.payload
    )

    expect { PendingActions::WorkflowOutcomeOverride.new(action).execute }
      .to raise_error(Mcp::Tools::AuthorizationSupport::AuthorizationError)
    expect(WorkflowOutcomeOverride.where(job:)).to be_empty
  end

  it "rejects an agent selector without its exact identity" do
    action = pending_action
    action.payload = action.payload.merge(
      "subject_selector_type" => "agent", "subject_selector_id" => nil
    )

    expect(action).not_to be_valid
    expect(action.errors[:payload]).to be_present
  end
end
