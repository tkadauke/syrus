require "rails_helper"

RSpec.describe Mcp::Tools::RequestWorkflowOutcomeOverrideTool do
  it "persists the exact coworker selector identity for execution authorization" do
    job = Factories.job
    workflow = job.latest_workflow
    workflow.set_artifact!("security_review_iterations", [ {
      "iteration" => 1, "step_id" => 91, "run_id" => 92, "panel_id" => "security-panel",
      "provider" => "codex", "model" => "gpt-5", "verdict" => "needs_work", "critique" => "False positive."
    } ])
    workflow.steps.create!(kind: "review_panel_collect", position: 20, iteration: 1,
      details: { "panel_review_kind" => "security_review", "panel_id" => "security-panel", "reviewed_head_sha" => "d" * 40 })
    candidate = WorkflowOutcomeOverrides::CandidateResolver.for_job(job).sole
    chat = ChatSession.create!(user: job.user, repository: job.repository)
    agent = Coworkers::Coworker.create!(owner_user: job.user, name: "Reviewer", handle: "override-reviewer",
      state: "active", workspace_repo: "https://github.com/example/reviewer-home.git")

    response = described_class.call(job_id: job.id, fingerprint_digest: candidate.fingerprint.digest,
      reason: "Known false positive", server_context: { chat_session: chat, agent_actor: agent })

    expect(response).not_to be_error
    pending = chat.pending_actions.find(JSON.parse(response.content.first.fetch(:text)).fetch("pending_action_id"))
    expect(pending).to be_pending
    expect(pending.payload).to include(
      "fingerprint_digest" => candidate.fingerprint.digest,
      "permission_role" => AgentRole::COWORKER_CHAT,
      "subject_selector_type" => "agent", "subject_selector_id" => agent.id.to_s
    )
  end
end
