require "rails_helper"

RSpec.describe "coworker Job lifecycle tools" do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-lifecycle", workspace_repo: repository.remote_url)
  end
  let_it_be(:chat) { ChatSession.create!(user: owner, repository: repository, title: "Maya") }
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

  def retryable_job
    job = Factories.job_record(user: owner, repository:, state: "failed", filed_by_coworker_id: coworker.id)
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed")
    workflow.update_columns(started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    step = Step.create!(workflow:, kind: "implement", position: 0)
    step.runs.create!(job:, trigger_kind: "initial", state: "failed", started_at: 5.minutes.ago, finished_at: 1.minute.ago)
    job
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
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)
    coworker.permission_rules.update!(
      capability: "coworker.jobs.cancel", approval_policy: "auto", scope: repository.id, actor: owner, constraints: { "mode" => "enabled" }
    )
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

  it "autonomously approves its own Job under the repository rule and records the rule" do
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)
    workflow = Workflow.create!(job:, trigger_kind: "initial")
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:required_reviews_satisfied?).with(workflow).and_return(true)
    coworker.permission_rules.update!(
      capability: "coworker.jobs.approve", approval_policy: "auto", scope: repository.id, actor: owner, constraints: { "mode" => "enabled" }
    )
    rule = coworker.permission_rules.rules.find { |candidate| candidate.capability.start_with?("coworker.jobs.approve") }

    response = Mcp::Tools::ApproveJobTool.call(job_id: job.id, server_context:)

    expect(response).not_to be_error
    expect(job.reload).to be_approved
    audit = Permissions::CoworkerAudit.events_for(coworker).last
    expect(audit.params).to include(
      "permission_rule_id" => rule.id, "job_id" => job.id,
      "autonomous_action" => "approve_job",
      "evidence" => include("action" => "approve_job", "repository_id" => repository.id, "permission_rule_id" => rule.id),
      "guardrail_outcomes" => include(
        "required_reviews" => include("passed" => true),
        "sensitive_change_carve_out" => include("passed" => true),
        "regression_proof" => include("passed" => true)
      )
    )
  end

  it "refuses an autonomous approval when the reviewed HEAD changed before the command" do
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)
    workflow = Workflow.create!(job:, trigger_kind: "initial")
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:required_reviews_satisfied?).with(workflow).and_return(true)
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:reviewed_head_sha).with(workflow)
      .and_return("reviewed-head", "current-head")
    coworker.permission_rules.update!(capability: "coworker.jobs.approve", approval_policy: "auto",
      scope: repository.id, actor: owner,
      constraints: { "mode" => "enabled", "max_self_approvals_per_day" => 1 })

    response = Mcp::Tools::ApproveJobTool.call(job_id: job.id, server_context:)

    expect(response).to be_error
    expect(response.content.first.fetch(:text)).to include("reviewed implementation HEAD is stale")
    expect(job.reload).to be_implemented
    expect(job.job_approvals).to be_empty
    events = Permissions::CoworkerAudit.events_for(coworker)
    reservation = events.find { |event| event.action == "coworker_job_autonomy_reserved" }
    expect(events.last).to have_attributes(action: "coworker_job_autonomy_reservation_released")
    expect(events.last.params).to include("reservation_id" => reservation.id)

    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:reviewed_head_sha).with(workflow).and_return("current-head")
    expect(coworker.job_autonomy.authorize(tool_name: "approve_job", repository:, job:)).to be_allowed
  end

  it "refuses an autonomous approval when the Job revision changed and releases its budget reservation" do
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)
    workflow = Workflow.create!(job:, trigger_kind: "initial")
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:required_reviews_satisfied?).with(workflow).and_return(true)
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:reviewed_head_sha).with(workflow).and_return("reviewed-head")
    coworker.permission_rules.update!(capability: "coworker.jobs.approve", approval_policy: "auto",
      scope: repository.id, actor: owner,
      constraints: { "mode" => "enabled", "max_self_approvals_per_day" => 1 })
    allow(Jobs::ApprovalCommand).to receive(:call).and_wrap_original do |original, **arguments|
      raced_job = arguments.fetch(:job)
      raced_job.update_column(:entity_revision, raced_job.entity_revision + 1)
      original.call(**arguments)
    end

    response = Mcp::Tools::ApproveJobTool.call(job_id: job.id, server_context:)

    expect(response).to be_error
    expect(response.content.first.fetch(:text)).to include("reviewed implementation revision or HEAD is stale")
    expect(job.reload).to be_implemented
    expect(job.job_approvals).to be_empty
    events = Permissions::CoworkerAudit.events_for(coworker)
    reservation = events.find { |event| event.action == "coworker_job_autonomy_reserved" }
    expect(events.last).to have_attributes(action: "coworker_job_autonomy_reservation_released")
    expect(events.last.params).to include("reservation_id" => reservation.id)
  end

  it "falls back to operator confirmation with the guardrail reason when self-approval is refused" do
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)
    workflow = Workflow.create!(job:, trigger_kind: "initial")
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:required_reviews_satisfied?).with(workflow).and_return(false)
    coworker.permission_rules.update!(capability: "coworker.jobs.approve", approval_policy: "auto",
      scope: repository.id, actor: owner, constraints: { "mode" => "enabled" })

    response = Mcp::Tools::ApproveJobTool.call(job_id: job.id, server_context:)

    expect(response).not_to be_error
    expect(job.reload).to be_implemented
    action = chat.pending_actions.last
    expect(action).to be_pending
    expect(action.payload["autonomy_refusal_reason"]).to include("Required reviews")
  end

  it "keeps operator confirmation for an ungranted own Job" do
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)

    response = Mcp::Tools::CloseJobTool.call(job_id: job.id, reason: "obsolete", server_context:)

    expect(response).not_to be_error
    expect(job.reload).to be_implemented
    expect(chat.pending_actions.last).to be_pending
  end

  it "records a shadow decision without performing the action" do
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)
    coworker.permission_rules.update!(
      capability: "coworker.jobs.cancel", approval_policy: "auto", scope: repository.id, actor: owner
    )

    response = Mcp::Tools::CloseJobTool.call(job_id: job.id, reason: "obsolete", server_context:)

    expect(response).not_to be_error
    expect(job.reload).to be_implemented
    pending = chat.pending_actions.last
    expect(pending).to be_pending
    shadow = coworker.job_autonomy_shadow_decisions.last
    expect(shadow).to have_attributes(action: "close_job", predicted_decision: "act", chat_pending_action: pending)
    expect(shadow.evidence).to include("job_id" => job.id, "repository_id" => repository.id)
    expect(shadow.guardrail_outcomes).to include(
      "repository_scope" => { "passed" => true, "repository_id" => repository.id },
      "own_job" => { "passed" => true }
    )
  end

  # Confirming the held request replays the tool through the same gate. The
  # shadow (or refused) autonomy branch ran before the gate looked at the
  # claimed invocation, so the replay just found or made another request: the
  # operator's confirmation reported success and the Job stayed as it was
  # (F165).
  it "performs the action when the operator confirms a shadow request" do
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)
    coworker.permission_rules.update!(
      capability: "coworker.jobs.cancel", approval_policy: "auto", scope: repository.id, actor: owner
    )
    Mcp::Tools::CloseJobTool.call(job_id: job.id, reason: "obsolete", server_context:)
    held = chat.pending_actions.last
    # The confirmed replay, as PendingActions::AuthorizedToolCall makes it:
    # the tool runs again carrying the claimed invocation the operator approved.
    allow(Mcp::Tools::AuthorizationSupport).to receive(:claimed_invocation_authorizes?).and_return(true)
    replay_context = server_context.merge(pending_action_id: held.id, authorized_invocation_id: 1,
                                          authorized_invocation_claim_key: "claim")

    Mcp::Tools::CloseJobTool.call(job_id: job.id, reason: "obsolete", server_context: replay_context)

    # The tool body ran: closing reaches its own mandatory confirmation, as
    # for a coworker without autonomy, instead of a second held request.
    expect(chat.pending_actions.where(action: "close_job")).to exist
    expect(chat.pending_actions.where(action: "coworker_tool_call").count).to eq(1)
    expect(coworker.job_autonomy_shadow_decisions.count).to eq(1)
  end

  it "does not give a regular chat a coworker's matching autonomy rule" do
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)
    regular_chat = ChatSession.create!(user: owner, repository:, title: "Operator chat")
    coworker.permission_rules.update!(
      capability: "coworker.jobs.cancel", approval_policy: "auto", scope: repository.id, actor: owner, constraints: { "mode" => "enabled" }
    )

    response = Mcp::Tools::CancelJobTool.call(
      job_id: job.id, reason: "Obsolete.", server_context: { chat_session: regular_chat }
    )

    expect(response).not_to be_error
    expect(job.reload).to be_implemented
    expect(regular_chat.pending_actions.last).to be_pending
  end

  it "autonomously cancels its own Job under the repository rule" do
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)
    coworker.permission_rules.update!(
      capability: "coworker.jobs.cancel", approval_policy: "auto", scope: repository.id, actor: owner, constraints: { "mode" => "enabled" }
    )

    response = Mcp::Tools::CloseJobTool.call(job_id: job.id, reason: "obsolete", server_context:)

    expect(response).not_to be_error
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("obsolete")
    expect(chat.pending_actions.last).to be_confirmed
    expect(Permissions::CoworkerAudit.events_for(coworker).last.params).to include(
      "job_id" => job.id, "autonomous_action" => "close_job"
    )
  end

  it "keeps confirmation for a successful close under the repository rule" do
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)
    coworker.permission_rules.update!(
      capability: "coworker.jobs.cancel", approval_policy: "auto", scope: repository.id, actor: owner, constraints: { "mode" => "enabled" }
    )

    response = Mcp::Tools::CloseJobTool.call(job_id: job.id, reason: "not_needed", server_context:)

    expect(response).not_to be_error
    expect(job.reload).to be_implemented
    expect(chat.pending_actions.last).to be_pending
  end

  it "autonomously submits feedback on its own Job under the repository rule" do
    job = Factories.job_record(user: owner, repository:, state: "implemented", filed_by_coworker_id: coworker.id)
    coworker.permission_rules.update!(
      capability: "coworker.jobs.feedback", approval_policy: "auto", scope: repository.id, actor: owner, constraints: { "mode" => "enabled" }
    )

    response = Mcp::Tools::SubmitChatFeedbackTool.call(
      job_id: job.id, feedback: "Exercise the broader failure path.", server_context:
    )

    expect(response).not_to be_error
    expect(chat.pending_actions.last).to be_confirmed
    expect(job.workflows.where(trigger_kind: "chat_feedback")).to exist
    expect(Permissions::CoworkerAudit.events_for(coworker).last.params).to include(
      "job_id" => job.id, "autonomous_action" => "submit_chat_feedback"
    )
  end

  it "autonomously retries its own Job under the repository rule" do
    job = retryable_job
    coworker.permission_rules.update!(
      capability: "coworker.jobs.retry", approval_policy: "auto", scope: repository.id, actor: owner, constraints: { "mode" => "enabled" }
    )

    response = Mcp::Tools::RetryJobTool.call(job_id: job.id, mode: "implementation", server_context:)

    expect(response).not_to be_error
    expect(chat.pending_actions.last).to be_confirmed
    expect(job.workflows.where(trigger_kind: "retry")).to exist
    expect(Permissions::CoworkerAudit.events_for(coworker).last.params).to include(
      "job_id" => job.id, "autonomous_action" => "retry_job"
    )
  end
end
