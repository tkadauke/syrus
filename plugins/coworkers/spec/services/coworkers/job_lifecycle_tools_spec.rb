require "rails_helper"

RSpec.describe "coworker Job lifecycle tools" do
  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-lifecycle", workspace_repo: repository.remote_url)
  end
  let(:chat) { ChatSession.create!(user: owner, repository: repository, title: "Maya") }
  let(:server_context) { { chat_session: chat, agent_actor: coworker } }

  before { Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main") }

  def payload(response) = JSON.parse(response.content.first.fetch(:text))

  def allow_job_lifecycle!
    coworker.permission_rules.update!(
      capability: Permissions::JobLifecycle::JOBS.delete_suffix("@v1"),
      approval_policy: "auto",
      actor: owner
    )
  end

  it "inherits eligible shared Job lifecycle tools for coworkers" do
    coworker_tools = McpToolRegistry.entries(surface: :coworker).select do |entry|
      entry.descriptor.capability == Permissions::JobLifecycle::JOBS
    end.map(&:tool_name)
    eligible_chat_tools = McpToolRegistry.entries(surface: :chat).select do |entry|
      entry.descriptor.capability == Permissions::JobLifecycle::JOBS &&
        Mcp::ChatToolParity.core_entry_in_context?(entry, :coworker)
    end.map(&:tool_name)

    expect(coworker_tools).to match_array(eligible_chat_tools)
    expect(coworker_tools).to include("close_job", "approve_job", "retry_job")
  end

  it "uses the shared lifecycle descriptor and typed close pending action" do
    allow_job_lifecycle!
    duplicate = Factories.job_record(user: owner, repository:, state: "implemented")
    canonical = Factories.job_record(user: owner, repository:, state: "implemented", issue_number: 43)

    response = Mcp::Tools::CloseJobTool.call(
      job_id: duplicate.id, reason: "duplicate",
      references: [ { type: "job", id: canonical.id } ],
      note: "QA confirmed the newer Job covers this work.", server_context:
    )

    result = payload(response)
    action = chat.pending_actions.find(result.fetch("pending_action_id"))
    entry = McpToolRegistry.entries(surface: :coworker).find { |candidate| candidate.tool == Mcp::Tools::CloseJobTool }
    expect(entry.descriptor).to have_attributes(
      capability: Permissions::JobLifecycle::JOBS,
      operation: "syrus.jobs/close@v1",
      defaults: include(AgentRole::COWORKER_CHAT => :ask)
    )
    expect(action).to have_attributes(
      action: "close_job", subject: coworker, reason: "QA confirmed the newer Job covers this work."
    )
    expect(action.payload).to include(
      "job_id" => duplicate.id, "closure_reason" => "duplicate",
      "references" => [ { "type" => "job", "id" => canonical.id } ]
    )
    expect(duplicate.reload).to be_implemented

    action.confirm!(user: owner)

    expect(duplicate.reload).to have_attributes(state: "closed", closure_reason: "duplicate", canonical_job_id: canonical.id)
    transition = StateTransition.for_subject(duplicate).recent.first
    expect(transition).to have_attributes(from_state: "implemented", to_state: "closed", source: "operator")
    expect(transition.metadata).to include(
      "actor_type" => "coworker", "actor_id" => coworker.id, "chat_session_id" => chat.id,
      "closure_note" => "QA confirmed the newer Job covers this work.",
      "closure_references" => [ { "type" => "job", "id" => canonical.id } ]
    )
  end

  it "closes its own bookkeeping Job without confirmation when lifecycle autonomy allows it" do
    allow_job_lifecycle!
    job = Factories.job_record(
      user: owner, repository:, state: "implemented", kind: "coworker_task", issue_number: nil,
      origin: "coworkers", origin_id: coworker.id.to_s
    )

    response = Mcp::Tools::CloseJobTool.call(job_id: job.id, reason: "coworker_task", server_context:)

    expect(payload(response)).to include("state" => "closed", "closure_reason" => "coworker_task")
    expect(chat.pending_actions).to be_empty
    expect(job.reload).to have_attributes(state: "closed", closure_reason: "coworker_task")
    transition = StateTransition.for_subject(job).recent.first
    expect(transition.metadata).to include(
      "actor_type" => "coworker", "actor_id" => coworker.id,
      "chat_session_id" => chat.id, "via" => "tool"
    )
  end

  it "requires confirmation when a coworker tries to close another Job" do
    allow_job_lifecycle!
    job = Factories.job_record(user: owner, repository:, state: "implemented")

    response = Mcp::Tools::CloseJobTool.call(job_id: job.id, reason: "not_needed", server_context:)

    action = chat.pending_actions.find(payload(response).fetch("pending_action_id"))
    expect(action).to have_attributes(action: "close_job")
    expect(job.reload).to be_implemented

    action.confirm!(user: owner)
    expect(StateTransition.for_subject(job).recent.first.metadata).to include(
      "actor_type" => "coworker", "actor_id" => coworker.id
    )
  end

  it "rejects inaccessible Jobs without creating a pending action" do
    allow_job_lifecycle!
    inaccessible = Factories.job_record(repository: Factories.repository(user: Factories.user), state: "implemented")

    response = Mcp::Tools::CloseJobTool.call(job_id: inaccessible.id, reason: "obsolete", server_context:)

    expect(response).to be_error
    expect(chat.pending_actions).to be_empty
    expect(inaccessible.reload).to be_implemented
  end

  it "enforces a canonical deny rule before creating the lifecycle pending action" do
    job = Factories.job_record(user: owner, repository:, state: "implemented")
    descriptor = McpToolRegistry.entries(surface: :coworker)
      .find { |entry| entry.tool == Mcp::Tools::CloseJobTool }.descriptor
    PermissionRule.create!(
      owner_user: owner, created_by_user: owner, updated_by_user: owner,
      subject_selector_type: "agent", subject_selector_id: coworker.id.to_s, subject_role_keys: [],
      capability: descriptor.capability, operation: descriptor.operation,
      resource_type: descriptor.resource_scope.type.to_s, resource_scope: {}, constraints: {},
      policy: "deny", policy_layer: "agent", source: "operator", provenance: {}
    )

    response = Mcp::Tools::CloseJobTool.call(job_id: job.id, reason: "obsolete", server_context:)

    expect(response).to be_error
    expect(chat.pending_actions).to be_empty
    expect(job.reload).to be_implemented
  end
end
