require "rails_helper"

RSpec.describe "App API job run commands", type: :request do
  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets", main_branch_health_enabled: true) }
  let(:job) { Factories.job(repository: repo, issue_number: 42) }

  before { sign_in_as(user) }

  def parse_body = JSON.parse(response.body)
  def app_job_path(path) = "/api/v1/app/jobs/#{job.id}#{path}"
  def capture_sql
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s
      queries << sql unless payload[:name].to_s.match?(/SCHEMA|TRANSACTION/)
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  # The Job factory auto-instantiates and starts an "initial" Workflow, but
  # never actually runs it (RunJob isn't executed in request specs), so it
  # stays queued/active. Real Jobs only ever have pr_number set once that
  # initial Workflow has succeeded. Simulate that here so rebase specs that
  # fake an already-open PR don't also see a stray active initial Workflow.
  def finish_initial_workflow!(job)
    run = job.initial_run
    run.step.workflow.update_columns(state: "succeeded", finished_at: Time.current)
    run.step.update_columns(state: "succeeded", finished_at: Time.current)
    run.update_columns(state: "succeeded", finished_at: Time.current)
    finish_work_units_for(job)
  end

  it "localizes command errors in German without changing the machine contract" do
    user.update!(locale: "de")

    post app_job_path("/poll_feedback"), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_run_commands.errors.feedback_requires_open_job_with_pr", locale: :de))
  end

  it "localizes interpolated command notices in Latin without changing canonical fields" do
    user.update!(locale: "la", codex_auth_mode: "api_key", codex_api_key: "sk-test")
    job.update!(pr_number: 42)

    post app_job_path("/poll_feedback"), params: { agent_provider: "codex" }, as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.checking_feedback_with_agent", agent: "Codex", locale: :la))
    expect(parse_body.dig("job", "state")).to eq(job.reload.state)
    expect(parse_body.dig("job", "pr_number")).to eq(42)
  end

  it "localizes diagnostic notices in Latin without English leakage" do
    user.update!(locale: "la")
    run = job.initial_run

    post app_job_path("/runs/#{run.id}/diagnose"), as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.diagnostic_queued", locale: :la))
    expect(parse_body.dig("run", "id")).to eq(run.id)
  end

  def attach_work_unit(workflow, job:, kind:, state: "running")
    intent = WorkIntent.create!(
      kind: kind,
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: kind,
      state: state,
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      workflow: workflow
    )
    unit.work_unit_members.create!(job: job, role: "primary")
    unit
  end

  it "checks PR feedback for an open job with a PR" do
    job.update!(pr_number: 42)

    expect {
      post app_job_path("/poll_feedback"), as: :json
    }.to have_enqueued_job(PollPullRequestJob).with(job.id, manual: true)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.checking_feedback"))
    expect(parse_body.dig("job", "pr_number")).to eq(42)
  end

  it "does not preload historical workflow, step, or run rows for lightweight commands" do
    job.update!(pr_number: 42)
    3.times do
      workflow = Workflow.create!(job: job, trigger_kind: "retry", state: "failed")
      step = workflow.steps.create!(kind: "implement", position: 1, state: "failed")
      step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider, state: "failed")
    end

    queries = capture_sql do
      post app_job_path("/poll_feedback"), as: :json
    end

    expect(response).to have_http_status(:ok)
    expect(queries).not_to include(match(/SELECT\s+["`]?workflows["`]?\.\*/i))
    expect(queries).not_to include(match(/SELECT\s+["`]?steps["`]?\.\*/i))
    expect(queries).not_to include(match(/SELECT\s+["`]?runs["`]?\.\*/i))
  end

  it "switches to a configured agent before checking PR feedback" do
    user.update!(claude_oauth_token: "oat-test", codex_auth_mode: "api_key", codex_api_key: "sk-test")
    job.update!(pr_number: 42, agent_provider: "claude")

    expect {
      post app_job_path("/poll_feedback"), params: { agent_provider: "codex" }, as: :json
    }.to have_enqueued_job(PollPullRequestJob).with(job.id, manual: true, agent_provider: "codex")

    expect(response).to have_http_status(:ok)
    expect(job.reload.agent_provider).to eq("claude")
    expect(job.job_provider_setting).to eq("default")
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.checking_feedback_with_agent", agent: "Codex"))
  end

  it "rejects an unconfigured selected feedback agent" do
    user.update!(claude_oauth_token: "oat-test", codex_api_key: nil)
    job.update!(pr_number: 42, agent_provider: "claude")

    expect {
      post app_job_path("/poll_feedback"), params: { agent_provider: "codex" }, as: :json
    }.not_to have_enqueued_job(PollPullRequestJob)

    expect(response).to have_http_status(:unprocessable_content)
    expect(job.reload.agent_provider).to eq("claude")
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_run_commands.errors.agent_not_configured"))
  end

  it "queues a mergeability check for jobs with managed or external PRs" do
    job.update!(external_pr_number: 99)

    expect {
      post app_job_path("/check_mergeability"), as: :json
    }.to have_enqueued_job(PollRebaseJob).with(job.id, bypass_cache: true)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.checking_mergeability"))
  end

  it "queues PR and base check rechecks for jobs with a PR" do
    job.update!(pr_number: 7, pr_checks_state: "failing")

    expect {
      post app_job_path("/recheck_pr_checks"), as: :json
    }.to have_enqueued_job(PollPullRequestJob).with(job.id, manual: true)
      .and have_enqueued_job(PollMainBranchHealthJob).with(job.repository_id, manual: true)
      .and have_enqueued_job(LandingQueueProcessorJob)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.rechecking_pr_checks"))
  end

  it "queues a rebase workflow when the job has a PR" do
    job.update!(pr_number: 7, branch_name: "syrus/issue-42-1")
    finish_initial_workflow!(job)

    expect {
      post app_job_path("/rebase"), as: :json
    }.to change { job.reload.workflows.where(trigger_kind: "rebase").count }.by(1)
      .and have_enqueued_job(RunJob)

    workflow = job.workflows.where(trigger_kind: "rebase").last
    expect(response).to have_http_status(:ok)
    expect(workflow.first_step.runs.last).to be_present
    expect(workflow.work_unit).to be_present
    expect(workflow.artifact("requested_by")).to eq("user")
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.rebase_enqueued"))
    expect(parse_body.dig("workflow", "id")).to eq(workflow.id)
  end

  it "cancels a still-active workflow instead of running it alongside a manually triggered rebase" do
    job.update!(pr_number: 7, branch_name: "syrus/issue-42-1")
    finish_initial_workflow!(job)
    job.update_columns(state: "running")
    active_workflow = Workflow.create!(
      job: job, user: user, trigger_kind: "pr_comment", state: "running",
      agent_provider: job.workflow_agent_provider, started_at: Time.current
    )
    unit = attach_work_unit(active_workflow, job: job, kind: "pr_comment")

    expect {
      post app_job_path("/rebase"), as: :json
    }.to change { job.reload.workflows.where(trigger_kind: "rebase").count }.by(1)
      .and have_enqueued_job(RunJob)

    expect(response).to have_http_status(:ok)
    expect(active_workflow.reload).to be_cancelled
    expect(active_workflow.artifact("cancelled_reason")).to eq("superseded_by_rebase")
    expect(unit.reload).to have_attributes(state: "cancelled", preemption_reason: "superseded_by_rebase")
    expect(unit.work_intent.reload).to be_cancelled
    expect(job.reload.state).to eq("running")
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.workflow_cancelled_for_rebase", notice: I18n.t("api.job_run_commands.notices.rebase_enqueued")))
  end

  it "surfaces unapplied chat feedback when a manual rebase cancels it before push" do
    job.update!(pr_number: 7, branch_name: "syrus/issue-42-1")
    finish_initial_workflow!(job)
    job.update_columns(state: "running")
    feedback = Workflows::ChatFeedback.instantiate(job: job)
    feedback.update_columns(state: "running", started_at: Time.current)
    attach_work_unit(feedback, job: job, kind: "chat_feedback")

    post app_job_path("/rebase"), as: :json

    expect(response).to have_http_status(:ok)
    expect(feedback.reload).to be_cancelled
    expect(feedback.artifact("unapplied_feedback")).to be(true)
    expect(job.reload.needs_attention_reason).to eq(Job::UNAPPLIED_FEEDBACK_ATTENTION_REASON)
    expect(job).to be_landing_held
  end

  it "preempts active workflows across the related stack before starting a stack rebase" do
    job.update!(pr_number: 7, branch_name: "syrus/issue-42-1")
    finish_initial_workflow!(job)
    child = Factories.job(repository: repo, issue_number: 43, pr_number: 8, branch_name: "syrus/issue-43-1")
    child.update_columns(parent_job_id: job.id, state: "running")
    finish_initial_workflow!(child)
    active_child_workflow = Workflow.create!(
      job: child, user: user, trigger_kind: "ci_failure", state: "running",
      agent_provider: child.workflow_agent_provider, started_at: Time.current
    )
    child_unit = attach_work_unit(active_child_workflow, job: child, kind: "ci_failure")

    expect {
      post app_job_path("/rebase"), as: :json
    }.to change { job.reload.workflows.where(trigger_kind: "stack_rebase").count }.by(1)
      .and have_enqueued_job(RunJob)

    expect(response).to have_http_status(:ok)
    expect(active_child_workflow.reload).to be_cancelled
    expect(child_unit.reload).to have_attributes(state: "cancelled", preemption_reason: "superseded_by_rebase")
    expect(child_unit.work_intent.reload).to be_cancelled
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.workflow_cancelled_for_rebase", notice: I18n.t("api.job_run_commands.notices.rebase_enqueued")))
  end

  it "does not stack rebase workflows" do
    job.update!(pr_number: 7)
    workflow = Workflows::Rebase.instantiate(job: job)
    attach_work_unit(workflow, job: job, kind: "rebase", state: "queued")
    workflow.first_step.runs.create!(job: job, trigger_kind: "rebase", agent_provider: job.agent_provider)

    expect {
      post app_job_path("/rebase"), as: :json
    }.not_to change { job.reload.workflows.where(trigger_kind: "rebase").count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_run_commands.errors.rebase_in_progress"))
  end

  describe "POST /retry_pr_ingestion" do
    let(:external_job) do
      Factories.job(
        user: user, repository: repo, issue_number: nil,
        kind: "external_pr", state: "implemented",
        external_pr_number: 55, external_pr_fork: false,
        branch_name: "dependabot/bundler/sqlite3-2.9.4"
      )
    end

    def app_external_job_path(path) = "/api/v1/app/jobs/#{external_job.id}#{path}"

    it "dispatches a fresh external_pr_ingest workflow and returns the Job to :queued after a failed ingest" do
      external_job.update_columns(state: "failed")
      Workflow.create!(job: external_job, trigger_kind: "external_pr_ingest", state: "failed")

      expect {
        post app_external_job_path("/retry_pr_ingestion"), as: :json
      }.to change { external_job.reload.workflows.where(trigger_kind: "external_pr_ingest").count }.by(1)
        .and have_enqueued_job(RunJob)

      expect(response).to have_http_status(:ok)
      expect(external_job.reload.state).to eq("queued")
      expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.retrying_pr_ingestion"))
    end

    it "rejects Jobs that are not external PR Jobs" do
      expect {
        post app_job_path("/retry_pr_ingestion"), as: :json
      }.not_to change { job.reload.workflows.count }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_run_commands.errors.external_pr_required"))
    end

    it "rejects when a workflow is already active for the Job" do
      attach_work_unit(
        Workflow.create!(job: external_job, trigger_kind: "external_pr_ingest", state: "queued"),
        job: external_job,
        kind: "external_pr_ingest",
        state: "queued"
      )

      expect {
        post app_external_job_path("/retry_pr_ingestion"), as: :json
      }.not_to change { external_job.reload.workflows.where(trigger_kind: "external_pr_ingest").count }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
    end
  end

  def finish_work_units_for(job)
    WorkUnit
      .joins(:work_unit_members)
      .where(work_unit_members: { job_id: job.id })
      .find_each { |unit| unit.mark_terminal!("succeeded") }
  end

  it "requires fresh confirmation for privileged retries even with a captured session" do
    user.update!(global_role: "user") if user.admin?
    run = job.initial_run
    run.start!
    run.fail!
    run.save!
    run.step.update_columns(kind: "break_glass_repair", state: "failed")
    workflow = run.step.workflow
    workflow.update_columns(trigger_kind: "break_glass_repair", state: "failed")
    workflow.set_artifact!("manual_agentic_run_github_access", true)
    workflow.set_artifact!("manual_agentic_run_github_destructive", true)
    ProviderSession.create!(resumable: run, provider: "codex", session_id: "repair-session", transcript_jsonl: "{}")
    expect(JobPolicy.new(user, job).manage_execution?).to be(true)
    expect(user).not_to be_admin
    expect(ManualAgenticRun::GithubAccess).not_to receive(:for)

    expect {
      post app_job_path("/resume"), params: { source_run_id: run.id, guidance: "Change the target branch" }, as: :json
    }.not_to change(Run, :count)
    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("repairs.availability.fresh_confirmation_required"))
    expect(Repairs::Availability.new(job).retry_step.reason_code).to eq("fresh_confirmation_required")

    [ "break_glass_repair", "manual_agentic_run" ].each do |kind|
      workflow.update_columns(trigger_kind: kind)
      result = RetryFailedStepEnqueuer.call(workflow:, parent_session_id: "repair-session")
      expect(result.reason_code).to eq("fresh_confirmation_required")
      expect(workflow.reload).to be_failed
    end
  end

  it "resumes a failed run using its captured agent session" do
    failed_run = job.initial_run
    failed_run.start!
    failed_run.fail!
    failed_run.save!
    failed_run.step.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 5.minutes.ago)
    failed_run.step.workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 5.minutes.ago)
    ProviderSession.create!(
      resumable: failed_run,
      provider: "codex",
      session_id: "uuid-deadbeef",
      transcript_jsonl: "{}\n"
    )
    workflow_count = job.reload.workflows.count

    expect {
      post app_job_path("/resume"),
        params: {
          source_run_id: failed_run.id, recovery_action: "answer_question",
          retry_context: "Use the PostgreSQL-compatible option."
        }, as: :json
    }.to have_enqueued_job(RunJob)

    expect(response).to have_http_status(:ok)
    expect(job.reload.workflows.count).to eq(workflow_count)
    run = Run.find(parse_body.dig("run", "id"))
    expect(run.parent_session_id).to eq("uuid-deadbeef")
    expect(run.prompt).to include("Use the PostgreSQL-compatible option.")
    expect(job.recovery_interventions.last).to have_attributes(
      action: "answer_question", guidance: "Use the PostgreSQL-compatible option."
    )
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.resume_enqueued"))
  end

  it "rejects an unsupported captured-session recovery action" do
    post app_job_path("/resume"),
      params: { source_run_id: job.initial_run.id, recovery_action: "run_branch" }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_run_commands.errors.unsupported_recovery_action"))
  end

  it "rejects resume when the source run has no captured session" do
    failed_run = job.initial_run
    failed_run.start!
    failed_run.fail!
    failed_run.save!

    expect {
      post app_job_path("/resume"), params: { source_run_id: failed_run.id }, as: :json
    }.not_to change { Workflow.count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end

  it "stops an active run without closing the job" do
    run = job.initial_run
    run.start!
    run.save!

    post app_job_path("/runs/#{run.id}/stop"), as: :json

    expect(response).to have_http_status(:ok)
    expect(run.reload).to be_cancelled
    expect(job.reload).to be_open
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.run_stopped"))
    expect(parse_body.dig("run", "state")).to eq("cancelled")
  end

  it "rejects stopping a terminal run" do
    run = job.initial_run
    run.start!
    run.succeed!
    run.save!

    post app_job_path("/runs/#{run.id}/stop"), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(run.reload).to be_succeeded
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_run_commands.errors.run_not_active"))
  end

  it "retries the failed step in a failed workflow" do
    workflow = job.workflows.last
    failed_step = workflow.steps.find_by!(kind: "summarize")
    failed_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "failed",
      started_at: 1.minute.ago,
      finished_at: Time.current
    )
    failed_step.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
    workflow.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)

    expect {
      post app_job_path("/workflows/#{workflow.id}/retry_step"), as: :json
    }.to change { failed_step.reload.runs.count }.by(1)
      .and have_enqueued_job(RunJob)

    new_run = failed_step.runs.order(:created_at).last
    expect(response).to have_http_status(:ok)
    expect(workflow.reload).to be_running
    expect(job.reload).to be_running
    expect(failed_step.reload).to be_queued
    expect(new_run.agent_provider).to eq(workflow.agent_provider)
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.retrying_step", step: "summarize", workflow: workflow.slug))
    expect(parse_body.dig("job", "state")).to eq("running")
  end

  it "carries operator guidance into the retried workflow's next repair round" do
    workflow = job.workflows.last
    failed_step = workflow.steps.find_by!(kind: "summarize")
    failed_step.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
    workflow.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)

    post app_job_path("/workflows/#{workflow.id}/retry_step"),
      params: { retry_context: "List GitMergeDrivers in the host surface." }, as: :json

    expect(response).to have_http_status(:ok)
    expect(workflow.reload.artifact("replay_context")).to include("Operator guidance", "List GitMergeDrivers in the host surface.")
  end

  it "forbids a repository writer from retrying a failed step on another user's job" do
    writer = Factories.user
    RepositoryMembership.create!(repository: repo, user: writer, role: "write")
    workflow = job.workflows.last
    failed_step = workflow.steps.find_by!(kind: "summarize")
    failed_step.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
    workflow.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
    sign_in_as(writer)

    expect {
      post app_job_path("/workflows/#{workflow.id}/retry_step"), as: :json
    }.not_to change { failed_step.reload.runs.count }

    expect(response).to have_http_status(:forbidden)
  end

  it "forbids a repository reader from retrying a failed step on another user's job" do
    reader = Factories.user
    RepositoryMembership.create!(repository: repo, user: reader, role: "read")
    workflow = job.workflows.last
    failed_step = workflow.steps.find_by!(kind: "summarize")
    failed_step.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
    workflow.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
    sign_in_as(reader)

    expect {
      post app_job_path("/workflows/#{workflow.id}/retry_step"), as: :json
    }.not_to change { failed_step.reload.runs.count }

    expect(response).to have_http_status(:forbidden)
  end


  it "returns a structured temporary conflict when a lock is acquired after page load" do
    workflow = job.workflows.last
    failed_step = workflow.steps.find_by!(kind: "summarize")
    failed_step.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
    workflow.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
    workflow.work_unit.mark_terminal!("failed")
    other_job = Factories.job_record(repository: repo, issue_number: 998)
    other = WorkUnits::Launcher.instantiate(kind: "initial", job: other_job)
    other.work_unit.update!(state: "running", started_at: Time.current)
    other.work_unit.work_unit_locks.create!(lock_key: "job:#{job.id}")

    post app_job_path("/workflows/#{workflow.id}/retry_step"), as: :json

    expect(response).to have_http_status(:conflict)
    expect(parse_body.fetch("error")).to include(
      "code" => "active_work_lock",
      "message" => include(other.slug),
      "blocker" => include(
        "reason_code" => "active_work_lock", "workflow_slug" => other.slug, "work_unit_id" => other.work_unit.id
      )
    )
  end

  it "refuses to retry a failed step once the workspace has been cleaned up" do
    workflow = job.workflows.last
    failed_step = workflow.steps.find_by!(kind: "summarize")
    failed_step.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
    workflow.update!(state: "failed", started_at: 1.minute.ago, finished_at: Time.current, cleaned_up_at: Time.current)

    post app_job_path("/workflows/#{workflow.id}/retry_step"), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(RetryFailedStepEnqueuer::WORKSPACE_CLEANED_UP_MESSAGE)
  end

  it "queues a push for a failed workflow with an intact workspace" do
    workflow = Workflow.create!(
      job: job,
      trigger_kind: "initial",
      agent_provider: job.agent_provider,
      state: "failed",
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago
    )

    expect {
      post app_job_path("/workflows/#{workflow.id}/push_commits"), as: :json
    }.to have_enqueued_job(PushPendingCommitsJob).with(workflow.id)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.pushing_commits"))
    expect(parse_body.dig("workflow", "id")).to eq(workflow.id)
  end

  it "discards stale branch output from a diverged workflow" do
    workflow = Workflow.create!(
      job: job,
      trigger_kind: "retry",
      agent_provider: job.agent_provider,
      state: "failed",
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago
    )
    workflow.set_artifact!("branch_divergence", {
      "branch" => "syrus/issue-42-#{job.id}",
      "remote_sha" => "remote-sha",
      "local_sha" => "local-sha"
    })
    job.update!(state: "failed", pr_number: 42)

    post app_job_path("/workflows/#{workflow.id}/discard_branch_output"), as: :json

    expect(response).to have_http_status(:ok)
    expect(workflow.reload.artifact("branch_divergence_recovery")).to include("action" => "discarded")
    expect(job.reload).to be_implemented
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.branch_output_discarded"))
    expect(parse_body.dig("workflow", "id")).to eq(workflow.id)
  end

  it "queues branch replacement from a diverged workflow" do
    workflow = Workflow.create!(
      job: job,
      trigger_kind: "retry",
      agent_provider: job.agent_provider,
      state: "failed",
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago
    )
    workflow.set_artifact!("branch_divergence", {
      "branch" => "syrus/issue-42-#{job.id}",
      "remote_sha" => "remote-sha",
      "local_sha" => "local-sha"
    })
    job.update!(state: "failed", pr_number: 42)

    expect {
      post app_job_path("/workflows/#{workflow.id}/force_push_branch"), as: :json
    }.to have_enqueued_job(BranchDivergenceRecoveryJob).with(workflow.id, user.id)

    expect(response).to have_http_status(:ok)
    expect(workflow.reload.artifact("branch_divergence_recovery_pending")).to include(
      "action" => "force_push",
      "user_id" => user.id
    )
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.replacing_pr_branch"))
    expect(parse_body.dig("workflow", "id")).to eq(workflow.id)
  end

  it "queues a diagnostic for an active run" do
    run = job.initial_run

    expect {
      post app_job_path("/runs/#{run.id}/diagnose"), as: :json
    }.to have_enqueued_job(DiagnoseRunJob).with(run.id)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_run_commands.notices.diagnostic_queued"))
    expect(parse_body.dig("run", "id")).to eq(run.id)
  end

  it "routes DiagnoseRunJob to the owning worker's resume queue when the worker is live" do
    run = job.initial_run
    run.workflow.update_column(:worker_storage_key, "storage-compute")
    ensure_solid_queue_test_tables!
    SolidQueue::Process.create!(
      hostname: "syrus-worker-compute",
      kind: "worker",
      last_heartbeat_at: Time.current,
      metadata: { "queues" => [ "resume-storage-compute", "runs" ] },
      name: "syrus-worker-compute:1",
      pid: 123,
      created_at: Time.current
    )

    expect {
      post app_job_path("/runs/#{run.id}/diagnose"), as: :json
    }.to have_enqueued_job(DiagnoseRunJob).with(run.id).on_queue("resume-storage-compute")

    expect(response).to have_http_status(:ok)
  end

  it "falls back to the control-plane queue for DiagnoseRunJob when the owning worker is not live" do
    run = job.initial_run
    run.workflow.update_column(:worker_hostname, "syrus-worker-dead")
    # No InstanceVersion created → InstanceVersion.worker_live? returns false

    expect {
      post app_job_path("/runs/#{run.id}/diagnose"), as: :json
    }.to have_enqueued_job(DiagnoseRunJob).with(run.id).on_queue("control_plane")

    expect(response).to have_http_status(:ok)
  end

  it "does not expose another user's job" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
    other_job = Factories.job_with_run(repository: other_repo, issue_number: 99)

    post "/api/v1/app/jobs/#{other_job.id}/poll_feedback", as: :json

    expect(response).to have_http_status(:not_found)
  end
end
