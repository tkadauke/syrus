require "rails_helper"

RSpec.describe ChatPendingAction, :ci_only do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def direct_job(**attrs)
    Job.create!({
      user: user,
      repository: repository,
      kind: "direct",
      issue_number: nil,
      issue_title: "Manual job",
      issue_body: "Do the thing."
    }.merge(attrs))
  end

  it "can reject a pending action without applying it" do
    job = Factories.job(repository: repository)
    action = chat_session.pending_actions.create!(
      action: "cancel_job",
      payload: { "job_id" => job.id }
    )

    expect(action.reject!).to be true
    expect(action.reload).to be_rejected
    expect(job.reload).to be_open
  end

  it "does not let another user reject a pending action" do
    action = chat_session.pending_actions.create!(
      action: "pause_landing_queue",
      payload: {}
    )

    expect { action.reject!(user: Factories.user) }.to raise_error(ActiveRecord::RecordNotFound)
    expect(action.reload).to be_pending
  end

  it "broadcasts a pending_action_updated event after creation" do
    expected_user = user
    expect(AppEvents).to receive(:broadcast) do |user:, type:, resource:, id:, changed:, payload:|
      expect(user).to eq(expected_user)
      expect(type).to eq("updated")
      expect(resource).to eq("chat")
      expect(id).to eq(chat_session.id)
      expect(changed).to eq([ "pending_action_updated" ])
      expect(payload).to include(
        action: "pending_action_updated",
        chat_message_id: nil,
        state: "pending"
      )
      expect(payload[:pending_action_id]).to be_a(Integer)
    end

    chat_session.pending_actions.create!(
      action: "pause_landing_queue",
      payload: {}
    )
  end

  it "broadcasts pending_action_updated events after terminal state changes" do
    allow(AppEvents).to receive(:broadcast)
    action = chat_session.pending_actions.create!(
      action: "pause_landing_queue",
      payload: {}
    )
    message = chat_session.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Confirm?" })

    expect(AppEvents).to receive(:broadcast).with(
      user: user,
      type: "updated",
      resource: "chat",
      id: chat_session.id,
      changed: [ "pending_action_updated" ],
      payload: hash_including(
        action: "pending_action_updated",
        pending_action_id: action.id,
        chat_message_id: message.id,
        state: "rejected"
      )
    )

    action.reject!
  end

  it "confirms approve_job while non-blocking rebase work is active" do
    job = Factories.job_record(user: user, repository: repository, state: "implemented")
    rebase = Workflow.create!(job: job, trigger_kind: "rebase", state: "running")
    attach_work_unit(rebase, kind: "rebase", state: "running")
    action = chat_session.pending_actions.create!(
      action: "approve_job",
      payload: { "job_id" => job.id },
      requested_by: "agent"
    )

    expect(action.confirm!).to be true
    expect(job.reload).to be_approved
  end

  it "confirms approve_job while runtime work is active" do
    job = Factories.job_record(user: user, repository: repository, state: "implemented")
    retry_workflow = Workflow.create!(job: job, trigger_kind: "retry", state: "queued")
    attach_work_unit(retry_workflow, kind: "retry", state: "queued")
    action = chat_session.pending_actions.create!(
      action: "approve_job",
      payload: { "job_id" => job.id },
      requested_by: "agent"
    )

    expect(action.confirm!).to be true
    expect(action.reload).to be_confirmed
    expect(job.reload).to be_approved
  end

  it "promotes a queued action to pending and broadcasts the chat update" do
    allow(AppEvents).to receive(:broadcast)
    job = direct_job(state: "running")
    action = chat_session.pending_actions.create!(
      action: "submit_chat_feedback",
      state: "queued",
      payload: { "job_id" => job.id, "feedback" => "Please tighten this." }
    )

    expect(AppEvents).to receive(:broadcast).with(
      user: user,
      type: "updated",
      resource: "chat",
      id: chat_session.id,
      changed: [ "pending_action_updated" ],
      payload: hash_including(
        action: "pending_action_updated",
        pending_action_id: action.id,
        chat_message_id: nil,
        state: "pending"
      )
    )

    expect(action.promote!).to be true
    expect(action.reload).to be_pending
  end

  it "cancels a queued action without requiring an operator user" do
    job = direct_job(state: "running")
    action = chat_session.pending_actions.create!(
      action: "submit_chat_feedback",
      state: "queued",
      payload: { "job_id" => job.id, "feedback" => "Please tighten this." }
    )

    expect(action.cancel!).to be true
    expect(action.reload).to be_cancelled
  end

  it "cancels a confirming repair as moot when its typed precondition lapses" do
    action = chat_session.pending_actions.create!(
      action: "reopen_job",
      payload: { "job_id" => direct_job(state: "closed", closure_reason: "cancelled").id }
    )
    action.update!(state: "confirming")

    expect(action.fail_confirmation!(PendingActions::PreconditionMoot.new("Job is no longer closed.", reason_code: :not_closed))).to be true

    expect(action.reload).to be_cancelled
    expect(action.execution_status).to eq("moot")
    expect(action.execution_step).to eq("Cancelled as moot: Job is no longer closed.")
    expect(action.execution_error_code).to eq("not_closed")
  end

  it "cancels a stale-work confirmation as moot when the selected work changes" do
    admin = Factories.user(admin: true)
    repository = Factories.repository(user: admin)
    session = ChatSession.create!(user: admin, repository: repository)
    workflow = Factories.job(user: admin, repository: repository).initial_run.step.workflow
    action = session.pending_actions.create!(
      action: "cancel_stale_work",
      payload: { "job_id" => workflow.job.id, "workflow_ids" => [ workflow.id ], "run_ids" => [], "reconcile" => false },
      reason: "Cancel stale work.",
      requested_by: "agent"
    )
    workflow.update!(state: "succeeded", finished_at: Time.current)

    expect { action.confirm! }.to raise_error(PendingActions::PreconditionMoot)
    expect(action.reload).to be_cancelled
    expect(action.execution_status).to eq("moot")
    expect(action.execution_error_code).to eq("stale_work_changed")
  end

  it "cancels every synchronous repair command as moot when shared availability lapses" do
    admin = Factories.user(admin: true)
    repository = Factories.repository(user: admin)
    session = ChatSession.create!(user: admin, repository: repository)
    job = Factories.job_record(user: admin, repository: repository, state: "closed", closure_reason: "cancelled", pr_number: 41)
    workflow_job = Factories.job_record(user: admin, repository: repository, state: "failed")
    workflow = Workflow.create!(job: workflow_job, trigger_kind: "initial", agent_provider: workflow_job.agent_provider, state: "failed", finished_at: 1.minute.ago)
    step = workflow.steps.create!(kind: "implement", position: 0, state: "failed", finished_at: 1.minute.ago)
    step.runs.create!(job: workflow_job, user: admin, trigger_kind: "initial", state: "failed", finished_at: 1.minute.ago)
    queued_job = Factories.job(user: admin, repository: repository)
    queued_run = queued_job.initial_run
    unavailable = Repairs::Availability::Entry.new(
      operation: "test", status: "disabled", reason_code: "precondition_changed", message: "The repair precondition changed."
    )
    allow(Repairs::Availability).to receive(:for).and_return(
      Repairs::Availability::OPERATIONS.index_with { unavailable }
    )
    allow(Repairs::Availability).to receive(:check).and_return(unavailable)

    action_attributes = [
      [ "admin_retry_step", { "workflow_id" => workflow.id, "step_slug" => "implement" }, "Retry the failed step." ],
      [ "admin_cleanup_workspace", { "workflow_id" => workflow.id }, "Clean the workspace." ],
      [ "reenqueue_work", { "job_id" => queued_job.id, "run_id" => queued_run.id }, "Re-enqueue queued work." ],
      [ "rerun_ci_repair", { "job_id" => job.id }, "Retry CI repair." ],
      [ "reopen_job", { "job_id" => job.id }, nil ],
      [ "force_rebase", { "job_id" => job.id }, "Rebase the branch." ],
      *%w[auto failed_step implementation refresh_base].map do |mode|
        [ "retry_job", { "job_id" => job.id, "mode" => mode, "reason" => "Retry safely." }, "Retry safely." ]
      end
    ]

    action_attributes.each do |action_name, payload, reason|
      action = session.pending_actions.create!(
        action: action_name, payload: payload, reason: reason, requested_by: "agent"
      )

      expect { action.confirm! }.to raise_error(PendingActions::PreconditionMoot), action_name
      expect(action.reload).to have_attributes(state: "cancelled", execution_status: "moot", execution_error_code: "precondition_changed")
    end
  end

  it "requires queued actions to be job scoped" do
    action = chat_session.pending_actions.build(
      action: "submit_chat_feedback",
      state: "queued",
      payload: { "feedback" => "Please tighten this." }
    )

    expect(action).not_to be_valid
    expect(action.errors[:payload]).to include("job_id is required")
  end

  it "localizes queued-action validation without changing its payload field" do
    action = chat_session.pending_actions.build(
      action: "submit_chat_feedback",
      state: "queued",
      payload: { "feedback" => "Please tighten this." }
    )

    expect(I18n.with_locale(:de) { action.valid?; action.errors[:payload] }).to include("job_id ist erforderlich")
    expect(I18n.with_locale(:la) { action.valid?; action.errors[:payload] }).to include("job_id requiritur")
    expect(action.errors.details[:payload]).to include(include(error: :job_id_required))
  end

  it "keeps existing state enum values valid when adding queued" do
    expect(described_class.states.keys).to eq(%w[queued pending confirming confirmed rejected cancelled failed dismissed non_actionable])
    %w[pending confirming confirmed rejected cancelled failed].each do |state|
      action = chat_session.pending_actions.build(
        action: "pause_landing_queue",
        state: state,
        payload: {}
      )

      expect(action).to be_valid
    end
  end

  it "validates job-control payloads include a job_id" do
    %w[cancel_job close_job_successfully retry_job rebase_job reopen_epic_and_attach_job].each do |action_name|
      action = chat_session.pending_actions.build(action: action_name, payload: {})

      expect(action).not_to be_valid
      expect(action.errors[:payload]).to include("job_id is required")
    end
  end

  it "validates close_job_successfully uses a successful closure reason" do
    action = chat_session.pending_actions.build(
      action: "close_job_successfully",
      payload: { "job_id" => direct_job.id, "closure_reason" => "cancelled" }
    )

    expect(action).not_to be_valid
    expect(action.errors[:payload]).to include("closure_reason must be one of #{Job::SUCCESSFUL_CLOSURE_REASONS.join(", ")}")
    expect(Job::SUCCESSFUL_CLOSURE_REASONS).not_to include("cancelled")
  end

  it "ignores scalar JSON tool results when looking for pending action ids" do
    expect {
      expect(described_class.pending_action_id_from_tool_result("9")).to be_nil
    }.not_to raise_error
  end

  it "confirms a cancel_job action by closing the Job and cancelling active Runs" do
    job = Factories.job(repository: repository)
    run = job.current_run
    action = chat_session.pending_actions.create!(
      action: "cancel_job",
      payload: { "job_id" => job.id }
    )

    expect(action.confirm!).to be true

    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("cancelled")
    expect(run.reload).to be_cancelled
  end

  # Pending actions requested before the closure-reason rename carry the
  # legacy no_changes value; confirming one records the canonical reason.
  it "confirms a legacy no_changes close_job_successfully action as not_needed and satisfies dependents" do
    prerequisite = Factories.job(repository: repository)
    dependent = Job.create!(
      user: user,
      repository: repository,
      issue_number: 43,
      issue_body: "Depends-on: ##{prerequisite.issue_number}"
    )
    run = prerequisite.current_run
    action = chat_session.pending_actions.create!(
      action: "close_job_successfully",
      payload: { "job_id" => prerequisite.id, "closure_reason" => "no_changes" }
    )

    expect {
      expect(action.confirm!).to be true
    }.to change { dependent.reload.dependencies_satisfied? }.from(false).to(true)

    expect(prerequisite.reload).to be_closed
    expect(prerequisite.closure_reason).to eq("not_needed")
    expect(run.reload).to be_cancelled
    expect(action.reload.result).to eq(prerequisite)
    expect(action.payload["github_result"]).to include("status" => "not_applicable")
  end

  it "posts an optional PR comment and closes the tracked PR when confirmed" do
    repository.update!(installation: Factories.installation(user: user, account_login: repository.owner))
    job = Factories.job_record(repository: repository, state: "approved", pr_number: 17)
    client = instance_double(GithubClient, add_issue_comment: true, close_pull_request: true)
    allow(GithubClient).to receive(:for).and_return(client)
    action = chat_session.pending_actions.create!(
      action: "close_job_successfully",
      payload: { "job_id" => job.id, "closure_reason" => "no_changes", "comment" => "Branch is empty against its stack parent." }
    )

    expect(action.confirm!).to be true

    expect(client).to have_received(:add_issue_comment).with(repository.slug, 17, "Branch is empty against its stack parent.", on_behalf_of: user)
    expect(client).to have_received(:close_pull_request).with(repository.slug, 17)
    expect(job.reload).to be_closed
    expect(action.reload.payload["github_result"]).to include("status" => "closed", "pr_number" => 17, "repo_slug" => repository.slug)
  end

  it "closes the external PR when the Job has no Syrus-authored PR" do
    repository.update!(installation: Factories.installation(user: user, account_login: repository.owner))
    job = Factories.job_record(repository: repository, state: "approved", pr_number: nil, external_pr_number: 19)
    client = instance_double(GithubClient, add_issue_comment: true, close_pull_request: true)
    allow(GithubClient).to receive(:for).and_return(client)
    action = chat_session.pending_actions.create!(
      action: "close_job_successfully",
      payload: { "job_id" => job.id, "closure_reason" => "no_changes", "comment" => "External PR has no remaining changes." }
    )

    expect(action.confirm!).to be true

    expect(client).to have_received(:add_issue_comment).with(repository.slug, 19, "External PR has no remaining changes.", on_behalf_of: user)
    expect(client).to have_received(:close_pull_request).with(repository.slug, 19)
    expect(job.reload).to be_closed
    expect(action.reload.payload["github_result"]).to include("status" => "closed", "pr_number" => 19, "repo_slug" => repository.slug)
  end

  it "records partial PR cleanup failures without rolling back the successful Job close" do
    repository.update!(installation: Factories.installation(user: user, account_login: repository.owner))
    job = Factories.job_record(repository: repository, state: "approved", pr_number: 17)
    client = instance_double(GithubClient)
    allow(client).to receive(:add_issue_comment).and_raise(Octokit::Forbidden.new)
    allow(client).to receive(:close_pull_request).and_return(true)
    allow(GithubClient).to receive(:for).and_return(client)
    action = chat_session.pending_actions.create!(
      action: "close_job_successfully",
      payload: { "job_id" => job.id, "closure_reason" => "no_changes", "comment" => "Closing as no changes." }
    )

    expect(action.confirm!).to be true

    result = action.reload.payload["github_result"]
    expect(job.reload).to be_closed
    expect(result).to include("status" => "partial_failure")
    expect(result.dig("comment", "status")).to eq("failed")
    expect(result.dig("close", "status")).to eq("closed")
  end

  it "reports skipped PR cleanup when no GitHub credentials are available" do
    job = Factories.job_record(repository: repository, state: "approved", pr_number: 17)
    action = chat_session.pending_actions.create!(
      action: "close_job_successfully",
      payload: { "job_id" => job.id, "closure_reason" => "no_changes", "comment" => "No changes remain." }
    )

    expect(action.confirm!).to be true

    expect(job.reload).to be_closed
    expect(action.reload.payload["github_result"]).to include(
      "status" => "skipped",
      "message" => "No GitHub credentials were available to comment on or close PR #17."
    )
  end

  it "confirms a retry_job action by starting a retry Workflow" do
    job = direct_job
    Workflows::Initial.instantiate(job: job).update!(state: "succeeded")
    action = chat_session.pending_actions.create!(
      action: "retry_job",
      payload: { "job_id" => job.id }
    )

    expect {
      expect(action.confirm!).to be true
    }.to change { job.workflows.where(trigger_kind: "retry").count }.by(1)

    workflow = job.workflows.where(trigger_kind: "retry").last
    expect(workflow.first_step.runs.count).to eq(1)
    expect(PendingActions::RetryJob.new(action.reload).tool_card_outcome).to eq(
      workflows: [ {
        workflow_id: workflow.id, job_id: job.id, recovery_mode: "auto",
        requested_by: "agent", origin: "mcp_retry_job"
      } ]
    )
  end

  it "validates explicit retry modes and the refresh_base audit reason" do
    job = direct_job
    invalid_mode = chat_session.pending_actions.build(
      action: "retry_job", payload: { "job_id" => job.id, "mode" => "surprise" }
    )
    missing_reason = chat_session.pending_actions.build(
      action: "retry_job", payload: { "job_id" => job.id, "mode" => "refresh_base" }
    )

    expect(invalid_mode).not_to be_valid
    expect(invalid_mode.errors[:payload].join).to include("mode must be one of")
    expect(missing_reason).not_to be_valid
    expect(missing_reason.errors[:payload]).to include("reason is required for refresh_base")
  end

  it "confirms a retry_job action without an attached repository" do
    admin_chat = ChatSession.create!(user: user, title: "Ops", pinned: true)
    job = direct_job
    Workflows::Initial.instantiate(job: job).update!(state: "succeeded")
    action = admin_chat.pending_actions.create!(
      action: "retry_job",
      payload: { "job_id" => job.id }
    )

    expect {
      expect(action.confirm!).to be true
    }.to change { job.workflows.where(trigger_kind: "retry").count }.by(1)

    expect(action.reload).to be_confirmed
  end

  it "confirms a rebase_job action by starting a rebase Workflow" do
    job = direct_job(pr_number: 17)
    action = chat_session.pending_actions.create!(
      action: "rebase_job",
      payload: { "job_id" => job.id },
      reason: "Bring the PR branch up to date."
    )

    expect {
      expect(action.confirm!).to be true
    }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)

    workflow = job.workflows.where(trigger_kind: "rebase").last
    expect(workflow.work_unit).to be_present
    expect(workflow.first_step.runs.count).to eq(1)
  end

  it "confirms a reopen_epic_and_attach_job action" do
    epic = Factories.epic(user: user, repository: repository, state: "done", done_at: 60.days.ago)
    job = direct_job
    action = chat_session.pending_actions.create!(
      action: "reopen_epic_and_attach_job",
      payload: { "epic_id" => epic.id, "job_id" => job.id }
    )

    expect(action.confirm!).to be true

    expect(action.reload).to be_confirmed
    expect(epic.reload).to be_in_progress
    expect(job.reload.epic).to eq(epic)
  end

  it "does not confirm a stale rejected action" do
    job = direct_job
    action = chat_session.pending_actions.create!(
      action: "cancel_job",
      payload: { "job_id" => job.id }
    )
    action.reject!

    expect(action.confirm!).to be false
    expect(job.reload).to be_open
  end

  it "broadcasts pending_action_updated after confirmation" do
    allow(AppEvents).to receive(:broadcast)
    action = chat_session.pending_actions.create!(
      action: "pause_landing_queue",
      payload: {}
    )

    expect(AppEvents).to receive(:broadcast).with(
      user: user,
      type: "updated",
      resource: "chat",
      id: chat_session.id,
      changed: [ "pending_action_updated" ],
      payload: hash_including(
        action: "pending_action_updated",
        pending_action_id: action.id,
        chat_message_id: nil,
        state: "confirmed"
      )
    )

    action.confirm!
  end

  def pending_action(**payload)
    described_class.create!(
      user: user,
      repository: repository,
      chat_session: chat_session,
      action_type: "schedule_recurring",
      payload: {
        "cron_expression" => "0 9 * * *",
        "label" => "Daily review",
        "prompt" => "Review the project."
      }.merge(payload)
    )
  end

  it "confirms a schedule_recurring action into a ScheduledTasks::Task" do
    action = pending_action

    expect {
      action.confirm!(user: user)
    }.to change { ScheduledTasks::Task.count }.by(1)

    task = ScheduledTasks::Task.last
    expect(task).to have_attributes(
      user: user,
      repository: repository,
      kind: "cron",
      name: "Daily review",
      prompt: "Review the project.",
      cron_expression: "0 9 * * *"
    )
    expect(action.reload).to be_confirmed
    expect(action.result).to eq(task)
  end

  it "fires a confirmed schedule_recurring action through cron Job semantics" do
    action = pending_action
    action.confirm!(user: user)
    task = action.result

    result = ScheduledTasks::Fire.new(task).call

    expect(result).to be_fired
    expect(result.job).to have_attributes(
      kind: "cron",
      scheduled_task_id: task.id,
      issue_number: nil
    )
    expect(result.job.runs.first.prompt).to include("scheduled maintenance task")
  end

  it "does not create the ScheduledTasks::Task before confirmation" do
    expect {
      pending_action
    }.not_to change { ScheduledTasks::Task.count }
  end

  it "confirms admin kill process by requesting a process kill" do
    admin = Factories.user(admin: true)
    admin_repository = Factories.repository(user: admin)
    admin_session = ChatSession.create!(user: admin, repository: admin_repository)
    process = SpawnedProcess.create!(
      kind: "agent",
      command: "codex exec",
      hostname: "worker-a",
      pid: 123,
      started_at: 1.minute.ago
    )
    action = admin_session.pending_actions.create!(
      action: "admin_kill_process",
      payload: { "process_id" => process.id },
      requested_by: "agent"
    )

    expect(action.confirm!).to be true
    expect(process.reload.kill_requested_at).to be_present
    expect(process.kill_requested_by_user).to eq(admin)
  end

  it "confirms admin pause and unpause flags" do
    admin = Factories.user(admin: true)
    admin_repository = Factories.repository(user: admin)
    admin_session = ChatSession.create!(user: admin, repository: admin_repository)

    pause_polling = admin_session.pending_actions.create!(action: "admin_pause_polling", payload: {}, requested_by: "agent")
    unpause_polling = admin_session.pending_actions.create!(action: "admin_unpause_polling", payload: {}, requested_by: "agent")
    pause_runs = admin_session.pending_actions.create!(action: "admin_pause_runs", payload: {}, requested_by: "agent")
    unpause_runs = admin_session.pending_actions.create!(action: "admin_unpause_runs", payload: {}, requested_by: "agent")

    pause_polling.confirm!
    expect(AppSetting.current.reload.polling_paused).to be true
    unpause_polling.confirm!
    expect(AppSetting.current.reload.polling_paused).to be false
    pause_runs.confirm!
    expect(AppSetting.current.reload.runs_paused).to be true
    unpause_runs.confirm!
    expect(AppSetting.current.reload.runs_paused).to be false
  end

  it "confirms admin cache clear, reaper, installation refresh, and user scheduling actions" do
    admin = Factories.user(admin: true)
    admin_repository = Factories.repository(user: admin)
    admin_session = ChatSession.create!(user: admin, repository: admin_repository)
    target = Factories.user(scheduling_paused: false)

    allow(Rails.cache).to receive(:delete_matched).and_return(3)
    expect(WorkEngine::ReconcileJob).to receive(:perform_later)
    admin_session.pending_actions.create!(action: "admin_reap_stale_runs", payload: {}, requested_by: "agent").confirm!

    admin_session.pending_actions.create!(action: "admin_clear_github_cache", payload: {}, requested_by: "agent").confirm!
    expect(Rails.cache).to have_received(:delete_matched).with("github_etag/*")

    admin_session.pending_actions.create!(
      action: "admin_pause_user_scheduling",
      payload: { "user_id" => target.id },
      requested_by: "agent"
    ).confirm!
    expect(target.reload.scheduling_paused).to be true

    admin_session.pending_actions.create!(
      action: "admin_unpause_user_scheduling",
      payload: { "user_id" => target.id },
      requested_by: "agent"
    ).confirm!
    expect(target.reload.scheduling_paused).to be false

    expect {
      admin_session.pending_actions.create!(action: "admin_refresh_installations", payload: {}, requested_by: "agent").confirm!
    }.to have_enqueued_job(SyncInstallationsJob).with(admin.id)
  end

  it "always routes admin reaper action through the unified work-engine reconciler" do
    admin = Factories.user(admin: true)
    admin_repository = Factories.repository(user: admin)
    admin_session = ChatSession.create!(user: admin, repository: admin_repository)

    expect(ReapStaleRunsJob).not_to receive(:perform_later)
    expect {
      admin_session.pending_actions.create!(action: "admin_reap_stale_runs", payload: {}, requested_by: "agent").confirm!
    }.to have_enqueued_job(WorkEngine::ReconcileJob).with(
      source: "PendingActions::AdminReapStaleRuns",
      job_id: nil,
      workflow_id: nil,
      run_id: nil
    )
  end

  it "confirms admin retry step and cleanup workspace actions" do
    admin = Factories.user(admin: true)
    admin_repository = Factories.repository(user: admin)
    admin_session = ChatSession.create!(user: admin, repository: admin_repository)
    job = Factories.job(user: admin, repository: admin_repository)
    workflow = job.initial_run.step.workflow
    step = workflow.steps.first

    workflow.update_columns(state: "failed", finished_at: Time.current)
    step.update_columns(state: "failed", finished_at: Time.current)
    # A failed Step's Runs are terminal; retry refuses a Step that still has
    # an active Run (it would become the Step's second one).
    step.runs.update_all(state: "failed", finished_at: Time.current)

    retry_action = admin_session.pending_actions.create!(
      action: "admin_retry_step",
      payload: { "workflow_id" => workflow.id, "step_slug" => step.kind },
      reason: "Retry the failed step.",
      requested_by: "agent"
    )

    expect {
      retry_action.confirm!
    }.to change { step.runs.count }.by(1)
      .and change(RecoveryIntervention, :count).by(1)
    expect(workflow.reload).to be_running
    expect(step.reload).to be_queued
    expect(retry_action.reload.result).to be_a(Run)
    expect(retry_action.before_snapshot.dig("jobs", 0, "workflow", "state")).to eq("failed")
    expect(retry_action.after_snapshot.dig("jobs", 0, "workflow", "state")).to eq("running")
    expect(RecoveryIntervention.last).to have_attributes(
      job:, source_workflow: workflow, resulting_workflow: workflow, resulting_step: step,
      actor_type: "agent", actor_id: admin.id, origin: "mcp_admin_retry_step",
      action: "repair", recovery_mode: "failed_step", reason: "Retry the failed step."
    )

    allow_any_instance_of(Workflow).to receive(:cleanup_workspace!).and_return(true)
    cleanup_action = admin_session.pending_actions.create!(
      action: "admin_cleanup_workspace",
      payload: { "workflow_id" => workflow.id },
      reason: "Delete an unused workspace.",
      requested_by: "agent"
    )

    expect(cleanup_action.confirm!).to be true
  end

  it "reconciles queued ready PR drift to implemented" do
    admin = Factories.user(admin: true)
    repository = Factories.repository(user: admin)
    admin_session = ChatSession.create!(user: admin, repository: repository)
    job = Factories.job(user: admin, repository: repository)
    initial_workflow = job.latest_workflow

    initial_workflow.runs.update_all(state: "cancelled", finished_at: 10.minutes.ago)
    initial_workflow.steps.update_all(state: "cancelled")
    initial_workflow.update_columns(state: "succeeded", finished_at: 10.minutes.ago)
    retry_workflow = Workflow.create!(job: job, trigger_kind: "retry", agent_provider: job.agent_provider)
    retry_workflow.update_columns(state: "cancelled", finished_at: 1.minute.ago)
    job.update_columns(state: "queued", pr_number: 2415)

    action = admin_session.pending_actions.create!(
      action: "reconcile_job_state",
      payload: { "job_id" => job.id, "mode" => "mark_implemented_from_ready_pr" },
      reason: "Ready PR has no active work; latest retry is stale and cancelled.",
      requested_by: "agent"
    )

    expect(action.confirm!).to be true
    expect(job.reload).to be_implemented
    expect(action.before_snapshot.dig("jobs", 0, "state")).to eq("queued")
    expect(action.after_snapshot.dig("jobs", 0, "state")).to eq("implemented")
  end

  it "confirms allowed force state transitions without raw state writes" do
    admin = Factories.user(admin: true)
    repository = Factories.repository(user: admin)
    admin_session = ChatSession.create!(user: admin, repository: repository)
    job = Factories.job(user: admin, repository: repository)

    action = admin_session.pending_actions.create!(
      action: "force_state_transition",
      payload: { "job_id" => job.id, "event" => "force_fail" },
      reason: "Operator diagnosed unrecoverable state drift.",
      requested_by: "agent"
    )

    expect(action.confirm!).to be true
    expect(job.reload).to be_failed
    expect(action.after_snapshot.dig("jobs", 0, "state")).to eq("failed")
  end

  it "cancels stale work and re-enqueues queued runs through confirmed repair actions" do
    admin = Factories.user(admin: true)
    repository = Factories.repository(user: admin)
    admin_session = ChatSession.create!(user: admin, repository: repository)
    job = Factories.job(user: admin, repository: repository)
    workflow = job.latest_workflow
    run = workflow.runs.first

    cancel_action = admin_session.pending_actions.create!(
      action: "cancel_stale_work",
      payload: { "job_id" => job.id, "workflow_ids" => [ workflow.id ], "run_ids" => [ run.id ], "reconcile" => false },
      reason: "Queued work is stale after worker ownership drift.",
      requested_by: "agent"
    )

    expect(cancel_action.confirm!).to be true
    expect(workflow.reload).to be_cancelled
    expect(run.reload).to be_cancelled

    retry_workflow = Workflow.create!(job: job, trigger_kind: "retry", agent_provider: job.agent_provider)
    retry_step = retry_workflow.steps.create!(kind: "implement", position: 1, iteration: 1)
    retry_run = retry_step.runs.create!(job: job, user: admin, trigger_kind: retry_workflow.trigger_kind, agent_provider: job.agent_provider)

    reenqueue_action = admin_session.pending_actions.create!(
      action: "reenqueue_work",
      payload: { "job_id" => job.id, "run_id" => retry_run.id },
      reason: "Run is queued but its queue claim disappeared.",
      requested_by: "agent"
    )

    expect {
      reenqueue_action.confirm!
    }.to have_enqueued_job(RunJob)
    expect(reenqueue_action.reload.result).to eq(retry_run)
  end

  it "starts queued workflows without runs through confirmed re-enqueue repair actions" do
    admin = Factories.user(admin: true)
    repository = Factories.repository(user: admin)
    admin_session = ChatSession.create!(user: admin, repository: repository)
    job = Factories.job_record(user: admin, repository: repository, state: "queued")
    workflow = Workflow.create!(job: job, trigger_kind: "retry", agent_provider: job.agent_provider)
    workflow.steps.create!(kind: "implement", position: 0, iteration: 1)
    attach_work_unit(workflow, state: "queued")
    allow(WorkUnits::Launcher).to receive(:start!).and_call_original

    reenqueue_action = admin_session.pending_actions.create!(
      action: "reenqueue_work",
      payload: { "job_id" => job.id, "workflow_id" => workflow.id },
      reason: "Workflow is queued but never received its first Run.",
      requested_by: "agent"
    )

    expect {
      reenqueue_action.confirm!
    }.to have_enqueued_job(RunJob)
    result = reenqueue_action.reload.result
    expect(result).to be_a(Run)
    expect(result.workflow).to eq(workflow)
    expect(WorkUnits::Launcher).to have_received(:start!).with(workflow)
  end

  it "repairs WorkUnit-owned workflows through confirmed repair actions" do
    admin = Factories.user(admin: true)
    repository = Factories.repository(user: admin)
    admin_session = ChatSession.create!(user: admin, repository: repository)
    owner = Factories.job_record(user: admin, repository: repository, state: "running")
    member = Factories.job_record(user: admin, repository: repository, state: "running")
    workflow = Workflow.create!(
      job: owner,
      trigger_kind: "merge_train",
      agent_provider: owner.agent_provider,
      state: "running",
      started_at: 5.minutes.ago
    )
    intent = WorkIntent.create!(
      kind: "merge_train",
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: owner.id,
      actor: admin,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "merge_train",
      state: "running",
      repository: repository,
      scope_type: "job",
      scope_id: owner.id,
      workflow: workflow
    )
    unit.work_unit_members.create!(job: owner, role: "primary")
    unit.work_unit_members.create!(job: member, role: "member")

    cancel_action = admin_session.pending_actions.create!(
      action: "cancel_stale_work",
      payload: { "job_id" => member.id, "workflow_ids" => [ workflow.id ], "reconcile" => false },
      reason: "Cross-job WorkUnit workflow is stale.",
      requested_by: "agent"
    )

    expect(cancel_action.confirm!).to be true
    expect(workflow.reload).to be_cancelled
    expect(unit.reload).to be_cancelled

    queued_workflow = Workflow.create!(
      job: owner,
      trigger_kind: "retry",
      agent_provider: owner.agent_provider,
      state: "queued"
    )
    queued_workflow.steps.create!(kind: "implement", position: 0, iteration: 1)
    queued_unit = WorkUnit.create!(
      work_intent: intent,
      kind: "retry",
      state: "queued",
      repository: repository,
      scope_type: "job",
      scope_id: owner.id,
      workflow: queued_workflow
    )
    queued_unit.work_unit_members.create!(job: owner, role: "primary")
    queued_unit.work_unit_members.create!(job: member, role: "member")
    allow(WorkUnits::Launcher).to receive(:start!).and_call_original

    reenqueue_action = admin_session.pending_actions.create!(
      action: "reenqueue_work",
      payload: { "job_id" => member.id, "workflow_id" => queued_workflow.id },
      reason: "Cross-job WorkUnit workflow has no first Run.",
      requested_by: "agent"
    )

    expect {
      reenqueue_action.confirm!
    }.to have_enqueued_job(RunJob)
    expect(reenqueue_action.reload.result.workflow).to eq(queued_workflow)
    expect(WorkUnits::Launcher).to have_received(:start!).with(queued_workflow)
  end

  it "rejects mismatched repository and chat session" do
    other_repo = Factories.repository(user: user)
    action = described_class.new(
      user: user,
      repository: other_repo,
      chat_session: chat_session,
      action_type: "schedule_recurring",
      payload: { "cron_expression" => "0 9 * * *", "label" => "x", "prompt" => "y" }
    )

    expect(action).not_to be_valid
    expect(action.errors[:repository]).to be_present
  end

  describe ".repair_tool_call_anchors_for!" do
    def tool_use_message(tool_use_id: "toolu_123")
      chat_session.messages.create!(
        role: "tool_use",
        tool_name: "propose_cancel_job",
        tool_use_id: tool_use_id,
        content: { "type" => "tool_use", "id" => tool_use_id, "name" => "propose_cancel_job", "input" => {} }
      )
    end

    it "anchors a queued action with a tool_use_id but no chat_message_id" do
      message = tool_use_message
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {}, tool_use_id: message.tool_use_id)

      described_class.repair_tool_call_anchors_for!(chat_session)

      expect(action.reload.chat_message_id).to eq(message.id)
    end

    it "still anchors an action that failed before its originating tool call result could anchor it" do
      # Mirrors the stdio-mode ChatTurnJob path: the propose call's own
      # tool_result was flagged is_error, so anchor_pending_action_to_tool_call!
      # is skipped at creation time, leaving chat_message_id nil. The action
      # is later confirmed and fails -- it must still be findable by this
      # repair, not just while it sits in queued/pending.
      message = tool_use_message
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {}, tool_use_id: message.tool_use_id)
      action.update!(state: "confirming")
      action.fail_confirmation!(StandardError.new("boom"))
      expect(action.reload).to be_failed
      expect(action.chat_message_id).to be_nil

      described_class.repair_tool_call_anchors_for!(chat_session)

      expect(action.reload.chat_message_id).to eq(message.id)
    end
  end

  describe "PendingActions registry" do
    it "raises UnknownAction for an unrecognized action key" do
      expect {
        PendingActions.for("totally_unknown_action")
      }.to raise_error(PendingActions::UnknownAction, /unknown pending action/)
    end

    it "includes expected action keys in the registry" do
      # schedule_recurring is deliberately absent: it belongs to the
      # scheduled_tasks plugin, and core must not require a plugin's handler.
      %w[cancel_job close_job_successfully retry_job rebase_job admin_kill_process pause_landing_queue].each do |key|
        expect(PendingActions::REGISTRY).to have_key(key), "expected registry to include '#{key}'"
      end
    end

    it "covers every ACTIONS entry and every ACTION_TYPES entry" do
      # ACTIONS/ACTION_TYPES still name actions that plugins own, so the set
      # core can assert on is what remains once a disabled plugin's are
      # subtracted. Handlers under plugins/ are the plugin's to guarantee --
      # pinning them here makes the plugin undeletable, and made this spec fail
      # the moment scheduled_tasks was extracted.
      plugin_owned = Dir[Rails.root.join("plugins/*/app/services/pending_actions/*.rb")]
        .map { |path| File.basename(path, ".rb") }
        .reject { |key| PendingActions::REGISTRY.key?(key) }

      all_keys = ChatPendingAction::ACTIONS + ChatPendingAction::ACTION_TYPES - plugin_owned
      expect(all_keys).to include("cancel_job")
      all_keys.each do |key|
        expect(PendingActions::REGISTRY).to have_key(key), "registry missing '#{key}'"
      end
    end
  end

  describe "outcome notification callback" do
    it "creates a system message and enqueues ChatTurnJob when confirmed" do
      allow(AppEvents).to receive(:broadcast)
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})

      expect {
        action.confirm!
      }.to change { chat_session.messages.where(role: "system").count }.by(1)
        .and have_enqueued_job(ChatTurnJob).with(chat_session.id, kind_of(Integer)).once

      message = chat_session.messages.where(role: "system").last
      expect(message.content["source"]).to eq(ChatPendingActionOutcomeNotification::SOURCE)
      expect(message.content["outcome"]).to eq("confirmed")
      expect(message.content["text"]).to include("confirmed").and include("pause_landing_queue")
    end

    it "creates a system message and enqueues ChatTurnJob when rejected" do
      allow(AppEvents).to receive(:broadcast)
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})

      expect {
        action.reject!
      }.to change { chat_session.messages.where(role: "system").count }.by(1)
        .and have_enqueued_job(ChatTurnJob).with(chat_session.id, kind_of(Integer)).once

      message = chat_session.messages.where(role: "system").last
      expect(message.content["outcome"]).to eq("rejected")
      expect(message.content["text"]).to include("rejected")
    end

    it "creates a system message and enqueues ChatTurnJob when cancelled" do
      allow(AppEvents).to receive(:broadcast)
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})

      expect {
        action.cancel!
      }.to change { chat_session.messages.where(role: "system").count }.by(1)
        .and have_enqueued_job(ChatTurnJob).with(chat_session.id, kind_of(Integer)).once

      message = chat_session.messages.where(role: "system").last
      expect(message.content["outcome"]).to eq("cancelled")
      expect(message.content["text"]).to include("cancelled")
    end

    it "delivers a failed confirmation immediately and exactly once" do
      allow(AppEvents).to receive(:broadcast)
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})
      action.update!(state: "confirming")

      expect {
        action.fail_confirmation!(StandardError.new("boom"))
      }.to change { chat_session.messages.where(role: "system").count }.by(1)
        .and have_enqueued_job(ChatTurnJob).once

      outcome_message = action.reload.outcome_message
      expect(outcome_message.content).to include(
        "outcome" => "failed",
        "pending_action_id" => action.id,
        "action_kind" => "pause_landing_queue",
        "execution_status" => "failed"
      )
      expect(outcome_message.content["text"]).to include("StandardError: boom")

      queued_turns = ActiveJob::Base.queue_adapter.enqueued_jobs.count { |job| job[:job] == ChatTurnJob }
      expect {
        action.ensure_outcome_notification!
      }.not_to change { chat_session.messages.where(role: "system").count }
      expect(ActiveJob::Base.queue_adapter.enqueued_jobs.count { |job| job[:job] == ChatTurnJob }).to eq(queued_turns)
    end

    it "hides a terminal card without rewriting or redelivering its outcome" do
      allow(AppEvents).to receive(:broadcast)
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})
      action.update!(state: "confirming")
      action.fail_confirmation!(StandardError.new("boom"))
      original_message = action.reload.outcome_message
      queued_turns = ActiveJob::Base.queue_adapter.enqueued_jobs.count { |job| job[:job] == ChatTurnJob }

      expect {
        expect(action.dismiss!(user: user)).to be(true)
        expect(action.dismiss!(user: user)).to be(true)
      }.not_to change { chat_session.messages.where(role: "system").count }
      expect(ActiveJob::Base.queue_adapter.enqueued_jobs.count { |job| job[:job] == ChatTurnJob }).to eq(queued_turns)

      expect(action.reload).to be_failed
      expect(action.execution_error).to eq("StandardError: boom")
      expect(action.dismissed_at).to be_present
      expect(action.outcome_message).to eq(original_message)
    end

    it "retires a dismissed authorization request idempotently" do
      request = chat_session.pending_actions.create!(
        request_kind: "authorization_request", action: "coworker_tool_call", requested_by: "agent",
        origin: chat_session, subject: user, payload: { "tool_name" => "execute_query", "arguments" => {} }
      )
      request.update_columns(state: "failed")

      expect {
        expect(request.dismiss!(user: user)).to be(true)
        expect(request.dismiss!(user: user)).to be(true)
      }.not_to change { chat_session.messages.count }

      expect(request.reload).to be_dismissed
      expect(request.dismissed_at).to be_present
      expect(request.visible_in_chat_payload?).to be(false)
    end

    it "hides legacy dismissed records that lack dismissed_at" do
      request = chat_session.pending_actions.create!(
        request_kind: "authorization_request", action: "coworker_tool_call", requested_by: "agent",
        origin: chat_session, subject: user, payload: {}
      )
      request.update_columns(state: "dismissed", dismissed_at: nil)

      expect(request.visible_in_chat_payload?).to be(false)
    end

    it "backfills a legacy terminal outcome once" do
      allow(AppEvents).to receive(:broadcast)
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})
      action.update_columns(state: "confirmed", execution_status: "noop", execution_finished_at: Time.current)

      expect {
        2.times { action.reload.ensure_outcome_notification! }
      }.to change { chat_session.messages.where(role: "system").count }.by(1)
        .and have_enqueued_job(ChatTurnJob).once

      expect(action.reload.outcome_message.content["text"]).to include("No changes were needed")
    end

    it "associates a legacy outcome message without creating a message or waking the chat" do
      allow(AppEvents).to receive(:broadcast)
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})
      action.update_columns(state: "failed", execution_status: "failed", execution_error: "boom", legacy_outcome: true)
      original = chat_session.messages.create!(
        role: "system",
        content: {
          "text" => "Pending action failed: pause_landing_queue (legacy). Error: boom",
          "source" => ChatPendingActionOutcomeNotification::SOURCE,
          "outcome" => "failed"
        }
      )
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear

      expect {
        action.reload.ensure_outcome_notification!
      }.not_to change { chat_session.messages.count }
      expect(action.reload.outcome_message).to eq(original)
      expect(action.outcome_wake_enqueued_at).to be_nil
      expect(ActiveJob::Base.queue_adapter.enqueued_jobs).to be_empty
    end

    it "backfills a missing legacy outcome without waking the chat" do
      allow(AppEvents).to receive(:broadcast)
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})
      action.update_columns(state: "failed", execution_status: "failed", execution_error: "boom", legacy_outcome: true)

      expect {
        expect {
          2.times { action.reload.ensure_outcome_notification! }
        }.not_to have_enqueued_job(ChatTurnJob)
      }.to change { chat_session.messages.where(role: "system").count }.by(1)

      expect(action.reload.outcome_message.content["outcome"]).to eq("failed")
      expect(action.outcome_wake_enqueued_at).to be_nil
    end

    it "leaves a failed wake enqueue retryable" do
      allow(AppEvents).to receive(:broadcast)
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})
      action.update_columns(state: "failed", execution_status: "failed", execution_error: "boom")
      allow(ChatTurnJob).to receive(:perform_later).and_raise(ActiveJob::EnqueueError, "queue unavailable")

      expect { action.reload.ensure_outcome_notification! }.to raise_error(ActiveJob::EnqueueError)
      expect(action.reload.outcome_message).to be_nil
      expect(action.outcome_wake_enqueued_at).to be_nil

      allow(ChatTurnJob).to receive(:perform_later).and_call_original
      expect { action.ensure_outcome_notification! }.to have_enqueued_job(ChatTurnJob).once
      expect(action.reload.outcome_wake_enqueued_at).to be_present
    end

    it "does not notify when execution status changes without a terminal state change" do
      allow(AppEvents).to receive(:broadcast)
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})

      message_count = chat_session.messages.where(role: "system").count
      expect {
        action.update!(execution_status: "running", execution_step: "Applying...")
      }.not_to have_enqueued_job(ChatTurnJob)
      expect(chat_session.messages.where(role: "system").count).to eq(message_count)
    end

    it "clears a captured outcome when the transaction rolls back" do
      allow(AppEvents).to receive(:broadcast)
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})

      message_count = chat_session.messages.where(role: "system").count
      expect {
        described_class.transaction do
          action.update!(state: "rejected", rejected_at: Time.current)
          raise ActiveRecord::Rollback
        end
      }.not_to have_enqueued_job(ChatTurnJob)
      expect(chat_session.messages.where(role: "system").count).to eq(message_count)

      expect(action.reload).to be_pending
      expect {
        action.update!(execution_status: "running")
      }.not_to have_enqueued_job(ChatTurnJob)
      expect(chat_session.messages.where(role: "system").count).to eq(message_count)
    end

    it "includes the job_id detail for job-scoped actions" do
      allow(AppEvents).to receive(:broadcast)
      job = direct_job
      action = chat_session.pending_actions.create!(action: "cancel_job", payload: { "job_id" => job.id })

      action.reject!

      message = chat_session.messages.where(role: "system").last
      expect(message.content["text"]).to include("job_id: #{job.id}")
    end
  end
end
