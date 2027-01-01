require "rails_helper"
require "support/unlanding_feature"

# Not :full_chat_access: grant_tool_access below applies a profile plan, which
# revokes every rule the account holds for the selector before it writes the
# ones it keeps, so a full grant first was only written to be revoked.
RSpec.describe "Mcp::Tools job control tools" do
  let_it_be(:_bootstrap_admin) { Factories.user(admin: true) }

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  before do
    grant_tool_access(
      Mcp::Tools::SetJobPriorityTool,
      Mcp::Tools::AssignJobToEpicTool,
      Mcp::Tools::RemoveJobFromEpicTool,
      Mcp::Tools::UpdateJobTool
    )
  end

  def grant_tool_access(*tools, grantee: user)
    management = Permissions::Management.new(grantee)
    operations = tools.map { |tool| McpToolRegistry.entry_for(tool).descriptor.operation }
    plan = management.profile_plan(profile_key: "full_access@v1", subject_selector_type: "interactive_chat")
    plan[:replacements].select! { |replacement| replacement[:descriptor].operation.in?(operations) }
    management.apply_profile!(plan:, actor: grantee)
  end

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [
        Mcp::Tools::InspectWorkflowOutcomeOverridesTool,
        Mcp::Tools::RequestWorkflowOutcomeOverrideTool,
        Mcp::Tools::ApproveJobTool,
        Mcp::Tools::UnapproveJobTool,
        Mcp::Tools::SetJobPriorityTool,
        Mcp::Tools::AssignJobToEpicTool,
        Mcp::Tools::RemoveJobFromEpicTool,
        Mcp::Tools::UpdateJobTool,
        Mcp::Tools::CancelJobTool,
        Mcp::Tools::CloseJobTool,
        Mcp::Tools::HoldJobRelaunchesTool,
        Mcp::Tools::RebuildMergeTrainTool,
        Mcp::Tools::EjectTrainMemberTool,
        Mcp::Tools::CloseJobSuccessfullyTool,
        Mcp::Tools::RetryJobTool,
        Mcp::Tools::BaseRefreshRetryJobTool,
        Mcp::Tools::ForceFailJobTool,
        Mcp::Tools::RebaseJobTool,
        Mcp::Tools::UnlandJobTool,
        Mcp::Tools::UnlandEpicTool
      ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(name, arguments = {})
    raw = server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: name, arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def payload(response)
    JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
  end

  it "requests one confirmation from inspected review evidence and resumes only after approval" do
    job = Factories.job_record(user:, repository:, state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed", started_at: 1.minute.ago)
    head = "a" * 40
    workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
      .runs.create!(job:, trigger_kind: "initial", state: "succeeded", head_sha: head)
    review = workflow.steps.create!(kind: "adversarial_review", position: 2, state: "failed",
      details: { "required" => true, "reviewed_head_sha" => head, "failure_code" => "review_execution_unavailable" })
    review.runs.create!(job:, trigger_kind: "initial", state: "failed")

    inspected = payload(call_tool("inspect_workflow_outcome_overrides", job_id: job.id))
    digest = inspected.fetch(:candidates).sole.fetch(:fingerprint_digest)
    result = payload(call_tool("request_workflow_outcome_override",
      job_id: job.id, fingerprint_digest: digest, reason: "Verified outage"))
    action = chat_session.pending_actions.find(result.fetch(:pending_action_id))
    expect(action.action).to eq("workflow_outcome_override")
    expect(review.reload).to be_failed
    expect(action.confirm!(user:)).to be(true)
    expect(review.reload).to be_skipped
    expect(WorkflowOutcomeOverride.find_by!(fingerprint_digest: digest)).to have_attributes(
      actor: user, channel: "agent", reason: "Verified outage", consumed_at: be_present
    )
  end

  it "returns the durable approval receipt from a repeated chat approval" do
    job = Factories.job_record(repository:, state: "implemented")

    first = call_tool("approve_job", job_id: job.id)
    second = call_tool("approve_job", job_id: job.id)

    expect(payload(first)).to include(job_id: job.id, new_state: "approved", receipt: "approved")
    expect(payload(second)).to include(job_id: job.id, new_state: "approved", receipt: "already_applied")
    expect(job.job_approvals.where(user:).count).to eq(1)
  end

  it "returns an actionable chat error for retryable approval contention" do
    job = Factories.job_record(repository:, state: "implemented")
    result = Jobs::ApprovalCommand::Result.new(
      status: :retryable, job:, approval_created: false
    )
    allow(Jobs::ApprovalCommand).to receive(:call).and_return(result)

    response = call_tool("approve_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("temporarily blocked by database contention; retry")
  end

  it "returns a chat validation error when the Job is not implemented" do
    job = Factories.job_record(repository:, state: "queued")

    response = call_tool("approve_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("job must be in implemented state")
    expect(job.reload).to be_queued
  end

  # RetryWorkflowEligibility requires a prior initial workflow run before a
  # Job is eligible for a retry workflow, so retry_job specs need a Job whose
  # initial workflow has actually run rather than the bare Factories.job_with_run(_record).
  def make_retryable_job(**attrs)
    Factories.job_with_run(
      repository:, **attrs,
      workflow_attrs: { state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago },
      step_attrs: { state: "failed" },
      run_attrs: { state: "failed", started_at: 5.minutes.ago, finished_at: 1.minute.ago }
    )
  end

  def classify_retryable_timeout(job)
    step = job.workflows.find_by!(trigger_kind: "initial").steps.find_by!(kind: "implement")
    step.update!(state: "failed")
    step.latest_run.create_run_failure_classification!(classification: "timeout", retryable: true,
      confidence: 0.9, classified_at: Time.current)
  end

  it "creates a pending cancel_job confirmation without executing it" do
    job = Factories.job_with_run(repository: repository)

    response = call_tool("cancel_job", job_id: job.id, reason: "No longer needed.")
    body = payload(response)
    pending_action = chat_session.pending_actions.find(body[:pending_action_id])

    expect(body).to include(message: "Cancel #{job.slug}? Cancellation requires operator confirmation.")
    expect(pending_action).to be_pending
    expect(pending_action).to have_attributes(action: "cancel_job", requested_by: "agent")
    expect(pending_action.payload).to eq("job_id" => job.id, "reason" => "No longer needed.")
    expect(job.reload).to be_open
  end

  {
    "hold_job_relaunches" => { reason: "Investigate repeated launches" },
    "close_job" => { operation: "abandon", reason: "cancelled" }
  }.each do |tool, args|
    it "denies #{tool} to a creator after execution ownership moved" do
      job = Factories.job_record(repository:, owner_user: Factories.user, state: "failed", runaway_protection: "failed_workflows")
      response = call_tool(tool, **args, job_id: job.id)
      expect(response.dig(:result, :isError)).to be(true)
      expect(ChatPendingAction.where(chat_session:)).to be_empty
    end

    it "allows the visible execution owner to confirm #{tool} on another creator's Job" do
      job = Factories.job_record(repository:, user: Factories.user, owner_user: user, state: "failed", runaway_protection: "failed_workflows")
      response = call_tool(tool, **args, job_id: job.id)
      pending = ChatPendingAction.find(payload(response).fetch(:pending_action_id))
      pending.confirm!(user:)
      expect(job.reload).to (args[:operation] ? be_closed : be_manual_paused)
    end

    it "refuses #{tool} before capturing a snapshot if repository access was revoked" do
      job = Factories.job_record(repository:, state: "failed", runaway_protection: "failed_workflows")
      response = call_tool(tool, **args, job_id: job.id)
      pending = ChatPendingAction.find(payload(response).fetch(:pending_action_id))
      RepositoryMembership.where(repository:, user:).delete_all
      expect { pending.confirm!(user:) }.to raise_error(PendingActions::PreconditionMoot)
      expect(pending.reload.before_snapshot).to be_blank
      expect(pending.after_snapshot).to be_blank
      expect(job.reload).to be_failed
      expect(job).not_to be_manual_paused
    end
  end

  it "rechecks execution ownership under the Job lock" do
    job = Factories.job_record(repository:, state: "failed", runaway_protection: "failed_workflows")
    owner = Factories.user
    allow(Lineage).to receive(:lock_active_work!).and_wrap_original do |original, record|
      Job.where(id: record.id).update_all(owner_user_id: owner.id)
      original.call(record)
    end
    expect { Repairs::JobOperation.call(job:, user:, origin: "tool", operation: "hold") }
      .to raise_error(PendingActions::PreconditionMoot)
    expect(job.reload).not_to be_manual_paused
  end

  [ { operation: "abandon", reason: "cancelled" }, { reason: "cancelled" } ].each do |options|
    it "refuses #{options[:operation] || "ordinary closure"} after reassignment without cancelling work" do
      job = Factories.job(repository:)
      run = job.initial_run
      arguments = options.merge(job_id: job.id)
      pending = ChatPendingAction.find(payload(call_tool("close_job", arguments)).fetch(:pending_action_id))
      job.update!(owner_user_id: Factories.user.id)
      expect(JobPolicy.new(user, job).show?).to be(true)
      expect(call_tool("close_job", arguments).dig(:result, :isError)).to be(true)
      expect { pending.confirm!(user:) }.to raise_error(PendingActions::PreconditionMoot)
      expect(pending.reload.execution_error_code).to eq("execution_forbidden")
      expect(job.reload).to be_open
      expect(run.reload).to be_queued
    end
  end

  it "lets the current execution owner close a no-change job created by someone else" do
    job = Factories.job_record(repository:, user: Factories.user, owner_user: user, state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "failed")
    workflow.steps.create!(kind: "implement", position: 1, state: "failed", details: { "failure_code" => "no_changes_produced" })
    response = call_tool("close_job", job_id: job.id, operation: "close_no_change", reason: "not_needed")
    ChatPendingAction.find(payload(response).fetch(:pending_action_id)).confirm!(user:)
    expect(job.reload).to have_attributes(state: "closed", closure_reason: "not_needed")
  end

  it "checks typed closure evidence before the card and cancels a moot abandon" do
    job = Factories.job_record(repository:, state: "failed")
    response = call_tool("close_job", job_id: job.id, operation: "close_no_change", reason: "not_needed")
    expect(response.dig(:result, :isError)).to be(true)
    expect(ChatPendingAction.where(chat_session:)).to be_empty

    response = call_tool("close_job", job_id: job.id, operation: "abandon", reason: "cancelled")
    pending = ChatPendingAction.find(payload(response).fetch(:pending_action_id))
    job.update!(landed_sha: "a" * 40)
    expect { pending.confirm!(user:) }.to raise_error(PendingActions::PreconditionMoot)
    expect(pending.reload).to have_attributes(state: "cancelled", execution_error_code: "delivery_evidence")
    expect(job.reload).to be_failed
  end

  it "cancels a successful no-change decision if a PR appeared after the offer" do
    job = Factories.job_record(repository:, state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "failed")
    workflow.steps.create!(kind: "implement", position: 1, state: "failed", details: { "failure_code" => "no_changes_produced" })
    arguments = { job_id: job.id, operation: "close_no_change", reason: "not_needed" }
    pending = ChatPendingAction.find(payload(call_tool("close_job", arguments)).fetch(:pending_action_id))

    job.update!(pr_number: 42)
    expect { pending.confirm!(user:) }.to raise_error(PendingActions::PreconditionMoot)
    expect(pending.reload).to have_attributes(state: "cancelled", execution_error_code: "existing_pull_request")
    expect(job.reload).to be_failed
    expect(call_tool("close_job", arguments).dig(:result, :isError)).to be(true)
  end

  it "confirms a typed no-change closure with the registered successful reason" do
    job = Factories.job_record(repository:, state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "failed")
    workflow.steps.create!(kind: "implement", position: 1, state: "failed", details: { "failure_code" => "no_changes_produced" })
    response = call_tool("close_job", job_id: job.id, operation: "close_no_change", reason: "not_needed")
    ChatPendingAction.find(payload(response).fetch(:pending_action_id)).confirm!(user:)
    expect(job.reload).to have_attributes(state: "closed", closure_reason: "not_needed")
  end

  it "rejects a train with a member outside the invocation scope before checking GitHub" do
    train = MergeTrain.create!(repository:, priority: "medium", base_branch: "main", state: "failed")
    jobs = 2.times.map do |index|
      job = Factories.job_record(repository:, issue_number: index + 1, state: "approved")
      train.members.create!(job:, position: index, head_sha: "a" * 40)
      job
    end
    tool = Mcp::Tools::RebuildMergeTrainTool
    context = McpToolContext.new(surface: :chat, role: AgentRole::CHAT_PLANNER, user:, allowed_job_ids: [ jobs.first.id ])
    allow(tool).to receive(:mcp_context).and_return(context)
    user.update!(github_token: "ghp_reader")
    response = call_tool("rebuild_merge_train", job_id: jobs.first.id, reason: "Retry")
    expect(payload(response)).to eq(error: "not_authorized")
    expect(a_request(:any, %r{\Ahttps://api\.github\.com/})).not_to have_been_made
    expect(ChatPendingAction.where(chat_session:)).to be_empty
  end

  it "preflights before proposing a train repair and rechecks on confirmation" do
    epic = Factories.epic(user:, repository:, state: "in_progress")
    job = Factories.job_record(user:, repository:, epic:, state: "approved", pr_number: 21, branch_name: "feature")
    train = MergeTrain.create!(epic:, repository:, base_branch: repository.default_branch, state: "failed")
    train.members.create!(job:, position: 0, head_sha: "a" * 40)
    user.update!(github_token: "ghp_reader")
    pr = { state: "open", mergeable: false, head: { sha: "a" * 40 } }
    stub_request(:get, "https://api.github.com/repos/#{repository.slug}/pulls/21").to_return { { body: pr.to_json, headers: { "Content-Type" => "application/json" } } }
    args = { job_id: job.id, reason: "Retry verified work" }
    expect { call_tool("rebuild_merge_train", args) }.not_to change(ChatPendingAction, :count)
    expect { call_tool("eject_train_member", args) }.not_to change(ChatPendingAction, :count)
    pr[:mergeable] = true
    response = call_tool("rebuild_merge_train", args)
    expect(response.dig(:result, :isError)).to be_falsey, response.inspect
    pending = ChatPendingAction.find(payload(response).fetch(:pending_action_id))
    expect(pending.payload["train_id"]).to eq(train.id)
    allow(StepDispatcher).to receive(:start_workflow)
    expect { pending.confirm!(user:) }.to change(MergeTrain, :count).by(1)
  end

  it "checks execution ownership at hold proposal and again after reassignment" do
    job = Factories.job_record(repository:, state: "failed", runaway_protection: "failed_workflows")
    arguments = { job_id: job.id, reason: "Inspect repeated launches" }
    pending = ChatPendingAction.find(payload(call_tool("hold_job_relaunches", arguments)).fetch(:pending_action_id))
    job.update!(owner_user_id: Factories.user.id)
    expect(JobPolicy.new(user, job).show?).to be(true)
    expect(call_tool("hold_job_relaunches", arguments).dig(:result, :isError)).to be(true)
    expect { pending.confirm!(user:) }.to raise_error(PendingActions::PreconditionMoot)
    expect(pending.reload.execution_error_code).to eq("execution_forbidden")
    expect(job.reload).not_to be_manual_paused
  end

  it "lets the current execution owner confirm a hold on a job created by someone else" do
    job = Factories.job_record(repository:, user: Factories.user, owner_user: user,
      state: "failed", runaway_protection: "failed_workflows")
    response = call_tool("hold_job_relaunches", job_id: job.id, reason: "Inspect repeated launches")
    ChatPendingAction.find(payload(response).fetch(:pending_action_id)).confirm!(user:)
    expect(job.reload).to be_manual_paused
  end

  it "holds relaunches without requiring a dependency edit" do
    job = Factories.job_record(repository:, state: "failed")
    arguments = { job_id: job.id, reason: "Inspect repeated launches" }
    expect(call_tool("hold_job_relaunches", arguments).dig(:result, :isError)).to be(true)
    job.update!(runaway_protection: "failed_workflows")
    pending = ChatPendingAction.find(payload(call_tool("hold_job_relaunches", arguments)).fetch(:pending_action_id))
    expect(pending.payload).to include("reason_code" => "runaway_protection", "release_condition" => "manual_unpause")
    pending.confirm!(user:)
    expect(job.reload).to be_manual_paused
  end

  it "requires a registered close_job reason and its declared evidence" do
    job = Factories.job_with_run(repository: repository)

    expect(call_tool("close_job", job_id: job.id, reason: "made_up").dig(:result, :content, 0, :text))
      .to match(/not one of|unknown closure reason/)
    expect(call_tool("close_job", job_id: job.id, reason: "implemented_elsewhere").dig(:result, :content, 0, :text))
      .to match(/requires at least one reference/)
    expect(call_tool("close_job", job_id: job.id, reason: "wont_do").dig(:result, :content, 0, :text))
      .to match(/requires a note/)
  end

  it "rejects a PR reference that is not recorded in the Job repository" do
    job = Factories.job_with_run(repository: repository)

    response = call_tool(
      "close_job", job_id: job.id, reason: "implemented_elsewhere",
      references: [ { type: "pr", id: 99_999 } ]
    )

    expect(response.dig(:result, :content, 0, :text)).to match(/referenced PR must be recorded/)
    expect(chat_session.pending_actions).to be_empty
  end

  it "creates one typed close_job pending action and records provenance on confirmation" do
    job = Factories.job(repository: repository)
    replacement = Factories.job(repository: repository)
    response = call_tool("close_job", job_id: job.id, reason: "superseded",
                         references: [ { type: "job", id: replacement.id } ])
    body = payload(response)
    pending = chat_session.pending_actions.find(body.fetch(:pending_action_id))

    expect(pending).to have_attributes(action: "close_job", requested_by: "agent")
    pending.confirm!(user: user)

    expect(job.reload).to have_attributes(state: "closed", closure_reason: "superseded")
    transition = StateTransition.for_subject(job).where(to_state: "closed").last
    expect(transition.metadata).to include(
      "actor_type" => "agent",
      "actor_id" => chat_session.id,
      "via" => "tool",
      "closure_references" => [ { "type" => "job", "id" => replacement.id } ]
    )
  end

  it "rechecks cancellation safety after locking a stale Job" do
    job = Factories.job_record(repository: repository, state: "implemented")
    body = payload(call_tool("cancel_job", job_id: job.id, reason: "No longer needed."))
    pending_action = chat_session.pending_actions.find(body.fetch(:pending_action_id))

    allow_any_instance_of(Job).to receive(:lock!) do |locked_job|
      locked_job.update_column(:landed_sha, "landed-while-confirming")
      locked_job.reload
    end

    expect { pending_action.confirm!(user: user) }
      .to raise_error(ArgumentError)
    expect(job.reload).to be_implemented
    expect(StateTransition.for_subject(job).where(to_state: "closed")).to be_empty
  end

  def stub_unland_plan(original)
    plan = Unlanding::Create::Plan.new(
      original:, affected: [ original.slug ], base_sha: "base", commit_shas: [ "abc" ],
      files: [], dependents: [], deployment_stages: [], warnings: [], graders: [ "smoke" ]
    )
    allow(Unlanding::Create).to receive(:plan!).and_call_original
    allow(Unlanding::Create).to receive(:plan!).with(hash_including(original:, user:)).and_return(plan)
  end

  it "does not execute unland_job or unland_epic while the flag is off" do
    job = Factories.job_record(repository: repository, state: "closed", closure_reason: "pr_merged", landed_sha: "abc")
    epic = Factories.epic(user: user, repository: repository, state: "done")

    [ [ "unland_job", { job_id: job.id } ], [ "unland_epic", { epic_id: epic.id } ] ].each do |name, args|
      response = call_tool(name, args)
      expect(response.dig(:result, :isError) || response[:error]).to be_truthy
    end
    expect(chat_session.pending_actions.where(action: %w[unland_job unland_epic])).to be_empty
    expect(job.rollback_jobs).to be_empty
    expect(epic.rollback_jobs).to be_empty
  end

  it "rechecks the flag at confirmation so a drafted unland cannot run after disablement" do
    enable_unlanding!
    job = Factories.job_record(repository: repository, state: "closed", closure_reason: "pr_merged", landed_sha: "abc")
    stub_unland_plan(job)
    body = payload(call_tool("unland_job", job_id: job.id))
    pending = chat_session.pending_actions.find(body.fetch(:pending_action_id))

    disable_unlanding!
    expect(RepositoryBareClone).not_to receive(:new)

    jobs = Job.count
    expect { pending.confirm!(user: user) }.to raise_error(Unlanding::Eligibility::Disabled)
    expect(Job.count).to eq(jobs)
    expect(pending.reload).not_to be_confirmed
  end

  it "returns the unland preflight and waits for confirmation before creating rollback work" do
    enable_unlanding!
    job = Factories.job_record(repository: repository, state: "closed", closure_reason: "pr_merged", landed_sha: "abc")
    stub_unland_plan(job)

    body = payload(call_tool("unland_job", job_id: job.id))
    pending = chat_session.pending_actions.find(body.fetch(:pending_action_id))

    expect(body).to include(subject: job.slug, commits: [ "abc" ], graders: [ "smoke" ])
    expect(pending).to have_attributes(action: "unland_job", state: "pending")
    expect(job.rollback_jobs).to be_empty
  end

  it "returns the Epic unland preflight and waits for confirmation before creating rollback work" do
    enable_unlanding!
    epic = Factories.epic(user: user, repository: repository, state: "done")
    stub_unland_plan(epic)

    body = payload(call_tool("unland_epic", epic_id: epic.id))
    pending = chat_session.pending_actions.find(body.fetch(:pending_action_id))

    expect(body).to include(subject: epic.slug, affected: [ epic.slug ], commits: [ "abc" ], graders: [ "smoke" ])
    expect(pending).to have_attributes(action: "unland_epic", state: "pending")
    expect(epic.rollback_jobs).to be_empty
  end

  it "creates a bounded, deduplicated normal rebase group without force-rebase payloads" do
    jobs = [
      Factories.job_record(repository: repository, pr_number: 41),
      Factories.job_record(repository: repository, issue_number: 43, pr_number: 42)
    ]

    response = call_tool("rebase_job", job_ids: [ jobs.first.id, jobs.first.id, jobs.last.id ], reason: "Recover from shared base drift.")
    group = PendingActionGroup.find(payload(response).fetch(:pending_action_group_id))

    expect(group.chat_pending_actions.map(&:payload)).to eq(jobs.map { |job| { "job_id" => job.id } })
    expect(group.chat_pending_actions.pluck(:action).uniq).to eq([ "rebase_job" ])
    expect(group.reason).to eq("Recover from shared base drift.")
  end

  it "refuses rebase_job before creating a card when the Job has no PR" do
    job = Factories.job_record(repository: repository, pr_number: nil, external_pr_number: nil)

    response = call_tool("rebase_job", job_id: job.id, reason: "Bring the branch current.")

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("no PR")
    expect(chat_session.pending_actions.where(action: "rebase_job")).to be_empty
  end

  it "cancels rebase_job as moot when the PR is removed before confirmation" do
    job = Factories.job_record(repository: repository, pr_number: 41)
    response = call_tool("rebase_job", job_id: job.id, reason: "Bring the branch current.")
    action = chat_session.pending_actions.find(payload(response).fetch(:pending_action_id))
    job.update_columns(pr_number: nil, external_pr_number: nil)

    expect { action.confirm!(user: user) }.to raise_error(PendingActions::PreconditionMoot)
    expect(action.reload).to have_attributes(
      state: "cancelled", execution_status: "moot", execution_error_code: "missing_pull_request"
    )
  end

  it "collapses a bulk rebase selection to one confirmation per stack" do
    root = Factories.job_record(repository: repository, pr_number: 100, branch_name: "stack/root")
    stack = 21.times.each_with_object([ root ]) do |index, jobs|
      jobs << Factories.job_record(
        repository: repository,
        issue_number: 200 + index,
        pr_number: 101 + index,
        branch_name: "stack/member-#{index}",
        parent_job: jobs.last
      )
    end

    response = call_tool("rebase_job", job_ids: stack.map(&:id), reason: "Recover the selected stack once.")
    group = PendingActionGroup.find(payload(response).fetch(:pending_action_group_id))

    expect(group.chat_pending_actions.sole.payload).to eq("job_id" => root.id)
  end

  it "rejects normal bulk rebases when a selected stack already has a rebase" do
    job = Factories.job_record(repository: repository, pr_number: 41)
    other = Factories.job_record(repository: repository, issue_number: 43, pr_number: 42)
    RebaseWorkflowSelector.instantiate(job: other)

    response = call_tool("rebase_job", job_ids: [ job.id, other.id ], reason: "Recover from shared base drift.")

    expect(response.dig(:result, :isError)).to be true
    expect(PendingActionGroup.count).to eq(0)
  end

  it "rejects cancelling an already closed Job and names the next action" do
    job = Factories.job_record(repository: repository, state: "closed")

    response = call_tool("cancel_job", job_id: job.id, reason: "No longer needed.")

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("already closed", "Reopen")
    expect(chat_session.pending_actions).to be_empty
  end

  it "creates a pending close_job_successfully confirmation without executing it" do
    job = Factories.job_record(repository: repository, state: "approved", pr_number: 17)

    response = call_tool(
      "close_job_successfully",
      job_id: job.id,
      closure_reason: "not_needed",
      comment: "No unique patches remain against the stack parent."
    )
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

    expect(pending_action).to be_pending
    expect(pending_action).to have_attributes(action: "close_job_successfully", requested_by: "agent")
    expect(pending_action.payload).to eq(
      "job_id" => job.id,
      "closure_reason" => "not_needed",
      "comment" => "No unique patches remain against the stack parent."
    )
    expect(job.reload).to be_approved
  end

  it "rejects close_job_successfully with a non-success closure reason" do
    job = Factories.job_record(repository: repository, state: "approved")

    response = call_tool("close_job_successfully", job_id: job.id, closure_reason: "cancelled")

    expect(response.dig(:result, :isError) || response.key?(:error)).to be_truthy
    expect(chat_session.pending_actions).to be_empty
  end

  it "creates a grouped pending action for cancel_job job_ids" do
    job_one = Factories.job_with_run(repository: repository)
    job_two = Factories.job_with_run(repository: repository, issue_number: 43)

    response = call_tool("cancel_job", job_ids: [ job_one.id, job_two.id ], reason: "No longer needed.")
    body = payload(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

    expect(body).to include(state: "pending", member_count: 2, message: "Cancel 2 Jobs?")
    expect(group.chat_pending_actions.map { |a| a.payload["job_id"] }).to contain_exactly(job_one.id, job_two.id)
    expect(group.chat_pending_actions.pluck(:action).uniq).to eq([ "cancel_job" ])
    expect(job_one.reload).to be_open
    expect(job_two.reload).to be_open
  end

  it "creates a grouped pending action for close_job_successfully job_ids sharing one closure_reason" do
    job_one = Factories.job_record(repository: repository, state: "approved", pr_number: 17)
    job_two = Factories.job_record(repository: repository, issue_number: 43, state: "approved", pr_number: 18)

    response = call_tool(
      "close_job_successfully",
      job_ids: [ job_one.id, job_two.id ],
      closure_reason: "not_needed"
    )
    body = payload(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

    expect(body).to include(state: "pending", member_count: 2, message: "Close 2 Jobs as not_needed?")
    payloads = group.chat_pending_actions.map(&:payload)
    expect(payloads).to all(include("closure_reason" => "not_needed"))
    expect(payloads.map { |p| p["job_id"] }).to contain_exactly(job_one.id, job_two.id)
    expect(job_one.reload).to be_approved
    expect(job_two.reload).to be_approved
  end

  it "rejects close_job_successfully job_ids up front when any target job cannot be closed" do
    closable_job = Factories.job_record(repository: repository, state: "approved")
    already_closed_job = Factories.job_record(repository: repository, issue_number: 43, state: "closed")

    response = call_tool(
      "close_job_successfully",
      job_ids: [ closable_job.id, already_closed_job.id ],
      closure_reason: "not_needed"
    )

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("is already closed")
    expect(PendingActionGroup.count).to eq(0)
    expect(chat_session.pending_actions).to be_empty
  end

  it "does not accept a single closure_reason field as a way to vary reasons across job_ids -- callers must issue separate calls for different reasons" do
    job_one = Factories.job_record(repository: repository, state: "approved", pr_number: 17)
    job_two = Factories.job_record(repository: repository, issue_number: 43, state: "approved", pr_number: 18)

    response = call_tool(
      "close_job_successfully",
      job_ids: [ job_one.id, job_two.id ],
      closure_reason: "pr_merged"
    )
    body = payload(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

    expect(group.chat_pending_actions.map { |a| a.payload["closure_reason"] }.uniq).to eq([ "pr_merged" ])
  end

  it "anchors a pending action to the current assistant message" do
    job = Factories.job_with_run(repository: repository)
    message = chat_session.messages.create!(role: "assistant", content: { "text" => "I can cancel that." })

    allow(AppEvents).to receive(:broadcast).and_call_original

    Mcp::Tools::CancelJobTool.call(
      job_id: job.id,
      reason: "No longer needed.",
      server_context: { chat_session: chat_session, current_message: message }
    )

    expect(AppEvents).to have_received(:broadcast).with(hash_including(
      user: chat_session.user, payload: hash_including(action: "pending_action_updated", chat_message_id: message.id)
    )).at_least(:once)
    expect(message.reload.pending_action).to eq(chat_session.pending_actions.last)
  end

  it "approves an implemented job" do
    job = Factories.job_record(repository: repository, state: "implemented")

    response = call_tool("approve_job", job_id: job.id)

    expect(payload(response)).to include(job_id: job.id, previous_state: "implemented", new_state: "approved")
    expect(job.reload).to be_approved
    expect(job.approved_via).to eq("operator")
    expect(job.approved_by_user).to eq(user)
  end

  it "approves an implemented job while implementation work is active" do
    job = Factories.job_record(repository: repository, state: "implemented")
    implementation = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    attach_work_unit(implementation, kind: "initial", state: "running")

    response = call_tool("approve_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(job.reload).to be_approved
  end

  it "approves an implemented job whose visual_diff workflow is blocked with a blocked WorkUnit" do
    job = Factories.job_record(repository: repository, state: "implemented")
    visual_diff = Workflow.create!(job: job, trigger_kind: "visual_diff", state: "blocked")
    attach_work_unit(visual_diff, kind: "visual_diff", state: "blocked", blocked_reason: "agent_cannot_proceed")

    response = call_tool("approve_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(job.reload).to be_approved
  end

  it "approves an implemented job whose visual_diff workflow is blocked with a blocked WorkUnit" do
    job = Factories.job_record(repository: repository, state: "implemented")
    visual_diff = Workflow.create!(job: job, trigger_kind: "visual_diff", state: "blocked")
    attach_work_unit(visual_diff, kind: "visual_diff", state: "blocked", blocked_reason: "agent_cannot_proceed")

    response = call_tool("approve_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(job.reload).to be_approved
  end

  it "rejects approving a job that is not implemented" do
    job = Factories.job_record(repository: repository, state: "queued")

    response = call_tool("approve_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("job must be in implemented state")
    expect(job.reload).to be_queued
  end

  it "approves an implemented job while runtime work is active" do
    job = Factories.job_record(repository: repository, state: "implemented")
    retry_workflow = Workflow.create!(job: job, trigger_kind: "retry", state: "queued")
    attach_work_unit(retry_workflow, kind: "retry", state: "queued")

    response = call_tool("approve_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(job.reload).to be_approved
  end

  it "creates a grouped pending action for approve_job job_ids instead of approving immediately" do
    job_one = Factories.job_record(repository: repository, state: "implemented")
    job_two = Factories.job_record(repository: repository, issue_number: 43, state: "implemented")

    response = call_tool("approve_job", job_ids: [ job_one.id, job_two.id ])
    body = payload(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

    expect(body).to include(state: "pending", member_count: 2, message: "Approve 2 Jobs?")
    expect(group.chat_pending_actions.pluck(:action).uniq).to eq([ "approve_job" ])
    expect(job_one.reload).to be_implemented
    expect(job_two.reload).to be_implemented

    result = group.confirm_all!(user: user)

    expect(result).to be_all_succeeded
    expect(job_one.reload).to be_approved
    expect(job_two.reload).to be_approved
  end

  it "rejects approve_job job_ids up front when any target job is not implemented" do
    implemented_job = Factories.job_record(repository: repository, state: "implemented")
    queued_job = Factories.job_record(repository: repository, issue_number: 43, state: "queued")

    response = call_tool("approve_job", job_ids: [ implemented_job.id, queued_job.id ])

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("job must be in implemented state")
    expect(PendingActionGroup.count).to eq(0)
    expect(implemented_job.reload).to be_implemented
  end

  it "creates grouped approval actions when a target job has runtime work" do
    ready_job = Factories.job_record(repository: repository, state: "implemented")
    blocked_job = Factories.job_record(repository: repository, issue_number: 43, state: "implemented")
    retry_workflow = Workflow.create!(job: blocked_job, trigger_kind: "retry", state: "queued")
    attach_work_unit(retry_workflow, kind: "retry", state: "queued")

    response = call_tool("approve_job", job_ids: [ ready_job.id, blocked_job.id ])

    expect(response.dig(:result, :isError)).to be_falsey
    expect(PendingActionGroup.count).to eq(1)
    expect(ready_job.reload).to be_implemented
    expect(blocked_job.reload).to be_implemented
  end

  it "unapproves an approved job" do
    job = Factories.job_record(repository: repository, state: "implemented")
    job.approve!(via: "operator", by_user: user)

    response = call_tool("unapprove_job", job_id: job.id)

    expect(payload(response)).to include(job_id: job.id, previous_state: "approved", new_state: "implemented")
    expect(job.reload).to be_implemented
    expect(job.approved_at).to be_nil
  end

  it "creates a grouped pending action for unapprove_job job_ids instead of unapproving immediately" do
    job_one = Factories.job_record(repository: repository, state: "implemented")
    job_one.approve!(via: "operator", by_user: user)
    job_two = Factories.job_record(repository: repository, issue_number: 43, state: "implemented")
    job_two.approve!(via: "operator", by_user: user)

    response = call_tool("unapprove_job", job_ids: [ job_one.id, job_two.id ])
    body = payload(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

    expect(body).to include(state: "pending", member_count: 2, message: "Unapprove 2 Jobs?")
    expect(group.chat_pending_actions.pluck(:action).uniq).to eq([ "unapprove_job" ])
    expect(job_one.reload).to be_approved
    expect(job_two.reload).to be_approved

    result = group.confirm_all!(user: user)

    expect(result).to be_all_succeeded
    expect(job_one.reload).to be_implemented
    expect(job_two.reload).to be_implemented
  end

  def stub_review_dismissal(pr_number:, review_id:)
    user.update!(github_token: "ghp_reviewer")
    stub_request(:put, "https://api.github.com/repos/#{repository.slug}/pulls/#{pr_number}/reviews/#{review_id}/dismissals")
      .with(headers: { "Authorization" => "token ghp_reviewer" }, body: hash_including("message" => /\S/))
  end

  it "dismisses a propagated GitHub review with the review id captured before unapproving" do
    repository.update!(approval_propagates_to_github: true)
    author = Factories.user(github_token: "ghp_author")
    job = Factories.job_record(repository:, user: author, owner_user: user, state: "implemented", pr_number: 17)
    job.approve!(
      via: "operator",
      by_user: user,
      evidence: { "github_review_id" => 999 }
    )

    dismissal = stub_review_dismissal(pr_number: 17, review_id: 999)
      .to_return_json(body: { id: 999, state: "DISMISSED" })

    response = call_tool("unapprove_job", job_id: job.id)

    expect(dismissal).to have_been_requested
    expect(payload(response)).to include(job_id: job.id, previous_state: "approved", new_state: "implemented")
    expect(job.reload.approval_evidence).to eq({})
  end

  it "keeps chat-unapproved GitHub-backed jobs from being restored by the next merge-state poll" do
    repository.update!(auto_merge_enabled: true, approval_propagates_to_github: true)
    job = Factories.job_record(
      user: user,
      repository: repository,
      state: "implemented",
      pr_number: 17,
      branch_name: "syrus/direct-99"
    )
    job.approve!(
      via: "operator",
      by_user: user,
      evidence: { "github_review_id" => 999 }
    )
    job.workflows.update_all(state: "succeeded")

    api = "https://api.github.com/repos/#{repository.slug}"
    stub_request(:get, "#{api}/pulls/17").to_return_json(body: {
      merged: false, state: "open", mergeable: true, mergeable_state: "clean", labels: [],
      head: { repo: { full_name: repository.slug }, sha: "head-sha" },
      base: { repo: { full_name: repository.slug }, ref: "main", sha: "base-sha" }
    })
    review = { id: 999, state: "APPROVED" }
    dismissal = stub_review_dismissal(pr_number: 17, review_id: review.fetch(:id)).to_return do
      review[:state] = "DISMISSED"
      { body: review.to_json, headers: { "Content-Type" => "application/json" } }
    end
    stub_request(:get, "#{api}/pulls/17/reviews").with(query: hash_including({})).to_return do
      { body: [ review ].to_json, headers: { "Content-Type" => "application/json" } }
    end
    stub_request(:get, "#{api}/issues/17/comments").with(query: hash_including({})).to_return_json(body: [])
    stub_request(:get, "#{api}/pulls/17/commits").with(query: hash_including({})).to_return_json(body: [])
    divergence = stub_repository_divergence_provider(behind: 0)
    RepositoryContent.provider_classes_override = [ FakeRepositoryContentProvider, divergence ]

    call_tool("unapprove_job", job_id: job.id)
    expect(dismissal).to have_been_requested
    PollMergeStateJob.perform_now(job.id)

    expect(job.reload).to be_implemented
    expect(job.approved_at).to be_nil
  end

  it "rejects unapproving a job that is not approved" do
    job = Factories.job_record(repository: repository, state: "implemented")

    response = call_tool("unapprove_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("job must be in approved state")
    expect(job.reload).to be_implemented
  end

  it "sets a job priority" do
    job = Factories.job_record(repository: repository, state: "queued", priority: "medium")

    response = call_tool("set_job_priority", job_id: job.id, priority: "high")

    expect(payload(response)).to include(job_id: job.id, previous_priority: "medium", new_priority: "high")
    expect(job.reload.priority).to eq("high")
  end

  it "sets a job priority to urgent" do
    job = Factories.job_record(repository: repository, state: "queued", priority: "medium")

    response = call_tool("set_job_priority", job_id: job.id, priority: "urgent")

    expect(payload(response)).to include(job_id: job.id, previous_priority: "medium", new_priority: "urgent")
    expect(job.reload.priority).to eq("urgent")
  end

  it "rejects invalid job priorities" do
    job = Factories.job_record(repository: repository, state: "queued", priority: "medium")

    response = call_tool("set_job_priority", job_id: job.id, priority: "critical")

    expect(response.dig(:result, :isError)).to be(true)
    expect(job.reload.priority).to eq("medium")
  end

  it "assigns a job to an active epic" do
    job = Factories.job_record(repository: repository, state: "queued")
    epic = Factories.epic(user: user, repository: repository, title: "Migration train")

    response = call_tool("assign_job_to_epic", job_id: job.id, epic_id: epic.id)

    expect(payload(response)).to include(job_id: job.id, epic_id: epic.id, epic_title: "Migration train")
    expect(job.reload.epic).to eq(epic)
  end

  it "rejects assigning a job to an archived epic" do
    job = Factories.job_record(repository: repository, state: "queued")
    epic = Factories.epic(user: user, repository: repository, state: "archived")

    response = call_tool("assign_job_to_epic", job_id: job.id, epic_id: epic.id)

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("epic must not be archived")
    expect(job.reload.epic_id).to be_nil
  end

  it "rejects assigning an investigation Job to an Epic" do
    job = Factories.job_record(repository: repository, kind: "direct", issue_number: nil, investigation: true)
    epic = Factories.epic(user: user, repository: repository)

    response = call_tool("assign_job_to_epic", job_id: job.id, epic_id: epic.id)

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include(Job::INVESTIGATION_EPIC_ERROR)
    expect(job.reload.epic_id).to be_nil
  end

  it "removes a job from its epic" do
    epic = Factories.epic(user: user, repository: repository, title: "Old epic")
    job = Factories.job_record(repository: repository, state: "queued", epic: epic)

    response = call_tool("remove_job_from_epic", job_id: job.id)

    expect(payload(response)).to include(job_id: job.id, removed_from_epic_id: epic.id, removed_from_epic_title: "Old epic")
    expect(job.reload.epic_id).to be_nil
  end

  it "rejects removing a job that is not assigned to an epic" do
    job = Factories.job_record(repository: repository, state: "queued")

    response = call_tool("remove_job_from_epic", job_id: job.id)

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("job must currently belong to an epic")
  end

  it "updates a job title only" do
    job = Factories.job_record(repository: repository, issue_title: "Old title", issue_body: "Old description")

    response = call_tool("update_job", job_id: job.id, title: "New title")

    expect(payload(response)).to include(job_id: job.id, title: "New title", description: "Old description", state: "queued")
    expect(job.reload).to have_attributes(issue_title: "New title", issue_body: "Old description")
  end

  it "updates a job description only" do
    job = Factories.job_record(repository: repository, issue_title: "Old title", issue_body: "Old description")

    response = call_tool("update_job", job_id: job.id, description: "New description")

    expect(payload(response)).to include(job_id: job.id, title: "Old title", description: "New description", state: "queued")
    expect(job.reload).to have_attributes(issue_title: "Old title", issue_body: "New description")
  end

  it "updates a job title and description" do
    job = Factories.job_record(repository: repository, issue_title: "Old title", issue_body: "Old description")

    response = call_tool("update_job", job_id: job.id, title: "New title", description: "New description")

    expect(payload(response)).to include(job_id: job.id, title: "New title", description: "New description", state: "queued")
    expect(job.reload).to have_attributes(issue_title: "New title", issue_body: "New description")
  end

  it "rejects updating a job without a title or description" do
    job = Factories.job_record(repository: repository, issue_title: "Old title", issue_body: "Old description")

    response = call_tool("update_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("title or description is required")
    expect(job.reload).to have_attributes(issue_title: "Old title", issue_body: "Old description")
  end

  it "rejects updating a running job without partially changing its definition" do
    job = Factories.job_record(
      repository: repository,
      state: "running",
      issue_title: "Old title",
      issue_body: "Old description"
    )

    response = call_tool("update_job", job_id: job.id, title: "New title", description: "New description")

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include(
      "immutable once execution starts",
      "lifecycle state is running",
      "Submit feedback or create a new Job instead"
    )
    expect(job.reload).to have_attributes(issue_title: "Old title", issue_body: "Old description")
  end

  it "updates jobs outside the pinned repository when they belong to the user" do
    other_job = Factories.job_record(repository: Factories.repository(user: user), issue_title: "Old title")

    response = call_tool("update_job", job_id: other_job.id, title: "New title")

    expect(response.dig(:result, :isError)).to be_falsey
    expect(payload(response)).to include(job_id: other_job.id, title: "New title")
    expect(other_job.reload.issue_title).to eq("New title")
  end

  it "updates jobs without a repository pinned to the chat session" do
    chat_session.update!(repository: nil)
    job = Factories.job_record(repository: repository, issue_title: "Old title")

    response = call_tool("update_job", job_id: job.id, title: "New title")

    expect(response.dig(:result, :isError)).to be_falsey
    expect(payload(response)).to include(job_id: job.id, title: "New title")
    expect(job.reload.issue_title).to eq("New title")
  end

  it "rejects updating jobs owned by another user" do
    other_job = Factories.job_with_run(repository: Factories.repository)

    response = call_tool("update_job", job_id: other_job.id, title: "New title")

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("job not found")
  end

  it "requires guidance for retry_from_source after cleanup and never substitutes a missing source id" do
    job = make_retryable_job(state: "failed")
    classify_retryable_timeout(job)
    workflow = job.latest_workflow
    workflow.update!(cleaned_up_at: Time.current, failure_reason: GraderLoopProgress::NO_PROGRESS_REASON)
    WorkflowSourceSnapshots.record!(workflow:, creator_step: workflow.steps.first, source_ref: "refs/syrus/snapshot",
      source_sha: "a" * 40, tree_sha: "b" * 40)
    allow_any_instance_of(WorkflowWorkspaceRecovery).to receive(:remote_sha).and_return("a" * 40)
    args = { job_id: job.id, mode: "retry_from_source" }
    expect(payload(call_tool("retry_job", **args))).to include(status: "guidance_required")
    expect(call_tool("retry_job", **args, source_workflow_id: -1, context: "Fix the race").dig(:result, :isError)).to be(true)
    expect(chat_session.pending_actions).to be_empty
    response = call_tool("retry_job", **args, context: "Fix the race")
    pending = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    expect(PendingActions::RetryJob.new(pending).execute).to eq(workflow)
    expect(workflow.reload.artifact("replay_context")).to include("Fix the race")
  end

  it "treats a credential check as moot if the source changes during confirmation" do
    job = make_retryable_job(state: "failed")
    step = job.latest_workflow.steps.first
    step.update!(state: "failed", details: { "failure_code" => "provider_auth_expired" })
    provider = AgentProviders.for(step.latest_run.agent_provider)
    allow(provider).to receive(:configured_for_user?).and_return(true)
    allow(provider).to receive(:configured_for_account?).and_return(true)
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: false })
    args = { job_id: job.id, mode: "agent_retry" }
    choices = payload(call_tool("retry_job", **args))[:choices]
    choice = choices.find { |option| option[:operation] == "recheck_external" }
    response = call_tool("retry_job", **args, choice: choice.fetch(:choice))
    pending = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    allow_any_instance_of(RetryJobs::Modes::AgentRetry).to receive(:enqueue_probe).and_wrap_original do |original, **args|
      step.runs.create!(job:, trigger_kind: "initial", state: "failed")
      original.call(**args)
    end

    expect { PendingActions::RetryJob.new(pending).execute }.to raise_error(PendingActions::PreconditionMoot)
  end

  it "lists agent choices before confirmation and binds the selected turn limit" do
    job = make_retryable_job(state: "failed")
    step = job.latest_workflow.steps.first
    step.update!(state: "failed", details: { "failure_code" => "agent_max_turns" })
    step.latest_run.update!(agent_turns: 30)
    provider = AgentProviders.for(step.latest_run.agent_provider)
    allow(provider).to receive(:configured_for_user?).and_return(true)
    allow(provider).to receive(:configured_for_account?).and_return(true)
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: false })
    args = { job_id: job.id, mode: "agent_retry" }
    choices = payload(call_tool("retry_job", **args))[:choices]
    expect(chat_session.pending_actions).to be_empty
    choice = choices.find { |option| option[:operation] == "increase_budget" }
    expect(choice[:max_turns]).to eq(60)
    response = call_tool("retry_job", **args, choice: choice[:choice])
    pending = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    expect(pending).to be_pending
    PendingActions::RetryJob.new(pending).execute
    expect(step.reload.latest_run.artifacts.dig("operator_retry", "max_turns")).to eq(60)
  end

  it "confirms a snapshot grader rerun after cleanup" do
    job = make_retryable_job(state: "failed")
    workflow = job.latest_workflow
    workflow.update!(cleaned_up_at: Time.current)
    allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
    allow(WorkflowSourceSnapshots::RerunPublisher).to receive(:ensure!)
    step = workflow.steps.first
    snapshot = WorkflowSourceSnapshots.record!(workflow:, creator_step: step, source_ref: "refs/syrus/snapshot",
      source_sha: "a" * 40, tree_sha: "b" * 40)
    step.update!(kind: "grader", state: "failed", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "source_snapshot_id" => snapshot.id, "timed_out" => true })
    workflow.steps.create!(kind: "grader_collect", position: 2, state: "failed")
    response = call_tool("retry_job", job_id: job.id, mode: "rerun_graders")
    expect(response.dig(:result, :isError)).not_to be(true), response.dig(:result, :content, 0, :text)
    pending = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    expect(PendingActions::RetryJob.new(pending).execute).to eq(workflow)
    expect(job.recovery_interventions.last.recovery_mode).to eq("rerun_graders")
  end

  it "offers retry_from_source only while the failed attempt has a verified source" do
    job = make_retryable_job(state: "failed")
    classify_retryable_timeout(job)
    workflow = job.latest_workflow
    workflow.update!(cleaned_up_at: Time.current)
    allow_any_instance_of(WorkflowWorkspaceRecovery).to receive(:remote_sha).and_return("a" * 40)
    expect(call_tool("retry_job", job_id: job.id, mode: "retry_from_source").dig(:result, :isError)).to be(true)
    expect(chat_session.pending_actions).to be_empty

    WorkflowSourceSnapshots.record!(workflow:, creator_step: workflow.steps.first, source_ref: "refs/syrus/snapshot",
      source_sha: "a" * 40, tree_sha: "b" * 40)
    response = call_tool("retry_job", job_id: job.id, mode: "retry_from_source")
    expect(response.dig(:result, :isError)).not_to be(true), response.dig(:result, :content, 0, :text)
    pending = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    expect(PendingActions::RetryJob.new(pending).execute).to eq(workflow)
    expect(job.recovery_interventions.last.recovery_mode).to eq("retry_from_source")
  end

  it "creates a pending retry_job confirmation without executing it" do
    job = make_retryable_job
    classify_retryable_timeout(job)

    response = call_tool("retry_job", job_id: job.id)
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

    expect(pending_action).to be_pending
    expect(pending_action.action).to eq("retry_job")
    expect(job.workflows.where(trigger_kind: "retry")).to be_empty
  end

  it "carries operator guidance through a failed_step retry confirmation into the workflow" do
    job = make_retryable_job(state: "failed")
    workflow = job.workflows.find_by!(trigger_kind: "initial")
    workflow.steps.find_by!(kind: "implement").update_columns(state: "failed", started_at: 5.minutes.ago, finished_at: 1.minute.ago)

    response = call_tool("retry_job", job_id: job.id, mode: "failed_step", context: "Add the two legacy host surface entries.")
    expect(response.dig(:result, :isError)).not_to be(true), response.dig(:result, :content, 0, :text)
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    expect(pending_action.payload).to include("context" => "Add the two legacy host surface entries.")

    allow(RetryFailedStepEnqueuer).to receive(:call)
      .and_return(RetryFailedStepEnqueuer::Result.new(run: :started, workflow: workflow, step: nil, error: nil))
    PendingActions::RetryJob.new(pending_action).execute

    expect(workflow.reload.artifact("replay_context")).to include("Add the two legacy host surface entries.")
    expect(job.recovery_interventions.last).to have_attributes(
      actor_type: "operator", actor_id: user.id, origin: "mcp_retry_job",
      guidance: "Add the two legacy host surface entries."
    )
  end

  it "rejects a non-resumable failed_step retry before creating a confirmation" do
    job = make_retryable_job(state: "failed")
    workflow = job.workflows.find_by!(trigger_kind: "initial")
    step = workflow.steps.create!(kind: "pr_open", state: "failed", position: 1)
    run = step.runs.create!(job:, trigger_kind: "initial", state: "failed",
      started_at: 5.minutes.ago, finished_at: 1.minute.ago)
    run.create_run_failure_classification!(classification: "git_state_corrupt", retryable: true,
      confidence: 1.0, classified_at: Time.current)
    states = [ job.state, workflow.state, step.state, run.state ]

    response = call_tool("retry_job", job_id: job.id, mode: "failed_step")

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include(job.slug, "cannot be resumed in place", "mode: implementation")
    expect(chat_session.pending_actions.where(action: "retry_job")).to be_empty
    expect(PendingActionGroup.count).to eq(0)
    expect([ job.reload.state, workflow.reload.state, step.reload.state, run.reload.state ]).to eq(states)
  end

  it "rejects a failed_step retry group atomically when one Job is non-resumable" do
    resumable_job = make_retryable_job(state: "failed")
    classify_retryable_timeout(resumable_job)
    blocked_job = make_retryable_job(state: "failed", issue_number: 44)
    blocked_workflow = blocked_job.workflows.find_by!(trigger_kind: "initial")
    blocked_step = blocked_workflow.steps.create!(kind: "pr_open", state: "failed", position: 1)
    blocked_run = blocked_step.runs.create!(job: blocked_job, trigger_kind: "initial", state: "failed")
    blocked_run.create_run_failure_classification!(classification: "git_state_corrupt", retryable: true,
      confidence: 1.0, classified_at: Time.current)

    response = call_tool("retry_job", job_ids: [ resumable_job.id, blocked_job.id ], mode: "failed_step")

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include(blocked_job.slug, "cannot be resumed in place")
    expect(chat_session.pending_actions.where(action: "retry_job")).to be_empty
    expect(PendingActionGroup.count).to eq(0)
  end

  it "revalidates resumability when confirmation-time evidence changes" do
    job = make_retryable_job(state: "failed")
    classify_retryable_timeout(job)
    workflow = job.workflows.find_by!(trigger_kind: "initial")
    step = workflow.steps.find_by!(kind: "implement")
    response = call_tool("retry_job", job_id: job.id, mode: "failed_step")
    pending = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    step.update!(details: step.details.merge("remediation" => "restart_workflow"))
    states = [ job.state, workflow.state, step.state, step.latest_run.state ]

    expect { pending.confirm!(user: user) }
      .to raise_error(PendingActions::PreconditionMoot)

    expect(pending.reload).to have_attributes(
      state: "cancelled",
      execution_status: "moot",
      execution_error_code: "remediation_requires_new_attempt"
    )
    expect(pending.execution_step).to include("Cancelled:")

    expect([ job.reload.state, workflow.reload.state, step.reload.state, step.latest_run.reload.state ]).to eq(states)
    expect(job.workflows.where(trigger_kind: "retry")).to be_empty
  end

  it "classifies a source-mode preflight lapse as moot after availability revalidation passes" do
    job = make_retryable_job(state: "failed")
    classify_retryable_timeout(job)
    response = call_tool("retry_job", job_id: job.id, mode: "failed_step")
    pending = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    job.update_columns(landing_failure_reason: "Landing failed after the card was proposed.")

    expect { pending.confirm!(user: user) }
      .to raise_error(PendingActions::PreconditionMoot)
    expect(pending.reload).to have_attributes(
      state: "cancelled", execution_status: "moot", execution_error_code: "retry_unavailable"
    )
  end

  it "classifies an implementation-mode preflight lapse as moot" do
    job = make_retryable_job(state: "failed")
    response = call_tool("retry_job", job_id: job.id, mode: "implementation")
    pending = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.work_unit.work_unit_locks.find_or_create_by!(lock_key: "job:#{job.id}")

    expect { pending.confirm!(user: user) }
      .to raise_error(PendingActions::PreconditionMoot)
    expect(pending.reload).to have_attributes(
      state: "cancelled", execution_status: "moot", execution_error_code: "retry_unavailable"
    )
  end

  it "returns structured guidance_required for a measured failure without creating an action" do
    job = make_retryable_job(state: "failed")
    workflow = job.workflows.find_by!(trigger_kind: "initial")
    step = workflow.steps.find_by!(kind: "implement")
    step.update!(state: "failed")
    step.latest_run.create_run_failure_classification!(classification: "test_failure", retryable: true,
      confidence: 0.9, classified_at: Time.current)
    workflow.set_artifact!(GraderLoopProgress::STOP_ARTIFACT_KEY, {
      "reason" => GraderLoopProgress::NO_PROGRESS_REASON, "explanation" => "failing set unchanged",
      "previous_iteration" => 1, "current_iteration" => 2, "failing_set" => [ "frontend renders recovery" ]
    })

    response = call_tool("retry_job", job_id: job.id)
    body = payload(response)

    expect(body).to include(status: "guidance_required", pending_action_created: false,
      persistent_failures: [ "frontend renders recovery" ])
    expect(body[:suggested_guidance]).to be_present
    expect(chat_session.pending_actions.where(action: "retry_job")).to be_empty
  end

  it "requires an operator decision instead of treating closure as an automatic retry mode" do
    job = make_retryable_job(state: "failed")
    job.latest_workflow.steps.find_by!(kind: "implement").update!(state: "failed", details: { "failure_code" => "no_changes_produced" })
    expect(RecoveryDecision.for(job:).mode).to eq("closure")

    response = call_tool("retry_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("Recovery requires an operator decision")
    expect(chat_session.pending_actions.where(action: "retry_job")).to be_empty
  end

  it "requires an operator decision for a failure without a stored classification" do
    job = make_retryable_job(state: "failed")
    job.workflows.find_by!(trigger_kind: "initial").steps.find_by!(kind: "implement").update!(state: "failed")

    response = call_tool("retry_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("Recovery requires an operator decision")
    expect(chat_session.pending_actions.where(action: "retry_job")).to be_empty
  end

  it "returns an operator-needed error before looking up an unsupported auto retry mode" do
    job = make_retryable_job(state: "failed")
    workflow = job.workflows.find_by!(trigger_kind: "initial")
    step = workflow.steps.find_by!(kind: "implement")
    step.update!(state: "failed")
    step.latest_run.create_run_failure_classification!(classification: "agent_interrupted", retryable: false,
      confidence: 0.9, classified_at: Time.current)

    response = call_tool("retry_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("Recovery requires an operator decision")
    expect(chat_session.pending_actions.where(action: "retry_job")).to be_empty
  end

  it "returns a recovery decision when an explicit restart has no source workflow" do
    job = make_retryable_job(state: "failed")

    response = call_tool("retry_job", job_id: job.id, mode: "implementation", source_workflow_id: 999_999,
      reason: "Restart from the current base.")
    body = payload(response)

    expect(response.dig(:result, :isError)).not_to be(true)
    expect(body[:recovery]).to include(kind: "undeclared", recommended_action: "operator_only")
  end

  it "bounds a no-progress decision when the selected source workflow is missing" do
    job = make_retryable_job(state: "failed")
    workflow = job.workflows.find_by!(trigger_kind: "initial")
    workflow.steps.find_by!(kind: "implement").update!(state: "failed")
    oversized = "x" * 5_000
    rounds = Array.new(50) do |iteration|
      { "loop_id" => oversized, "iteration" => iteration, "failing_set" => [ oversized ],
        "source_revision" => oversized, "repaired_revision" => oversized }
    end
    workflow.set_artifact!(GraderLoopProgress::STOP_ARTIFACT_KEY, {
      "reason" => GraderLoopProgress::NO_PROGRESS_REASON, "explanation" => oversized,
      "failing_set" => [ oversized ], "rounds" => rounds
    })

    body = payload(call_tool("retry_job", job_id: job.id, source_workflow_id: 999_999))

    expect(body).to include(status: "guidance_required", pending_action_created: false)
    expect(body.dig(:recoveries, 0, :evidence)).not_to have_key(:rounds)
    expect(body.dig(:recoveries, 0, :compared_repair_iterations).size).to eq(RecoveryContract::ROUND_LIMIT)
    expect(body.to_json.bytesize).to be < 40.kilobytes
  end

  it "creates the handler-declared fresh-session retry for a timeout" do
    job = make_retryable_job(state: "failed")
    workflow = job.workflows.find_by!(trigger_kind: "initial")
    step = workflow.steps.find_by!(kind: "implement")
    step.update!(state: "failed")
    step.latest_run.create_run_failure_classification!(classification: "timeout", retryable: true,
      confidence: 0.9, classified_at: Time.current)

    response = call_tool("retry_job", job_id: job.id)
    pending = chat_session.pending_actions.find(payload(response).fetch(:pending_action_id))

    expect(pending.payload).to include(
      "mode" => "failed_step", "recovery_kind" => "timeout",
      "recovery_action" => "retry_fresh_session", "source_failure_classification" => "timeout",
      "source_workflow_id" => workflow.id
    )
    expect(PendingActions::RetryJob.new(pending).tool_card_review).to include(
      recovery_kind: "timeout", recovery_mode: "failed_step",
      source_failure_classification: "timeout", requested_by: "agent", origin: "mcp_retry_job"
    )
  end

  it "rejects operator guidance for a retry mode that cannot carry it" do
    job = make_retryable_job

    response = call_tool("retry_job", job_id: job.id, context: "anything")

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("context is supported only for")
  end

  it "creates an authorized base-refresh confirmation for a published checkpoint" do
    job = make_retryable_job
    workflow = job.workflows.find_by!(trigger_kind: "initial")
    step = workflow.steps.find_by!(kind: "implement")
    run = step.runs.first
    ref = RunCheckpoint.remote_ref_for(run)
    stub_repository_content(repository, ref: job.effective_base_branch, files: {})
    revision = stub_repository_content(repository, ref:, files: {})
    run.update_columns(state: "succeeded", head_sha: revision.id, base_sha: "old-base")
    RunCheckpoint.create!(run: run, workflow: workflow, step: step, job: job, repository: repository, user: user,
      step_kind: "implement", commit_sha: revision.id, base_sha: "old-base",
      remote_ref: ref, status: "published", published_at: Time.current)

    response = call_tool("base_refresh_retry_job", job_id: job.id, source_workflow_id: workflow.id, reason: "Base repaired")
    expect(response.dig(:result, :isError)).to be(false), response.inspect
    pending = chat_session.pending_actions.find(payload(response)[:pending_action_id])

    expect(pending).to be_pending
    expect(pending).to have_attributes(action: "base_refresh_retry_job", requested_by: "agent")
    expect(pending.payload).to include("job_id" => job.id, "source_workflow_id" => workflow.id, "reason" => "Base repaired")
    expect(job.workflows.where(trigger_kind: "base_refresh_retry")).to be_empty
  end

  it "rejects base refresh when the selected failed workflow has no checkpoint" do
    job = make_retryable_job
    workflow = job.workflows.find_by!(trigger_kind: "initial")

    response = call_tool("base_refresh_retry_job", job_id: job.id, source_workflow_id: workflow.id, reason: "Base repaired")

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("No published mutation checkpoint")
  end

  it "rejects retry_job up front for a job whose most recent problem was a landing failure" do
    job = make_retryable_job(landing_failure_reason: "merge conflict")

    response = call_tool("retry_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include(
      "Landing failed - reapprove the Job or retry the failed landing workflow instead of retrying implementation."
    )
    expect(chat_session.pending_actions.where(action: "retry_job")).to be_empty
  end

  it "creates a grouped pending action for retry_job job_ids" do
    job_one = make_retryable_job
    job_two = make_retryable_job(issue_number: 43)
    classify_retryable_timeout(job_one)
    classify_retryable_timeout(job_two)

    response = call_tool("retry_job", job_ids: [ job_one.id, job_two.id ])
    body = payload(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

    expect(body).to include(state: "pending", member_count: 2, message: "Retry 2 Jobs?")
    expect(group.chat_pending_actions.map { |a| a.payload["job_id"] }).to contain_exactly(job_one.id, job_two.id)
    expect(group.chat_pending_actions.pluck(:action).uniq).to eq([ "retry_job" ])
    expect(job_one.workflows.where(trigger_kind: "retry")).to be_empty
    expect(job_two.workflows.where(trigger_kind: "retry")).to be_empty
  end

  it "preflights and serializes an explicit implementation retry" do
    job = make_retryable_job

    response = call_tool("retry_job", job_id: job.id, mode: "implementation")
    body = payload(response)
    pending = chat_session.pending_actions.find(body.fetch(:pending_action_id))

    expect(body).to include(message: "Implementation Job retry requires operator confirmation.")
    expect(pending.payload).to include(
      "job_id" => job.id,
      "mode" => "implementation",
      "preflight" => include("base_ref" => job.effective_base_branch)
    )
  end

  it "confirms an explicit implementation escalation after a repeated post-implementation failure" do
    job = Factories.job_record(repository: repository, state: "failed")
    workflow = Workflow.create!(
      job: job, trigger_kind: "initial", state: "failed",
      started_at: 10.minutes.ago, finished_at: 1.minute.ago
    )
    step = workflow.steps.create!(kind: "summarize", position: 1, state: "failed")
    step.runs.create!(job: job, trigger_kind: "initial", state: "failed", finished_at: 5.minutes.ago)
    latest_run = step.runs.create!(job: job, trigger_kind: "initial", state: "failed", finished_at: 1.minute.ago)
    RunFailureClassification.create!(
      run: latest_run, classification: "application_error", classified_at: Time.current,
      retryable: false, confidence: 0.9, reason: "summarize could not read the implementation HEAD"
    )

    # The failed Summarize step cannot resume in place, so even the
    # conservative preflight accepts an implementation retry rather than
    # pointing at a step retry that would be refused.
    expect(RetryJobs::Modes::Implementation.new(job: job).preflight).to be_eligible

    response = call_tool("retry_job", job_id: job.id, mode: "implementation")
    pending = chat_session.pending_actions.find(payload(response).fetch(:pending_action_id))

    expect(pending.payload).to include(
      "mode" => "implementation",
      "source_workflow_id" => workflow.id,
      "preflight" => include(
        "requested_mode" => "implementation",
        "source_workflow_id" => workflow.id,
        "source_failure" => include(
          "step_id" => step.id,
          "step_kind" => "summarize",
          "run_id" => latest_run.id,
          "classification" => "application_error",
          "run_attempts" => 2
        )
      )
    )

    expect { expect(pending.confirm!).to be(true) }
      .to change { job.workflows.where(trigger_kind: "retry").count }.by(1)

    retry_workflow = job.workflows.where(trigger_kind: "retry").last
    expect(retry_workflow.artifacts).to include(
      "retry_requested_mode" => "implementation",
      "retry_source_workflow_id" => workflow.id,
      "retry_source_failure" => include(
        "step_kind" => "summarize",
        "classification" => "application_error",
        "run_attempts" => 2
      )
    )
  end

  it "keeps landing recovery failures ineligible for explicit implementation escalation" do
    job = make_retryable_job(landing_failure_reason: "merge conflict")

    response = call_tool("retry_job", job_id: job.id, mode: "implementation")

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("Landing failed")
    expect(chat_session.pending_actions.where(action: "retry_job")).to be_empty
  end

  it "requires an audit reason for refresh_base before creating a confirmation" do
    job = make_retryable_job

    response = call_tool("retry_job", job_id: job.id, mode: "refresh_base")

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("reason is required")
    expect(chat_session.pending_actions.where(action: "retry_job")).to be_empty
  end

  it "orders a bulk retry upstream-first and records each Job's preflight" do
    upstream = make_retryable_job
    dependent = make_retryable_job(issue_number: 43)
    dependent.dependencies.create!(depends_on_job: upstream, satisfaction_mode: "success", source: "manual")

    response = call_tool("retry_job", job_ids: [ dependent.id, upstream.id ], mode: "implementation")
    body = payload(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

    expect(group.chat_pending_actions.order(:id).map { |action| action.payload["job_id"] }).to eq([ upstream.id, dependent.id ])
    expect(body.fetch(:preflight).map { |entry| entry.fetch(:job_id) }).to eq([ upstream.id, dependent.id ])
  end

  it "rejects an unknown retry mode without creating a confirmation" do
    job = make_retryable_job

    response = call_tool("retry_job", job_id: job.id, mode: "surprise")

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("not one of")
    expect(chat_session.pending_actions.where(action: "retry_job")).to be_empty
  end

  it "rejects retry_job job_ids up front as a whole when any target job is ineligible" do
    eligible_job = make_retryable_job
    ineligible_job = make_retryable_job(issue_number: 43, landing_failure_reason: "merge conflict")

    response = call_tool("retry_job", job_ids: [ eligible_job.id, ineligible_job.id ])

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include(ineligible_job.slug)
    expect(response.dig(:result, :content, 0, :text)).to include(
      "Landing failed - reapprove the Job or retry the failed landing workflow instead of retrying implementation."
    )
    expect(PendingActionGroup.count).to eq(0)
    expect(chat_session.pending_actions.where(action: "retry_job")).to be_empty
  end

  it "requires admin access for force_fail_job" do
    job = Factories.job_record(repository: repository, state: "running")

    response = call_tool("force_fail_job", job_id: job.id, reason: "Testing non-admin denial.")

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("Admin access required")
    expect(chat_session.pending_actions.where(action: "force_fail_job")).to be_empty
    expect(job.reload).to be_running
  end

  it "does not let a non-admin confirm a crafted force_fail_job pending action" do
    job = Factories.job_record(repository: repository, state: "running")
    pending_action = chat_session.pending_actions.create!(
      action: "force_fail_job",
      payload: { "job_id" => job.id },
      reason: "Testing crafted action denial.",
      requested_by: "agent"
    )

    expect { pending_action.confirm!(user: user) }.to raise_error(ArgumentError)
    expect(job.reload).to be_running
  end

  it "creates a pending rebase_job confirmation without executing it" do
    job = Factories.job_with_run(repository: repository, pr_number: 12)

    response = call_tool("rebase_job", job_id: job.id, reason: "Bring the branch current.")
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

    expect(pending_action).to be_pending
    expect(pending_action.action).to eq("rebase_job")
    expect(job.workflows.where(trigger_kind: "rebase")).to be_empty
  end

  it "allows canceling jobs outside the chat repository when they belong to the chat user" do
    other_job = Factories.job_with_run(repository: Factories.repository(user: user))

    response = call_tool("cancel_job", job_id: other_job.id, reason: "No longer needed.")
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

    expect(response.dig(:result, :isError)).to be_falsey
    expect(pending_action).to have_attributes(action: "cancel_job", payload: { "job_id" => other_job.id, "reason" => "No longer needed." })
  end

  it "finds epics outside the pinned repository when they belong to the user" do
    other_repository = Factories.repository(user: user)
    job = Factories.job_record(repository: other_repository, state: "queued")
    other_epic = Factories.epic(user: user, repository: other_repository)

    response = call_tool("assign_job_to_epic", job_id: job.id, epic_id: other_epic.id)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(payload(response)).to include(job_id: job.id, epic_id: other_epic.id)
    expect(job.reload.epic_id).to eq(other_epic.id)
  end

  it "rejects epics owned by another user" do
    job = Factories.job_record(repository: repository, state: "queued")
    other_epic = Factories.epic

    response = call_tool("assign_job_to_epic", job_id: job.id, epic_id: other_epic.id)

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("epic not found")
    expect(job.reload.epic_id).to be_nil
  end

  context "admin bypass" do
    let_it_be(:admin) { Factories.user(admin: true) }
    let_it_be(:other_user) { Factories.user }
    let_it_be(:other_repository) { Factories.repository(user: other_user) }
    let_it_be(:admin_chat_session) { ChatSession.create!(user: admin) }

    before { grant_tool_access(Mcp::Tools::SetJobPriorityTool, grantee: admin) }

    def admin_server
      MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [
          Mcp::Tools::ApproveJobTool,
          Mcp::Tools::UnapproveJobTool,
          Mcp::Tools::SetJobPriorityTool,
          Mcp::Tools::CloseJobTool,
        Mcp::Tools::HoldJobRelaunchesTool,
        Mcp::Tools::RebuildMergeTrainTool,
        Mcp::Tools::EjectTrainMemberTool,
          Mcp::Tools::RetryJobTool,
          Mcp::Tools::ForceFailJobTool,
          Mcp::Tools::RebaseJobTool
        ],
        server_context: { chat_session: admin_chat_session }
      )
    end

    def admin_call(name, arguments = {})
      raw = admin_server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: arguments } }.to_json)
      JSON.parse(raw, symbolize_names: true)
    end

    it "allows an admin to approve another user's job" do
      job = Factories.job_record(repository: other_repository, state: "implemented")

      response = admin_call("approve_job", job_id: job.id)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(job.reload).to be_approved
    end

    it "allows an admin to unapprove another user's job" do
      job = Factories.job_record(repository: other_repository, state: "implemented")
      job.approve!(via: "operator", by_user: other_user)

      response = admin_call("unapprove_job", job_id: job.id)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(job.reload).to be_implemented
    end

    it "allows an admin to set priority on another user's job" do
      job = Factories.job_record(repository: other_repository, state: "queued", priority: "medium")

      response = admin_call("set_job_priority", job_id: job.id, priority: "high")

      expect(response.dig(:result, :isError)).to be_falsey
      expect(job.reload.priority).to eq("high")
    end

    it "allows an admin to request closure of another user's job" do
      job = Factories.job_record(repository: other_repository, state: "queued")

      response = admin_call("close_job", job_id: job.id, reason: "obsolete")

      expect(response.dig(:result, :isError)).to be_falsey
      pending_action = admin_chat_session.pending_actions.find(payload(response)[:pending_action_id])
      expect(pending_action).to have_attributes(
        action: "close_job",
        payload: include("job_id" => job.id, "closure_reason" => "obsolete")
      )
    end

    it "allows an admin to retry another user's job" do
      job = make_retryable_job(repository: other_repository, state: "failed")
      classify_retryable_timeout(job)

      response = admin_call("retry_job", job_id: job.id)

      expect(response.dig(:result, :isError)).to be_falsey
      pending_action = admin_chat_session.pending_actions.find(payload(response)[:pending_action_id])
      expect(pending_action).to have_attributes(
        action: "retry_job",
        payload: include("job_id" => job.id, "mode" => "failed_step", "recovery_action" => "retry_fresh_session")
      )
    end

    it "creates and confirms a force_fail_job action for another user's job" do
      job = Factories.job_record(repository: other_repository, state: "running")

      response = admin_call("force_fail_job", job_id: job.id, reason: "Operator determined it is stuck.")

      expect(response.dig(:result, :isError)).to be_falsey
      response_payload = payload(response)
      expect(response_payload).to include(job_id: job.id, previous_state: "running", new_state: "failed")
      pending_action = admin_chat_session.pending_actions.find(response_payload[:pending_action_id])
      expect(pending_action).to have_attributes(
        action: "force_fail_job",
        payload: { "job_id" => job.id, "previous_state" => "running" },
        reason: "Operator determined it is stuck."
      )
      expect(job.reload).to be_running

      expect {
        expect(pending_action.confirm!(user: admin)).to be(true)
      }.to change { AdminAction.where(action: "repair_force_fail_job").count }.by(1)

      expect(job.reload).to be_failed
      expect(pending_action.reload.result).to eq(job)
      expect(pending_action.before_snapshot.dig("jobs", 0, "state")).to eq("running")
      expect(pending_action.after_snapshot.dig("jobs", 0, "state")).to eq("failed")
      expect(AdminAction.where(action: "repair_force_fail_job").last.params).to include(
        "pending_action_id" => pending_action.id,
        "chat_session_id" => admin_chat_session.id,
        "repository_id" => nil,
        "action" => "force_fail_job",
        "reason" => "Operator determined it is stuck.",
        "requested_by" => "agent",
        "payload" => { "job_id" => job.id, "previous_state" => "running" },
        "result" => { "type" => "Job", "id" => job.id },
        "evidence" => {
          "before" => hash_including("job_ids" => [ job.id ], "sha256" => match(/\A[0-9a-f]{64}\z/)),
          "after" => hash_including("job_ids" => [ job.id ], "sha256" => match(/\A[0-9a-f]{64}\z/))
        }
      )
      expect(AdminAction.where(action: "repair_force_fail_job").last.params).not_to have_key("before_snapshot")
    end

    it "allows an admin to rebase another user's job" do
      job = Factories.job_record(repository: other_repository, state: "queued", pr_number: 5)

      response = admin_call("rebase_job", job_id: job.id, reason: "Refresh mergeability.")

      expect(response.dig(:result, :isError)).to be_falsey
      pending_action = admin_chat_session.pending_actions.find(payload(response)[:pending_action_id])
      expect(pending_action).to have_attributes(action: "rebase_job", payload: { "job_id" => job.id }, reason: "Refresh mergeability.")
    end
  end
end
