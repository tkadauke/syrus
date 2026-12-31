require "rails_helper"

RSpec.describe "App API job lifecycle commands", :ci_only, type: :request do
  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets", auto_merge_enabled: true) }
  let(:job) { Factories.job(repository: repo, issue_number: 42) }

  before { sign_in_as(user) unless RSpec.current_example.metadata[:skip_sign_in] }

  def parse_body = JSON.parse(response.body)
  def app_job_path(job_record, action) = "/api/v1/app/jobs/#{job_record.id}/#{action}"
  def approval_params(job_record) = { expected_revision: job_record.reload.entity_revision }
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

  def finish_work_units_for(job_record)
    job_record.runs.where(state: Run::ACTIVE_STATES).update_all(state: "succeeded", finished_at: Time.current)
    WorkUnit
      .joins(:work_unit_members)
      .where(work_unit_members: { job_id: job_record.id })
      .find_each { |unit| unit.mark_terminal!("succeeded") }
  end

  def make_restart_eligible(job_record)
    workflow = job_record.latest_workflow
    step = workflow.steps.order(:position).last
    step.update!(kind: "summarize", state: "failed", finished_at: 1.minute.ago)
    step.latest_run&.update!(state: "failed", finished_at: 1.minute.ago)
    workflow.update!(state: "failed", cleaned_up_at: Time.current, finished_at: 1.minute.ago)
    job_record.update!(state: "failed")
    finish_work_units_for(job_record)
  end

  it "starts an unstarted direct job" do
    direct = Factories.job_record(
      user: user,
      repository: repo,
      kind: "direct",
      issue_number: nil,
      issue_title: "Direct repair",
      issue_body: "Repair the forum."
    )

    expect {
      post app_job_path(direct, "start"), as: :json
    }.to change { direct.reload.runs.count }.from(0).to(1)
      .and have_enqueued_job(RunJob)

    expect(response).to have_http_status(:ok)
    expect(direct.workflows.last.work_unit).to be_present
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.initial_enqueued"))
    expect(parse_body.fetch("job")).not_to include("runs_count", "workflows_count")
    expect(parse_body).not_to have_key("actions")
    expect(parse_body.dig("paths", "job_path")).to eq(job_path(direct, tab: "workflows"))
  end

  it "does not preload historical workflows or runs for lifecycle responses" do
    job.initial_run.tap { |run| run.start!; run.succeed!; run.save! }
    job.update!(state: "failed")
    finish_work_units_for(job)
    3.times do
      workflow = Workflow.create!(job: job, trigger_kind: "retry", state: "failed")
      step = workflow.steps.create!(kind: "implement", position: 1, state: "failed")
      step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider, state: "failed")
    end

    queries = capture_sql do
      post app_job_path(job, "run_again"), as: :json
    end

    expect(response).to have_http_status(:ok)
    normalized_queries = queries.map { |sql| sql.squish }
    broad_workflow_preload = /SELECT\s+["`]?workflows["`]?\.\*\s+FROM\s+["`]?workflows["`]?\s+WHERE\s+["`]?workflows["`]?\.[ "`]?job_id["`]?\s*=\s*\?\z/i
    broad_run_preload = /SELECT\s+["`]?runs["`]?\.\*\s+FROM\s+["`]?runs["`]?\s+WHERE\s+["`]?runs["`]?\.[ "`]?job_id["`]?\s*=\s*\?\z/i

    expect(normalized_queries).not_to include(match(broad_workflow_preload))
    expect(normalized_queries).not_to include(match(broad_run_preload))
  end

  it "reports a blocked reason instead of a false success when the initial workflow is admission-blocked" do
    direct = Factories.job_record(
      user: user,
      repository: repo,
      kind: "direct",
      issue_number: nil,
      issue_title: "Direct repair",
      issue_body: "Repair the forum."
    )
    AppSetting.current.update!(workflow_admission_control_enabled: true, max_in_flight_workflows: 1)
    busy = Factories.job_record(user: user, repository: repo, state: "running", issue_number: 81)
    WorkUnits::Launcher.instantiate(kind: "initial", job: busy).update!(state: "running")

    expect {
      post app_job_path(direct, "start"), as: :json
    }.not_to change { direct.reload.runs.count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(
      I18n.t("api.job_lifecycle.start_blocked", reason: I18n.t("api.job_lifecycle.blocked_reasons.admission_control"))
    )
    blocked_workflow = direct.reload.workflows.where(trigger_kind: "initial").last
    expect(WorkUnits::StartBlock.for(blocked_workflow).reason).to eq("admission_control")
  end

  it "releases a backlogged direct job through normal initial admission" do
    direct = Factories.job(
      user: user,
      repository: repo,
      kind: "direct",
      state: "backlog",
      issue_number: nil,
      issue_title: "Planned repair",
      issue_body: "Repair the forum."
    )

    expect {
      post app_job_path(direct, "release_from_backlog"), as: :json
    }.to change { direct.reload.workflows.count }.from(0).to(1)
      .and change { direct.runs.count }.from(0).to(1)
      .and have_enqueued_job(RunJob)

    expect(response).to have_http_status(:ok)
    expect(direct).to be_queued
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.released_from_backlog"))
    expect(parse_body.fetch("job")).not_to include("runs_count", "workflows_count")
    expect(parse_body.dig("paths", "job_path")).to eq(job_path(direct, tab: "workflows"))
  end

  it "does not release a job that is not backlogged" do
    expect {
      post app_job_path(job, "release_from_backlog"), as: :json
    }.not_to change { job.reload.workflows.count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_lifecycle.release_backlog_only"))
  end

  it "localizes lifecycle validation messages to the signed-in user's locale" do
    user.update!(locale: "de")

    post app_job_path(job, "release_from_backlog"), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_lifecycle.release_backlog_only", locale: :de))
  end

  it "does not let a write-tier repository member release another owner's backlogged job" do
    writer = Factories.user
    RepositoryMembership.create!(repository: repo, user: writer, role: "write")
    prerequisite = Factories.job_record(user: user, repository: repo, issue_number: 50, state: "queued")
    direct = Factories.job_with_run(
      user: user,
      repository: repo,
      kind: "direct",
      state: "backlog",
      issue_number: nil,
      issue_title: "Blocked planned repair",
      issue_body: "Repair the forum."
    )
    JobDependency.create!(job: direct, depends_on_job: prerequisite, source: "manual")
    sign_in_as(writer)

    expect {
      post app_job_path(direct, "release_from_backlog"), as: :json
    }.not_to change { direct.reload.workflows.count }

    expect(response).to have_http_status(:forbidden)
    expect(direct).to be_backlog
  end

  it "releases a backlogged job to triage without creating work when triage checks have not passed" do
    direct = Factories.job(
      user: user,
      repository: repo,
      kind: "direct",
      state: "backlog",
      validity: "duplicate",
      issue_number: nil,
      issue_title: "Needs triage",
      issue_body: "Hold until triaged."
    )

    expect {
      post app_job_path(direct, "release_from_backlog"), as: :json
    }.to change { direct.reload.state }.from("backlog").to("triaging")
      .and change { direct.workflows.count }.by(0)
      .and change { direct.runs.count }.by(0)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.released_from_backlog"))
  end

  it "rejects release from backlog for read-tier repository members" do
    reader = Factories.user
    RepositoryMembership.create!(repository: repo, user: reader, role: "read")
    direct = Factories.job_with_run(
      user: user,
      repository: repo,
      kind: "direct",
      state: "backlog",
      issue_number: nil,
      issue_title: "Planned repair",
      issue_body: "Repair the forum."
    )
    sign_in_as(reader)

    post app_job_path(direct, "release_from_backlog"), as: :json

    expect(response).to have_http_status(:forbidden)
    expect(direct.reload).to be_backlog
  end

  it "cancels a backlogged job without creating a Workflow/Run and closes it with the cancelled reason" do
    direct = Factories.job(
      user: user,
      repository: repo,
      kind: "direct",
      state: "backlog",
      issue_number: nil,
      issue_title: "Planned repair",
      issue_body: "Repair the forum."
    )

    expect {
      post app_job_path(direct, "cancel"), as: :json
    }.not_to change { direct.reload.workflows.count }
    expect(direct.runs.count).to eq(0)

    expect(response).to have_http_status(:ok)
    expect(direct.reload).to be_closed
    expect(direct.closure_reason).to eq("cancelled")
    transition = StateTransition.for_subject(direct).where(to_state: "closed").recent.first
    expect(transition).to have_attributes(source: "operator", user_id: user.id)
    expect(transition.metadata).to include(
      "actor_type" => "human", "actor_id" => user.id, "via" => "UI", "closure_reason" => "cancelled"
    )
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.cancellation_requested"))
  end

  it "rejects cancel for a backlogged job from a read-tier repository member" do
    reader = Factories.user
    RepositoryMembership.create!(repository: repo, user: reader, role: "read")
    direct = Factories.job_with_run(
      user: user,
      repository: repo,
      kind: "direct",
      state: "backlog",
      issue_number: nil,
      issue_title: "Planned repair",
      issue_body: "Repair the forum."
    )
    sign_in_as(reader)

    post app_job_path(direct, "cancel"), as: :json

    expect(response).to have_http_status(:forbidden)
    expect(direct.reload).to be_backlog
  end

  it "moves early jobs with no runtime or PR back to backlog" do
    early = Factories.job_record(repository: repo, issue_number: 60, state: "needs_triage")

    post app_job_path(early, "move_to_backlog"), as: :json

    expect(response).to have_http_status(:ok)
    expect(early.reload).to be_backlog
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.moved_to_backlog"))
  end

  it "rejects moving post-PR jobs back to backlog" do
    implemented = Factories.job_record(repository: repo, issue_number: 61, state: "implemented", pr_number: 17)

    post app_job_path(implemented, "move_to_backlog"), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(implemented.reload).to be_implemented
  end

  it "rejects moving jobs with active runtime work back to backlog" do
    active = Factories.job_record(repository: repo, issue_number: 62, state: "queued")
    workflow = Workflow.create!(job: active, trigger_kind: "initial", state: "running")
    attach_work_unit(workflow, member_jobs: [ active ], state: "running")

    post app_job_path(active, "move_to_backlog"), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(active.reload).to be_queued
  end

  # A Job the classifier could not place waits on a person, not on Syrus.
  # Before these, `classifier_uncertain` had no exit at all: the classifier
  # refused to re-run, the reconciler did not see it, and nothing surfaced it.
  describe "triage decisions" do
    let(:uncertain) do
      Factories.job_record(repository: repo, issue_number: 70).tap do |record|
        record.update_columns(state: "triaging", triaging_reason: "classifier_uncertain",
                              triaging_uncertainty_reason: "invalid JSON: expected an object")
      end
    end
    let(:proposed) do
      Factories.job_record(repository: repo, issue_number: nil, kind: "direct", state: "triaging", triaging_reason: "proposed_job")
    end
    let(:placement_confirmation) do
      Factories.job_record(repository: repo, issue_number: 72).tap do |record|
        record.update_columns(
          state: "triaging",
          triaging_reason: "placement_confirmation",
          placement_recommendation_status: "pending",
          placement_recommendation: {
            "profile" => "macos_desktop",
            "label" => "macOS desktop",
            "capabilities" => { "os" => [ "macos" ] },
            "explanation" => "The desktop build must run on macOS.",
            "provenance" => "ingestion_classifier"
          }
        )
      end
    end

    it "queues the job for work when accepted" do
      post app_job_path(uncertain, "accept_triage"), as: :json

      expect(response).to have_http_status(:ok)
      expect(uncertain.reload).to be_queued
      expect(uncertain.triaging_uncertainty_reason).to be_nil
    end

    it "queues an investigation-proposed job when accepted without reclassifying it" do
      post app_job_path(proposed, "accept_triage"), as: :json

      expect(response).to have_http_status(:ok)
      expect(proposed.reload).to be_queued
      expect(proposed.triaging_reason).to eq("proposed_job")
      expect(proposed.workflows).to be_present
    end

    it "requires an explicit placement decision" do
      post app_job_path(placement_confirmation, "accept_triage"), as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(placement_confirmation.reload).to be_triaging
      expect(placement_confirmation.workflows).to be_empty
    end

    it "accepts the suggested placement atomically before creating the workflow" do
      post app_job_path(placement_confirmation, "accept_triage"), params: { placement_decision: "suggested" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(placement_confirmation.reload).to be_queued
      expect(placement_confirmation).to have_attributes(
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "operator_confirmed",
        placement_recommendation_status: "accepted"
      )
      expect(placement_confirmation.latest_workflow.planned_execution_capabilities).to eq("os" => [ "macos" ])
    end

    it "rejects the recommendation but accepts the job using Linux" do
      post app_job_path(placement_confirmation, "accept_triage"), params: { placement_decision: "linux" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(placement_confirmation.reload).to be_queued
      expect(placement_confirmation).to have_attributes(
        planned_execution_capabilities: { "os" => [ "linux" ] },
        planned_execution_source: "operator_confirmed",
        placement_recommendation_status: "rejected"
      )
    end

    it "keeps Reject as job cancellation for placement confirmation" do
      post app_job_path(placement_confirmation, "reject_triage"), as: :json

      expect(response).to have_http_status(:ok)
      expect(placement_confirmation.reload).to be_closed
      expect(placement_confirmation.closure_reason).to eq("cancelled")
      expect(placement_confirmation.placement_recommendation_status).to eq("pending")
    end

    # `cancelled`, not one of the successful reasons: rejecting an unclear
    # request delivers nothing, and filing it as a success would corrupt the
    # attribution closure reasons exist to keep honest.
    it "closes the job as cancelled when rejected" do
      post app_job_path(uncertain, "reject_triage"), as: :json

      expect(response).to have_http_status(:ok)
      expect(uncertain.reload).to be_closed
      expect(uncertain.closure_reason).to eq("cancelled")
      transition = StateTransition.for_subject(uncertain).where(to_state: "closed").recent.first
      expect(transition).to have_attributes(source: "operator", user_id: user.id)
      expect(transition.metadata).to include(
        "actor_type" => "human", "actor_id" => user.id, "via" => "UI", "closure_reason" => "cancelled"
      )
    end

    it "closes an investigation-proposed job as cancelled when rejected" do
      post app_job_path(proposed, "reject_triage"), as: :json

      expect(response).to have_http_status(:ok)
      expect(proposed.reload).to be_closed
      expect(proposed.closure_reason).to eq("cancelled")
    end

    it "refuses either decision for a job that is not awaiting triage" do
      post app_job_path(job, "accept_triage"), as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end

    # Parking an unclassified Job in the backlog moves it from one place
    # nothing acts on to another; Accept or Reject is the real decision.
    it "does not offer Move to backlog while a job is in triage" do
      payload = App::JobDetailPayload.new(job: uncertain, user: user).payload

      expect(payload[:actions][:can_move_to_backlog]).to be_falsey
      expect(payload[:actions][:can_accept_triage]).to be(true)
      expect(payload[:actions][:can_reject_triage]).to be(true)
    end

    it "offers Accept and Reject for investigation-proposed jobs" do
      payload = App::JobDetailPayload.new(job: proposed, user: user).payload

      expect(payload[:actions][:can_accept_triage]).to be(true)
      expect(payload[:actions][:can_reject_triage]).to be(true)
    end
  end

  it "retries a completed job" do
    job.initial_run.tap { |run| run.start!; run.succeed!; run.save! }
    finish_work_units_for(job)
    source_workflow = job.latest_workflow

    expect {
      post app_job_path(job, "run_again"), params: { retry_context: "Try the marble route." }, as: :json
    }.to change { job.reload.workflows.where(trigger_kind: "retry").count }.by(1)
      .and change(RecoveryIntervention, :count).by(1)
      .and have_enqueued_job(RunJob)

    workflow = job.workflows.where(trigger_kind: "retry").last
    expect(response).to have_http_status(:ok)
    expect(workflow.artifacts["replay_context"]).to eq("Try the marble route.")
    expect(RecoveryIntervention.last).to have_attributes(
      job:, source_workflow:, resulting_workflow: workflow,
      actor_type: "operator", actor_id: user.id, origin: "job_page",
      action: "rerun_check", recovery_mode: "auto", guidance: "Try the marble route."
    )
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.retry_enqueued"))
    expect(parse_body.dig("paths", "job_path")).to eq(job_path(job, tab: "workflows"))
  end

  it "runs the displayed implementation retry as a fresh retry workflow" do
    user.update!(claude_oauth_token: "claude-token", codex_auth_mode: "api_key", codex_api_key: "sk-test")
    job.update!(agent_provider: "claude", state: "failed")
    job.initial_run.update!(agent_provider: "claude", state: "failed", finished_at: 3.minutes.ago)
    job.latest_workflow.update!(state: "failed", started_at: 4.minutes.ago, finished_at: 3.minutes.ago)
    finish_work_units_for(job)
    maintenance = Workflow.create!(
      job: job,
      trigger_kind: "rebase",
      agent_provider: "claude",
      state: "failed",
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago
    )
    maintenance.steps.create!(kind: "force_push", position: 1, state: "failed", finished_at: 1.minute.ago)

    retry_count = job.workflows.where(trigger_kind: "retry").count
    post app_job_path(job, "retry_implementation"), params: {
      agent_provider: "codex",
      retry_context: "Start again from the healed base."
    }, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(job.reload.workflows.where(trigger_kind: "retry").count).to eq(retry_count + 1)
    expect(enqueued_jobs.map { |entry| entry[:job] }).to include(RunJob)
    workflow = job.workflows.where(trigger_kind: "retry").last
    expect(workflow.agent_provider).to eq("codex")
    expect(workflow.artifacts).to include(
      RebaseTarget::BASE_BRANCH_ARTIFACT => job.effective_base_branch,
      "skip_existing_branch_checkout" => true,
      "implementation_retry" => true,
      "replay_context" => "Start again from the healed base."
    )
  end

  # Regression: when the agent reported it could not proceed, the primary
  # workflow blocked while its WorkUnit kept holding the Job lock. Retry,
  # retry-from-step, resume, restart and dismiss all refused, leaving only
  # cancelling the whole Job.
  it "retries implementation out of a primary workflow the agent blocked" do
    job.update!(state: "running")
    blocked_workflow = job.latest_workflow
    blocked_workflow.update!(state: "running", started_at: 5.minutes.ago)
    blocked_workflow.steps.update_all(state: "succeeded")
    unit = blocked_workflow.work_unit || attach_work_unit(blocked_workflow)
    unit.update!(state: "running")
    blocked_workflow.artifacts = blocked_workflow.artifacts.to_h.merge(
      "cannot_proceed" => { "reason" => "The grader needs a higher timeout." }
    )
    blocked_workflow.block!
    blocked_workflow.save!
    expect(unit.reload.state).to eq("blocked")
    expect(job.reload.needs_attention_reason).to eq("agent_cannot_proceed")

    get "/api/v1/app/jobs/#{job.id}", as: :json
    expect(parse_body.dig("actions", "can_retry")).to be(true)

    expect {
      post app_job_path(job, "retry_implementation"), as: :json
    }.to change { job.reload.workflows.where(trigger_kind: "retry").count }.by(1)

    expect(response).to have_http_status(:ok), response.body
    expect(blocked_workflow.reload.state).to eq("cancelled")
    expect(blocked_workflow.artifact("cancelled_reason")).to eq(RetryJobs::Modes::Implementation::AGENT_BLOCKED_RETIRED_REASON)
    expect(unit.reload.state).not_to eq("blocked")
    expect(job.reload.needs_attention?).to be(false)
    expect(job.workflows.where(trigger_kind: "retry").last.artifact("retry_source_workflow_id")).to eq(blocked_workflow.id)
  end

  it "executes the fresh implementation retry advertised for workspace recovery failure" do
    job.update!(state: "failed")
    run = job.initial_run
    step = run.step
    run.update!(state: "failed", agent_outcome: "workspace_recovery_failed", finished_at: 1.minute.ago)
    step.update!(kind: "adversarial_review", state: "failed", finished_at: 1.minute.ago)
    job.latest_workflow.update!(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    classification = run.run_failure_classification || run.build_run_failure_classification
    classification.update!(
      classification: "workspace_recovery_failed",
      retryable: true,
      confidence: 1.0,
      reason: "workspace could not be reconstructed",
      classified_at: Time.current
    )
    finish_work_units_for(job)

    expect {
      post app_job_path(job, "retry_implementation"), as: :json
    }.to change { job.reload.workflows.where(trigger_kind: "retry").count }.by(1)
      .and have_enqueued_job(RunJob)

    expect(response).to have_http_status(:ok), response.body
    expect(parse_body).not_to have_key("error")
  end

  it "records retry-from-current-PR as the selected recovery on a diverged source workflow" do
    job.initial_run.tap { |run| run.start!; run.fail!; run.save! }
    source = job.latest_workflow
    source.update!(state: "failed", finished_at: 1.minute.ago)
    source.set_artifact!("branch_divergence", {
      "branch" => job.branch_name,
      "remote_sha" => "remote-sha",
      "local_sha" => "local-sha"
    })
    job.update!(state: "failed", pr_number: 42)
    finish_work_units_for(job)

    expect {
      post app_job_path(job, "run_again"), params: { branch_divergence_workflow_id: source.id }, as: :json
    }.to change { job.reload.workflows.where(trigger_kind: "retry").count }.by(1)
      .and have_enqueued_job(RunJob)

    retry_workflow = job.workflows.where(trigger_kind: "retry").last
    expect(response).to have_http_status(:ok)
    expect(source.reload.artifact("branch_divergence_recovery")).to include(
      "action" => "superseded_by_current_pr_branch",
      "user_id" => user.id
    )
    expect(RecoveryIntervention.last).to have_attributes(
      source_workflow: source, resulting_workflow: retry_workflow,
      actor_type: "operator", actor_id: user.id, origin: "job_page"
    )
    expect(retry_workflow.reload).to be_queued
    expect(retry_workflow.work_unit.reload).to be_queued
    expect(retry_workflow.artifact("branch_divergence")).to be_nil
    expect(retry_workflow.artifact("branch_divergence_recovery")).to be_nil
  end

  it "rolls back run-again when the branch-divergence choice is refused" do
    job.latest_workflow.update!(state: "failed", finished_at: 1.minute.ago)
    job.update!(state: "failed")
    finish_work_units_for(job)
    source = job.latest_workflow
    source.set_artifact!("branch_divergence", { "remote_sha" => "remote", "local_sha" => "local" })
    # A choice resolved before the request is skipped. Simulate a concurrent
    # resolution between checking the choice and applying it.
    allow(BranchDivergenceRecovery).to receive(:retry_from_current_pr_branch!).and_wrap_original do |apply, **args|
      BranchDivergenceRecovery.discard!(workflow: args.fetch(:workflow), user: user)
      apply.call(**args)
    end

    workflow_count = job.workflows.count
    intervention_count = RecoveryIntervention.count
    expect {
      post app_job_path(job, "run_again"), params: { branch_divergence_workflow_id: source.id }, as: :json
    }.not_to change { job.reload.workflows.count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("repair_unavailable")
    expect(job.reload.workflows.count).to eq(workflow_count)
    expect(RecoveryIntervention.count).to eq(intervention_count)
  end

  it "retries a completed job with another configured agent provider" do
    user.update!(claude_oauth_token: "claude-token", codex_auth_mode: "api_key", codex_api_key: "sk-test")
    job.update!(agent_provider: "claude")
    job.initial_run.tap { |run| run.update!(agent_provider: "claude"); run.start!; run.succeed!; run.save! }
    job.latest_workflow.update!(state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    finish_work_units_for(job)

    expect {
      post app_job_path(job, "run_again"), params: { agent_provider: "codex" }, as: :json
    }.to change { job.reload.workflows.where(trigger_kind: "retry").count }.by(1)
      .and have_enqueued_job(RunJob)

    workflow = job.workflows.where(trigger_kind: "retry").last
    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.retry_enqueued_with_provider", provider: "Codex"))
    expect(job.reload.agent_provider).to eq("claude")
    expect(job.job_provider_setting).to eq("default")
    expect(workflow.agent_provider).to eq("codex")
    expect(workflow.first_step.runs.last.agent_provider).to eq("codex")
  end

  it "retries a completed job with bearer token auth when forgery protection is enabled", :skip_sign_in do
    token = user.generate_api_token!
    job.initial_run.tap { |run| run.start!; run.succeed!; run.save! }
    finish_work_units_for(job)

    previous_forgery_protection = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true
    expect {
      post app_job_path(job, "run_again"), headers: { "Authorization" => "Bearer #{token}" }
    }.to change { job.reload.workflows.where(trigger_kind: "retry").count }.by(1)
      .and have_enqueued_job(RunJob)
  ensure
    ActionController::Base.allow_forgery_protection = previous_forgery_protection
  end

  it "restarts a job with a replacement job" do
    job.initial_run.tap { |run| run.start!; run.succeed!; run.save! }
    make_restart_eligible(job)
    original_id = job.id
    source_workflow = job.latest_workflow

    expect {
      post app_job_path(job, "restart"), as: :json
    }.to change(Job, :count).by(1)
      .and change(RecoveryIntervention, :count).by(1)
      .and have_enqueued_job(RunJob)

    new_job = Job.where(repository_id: repo.id, issue_number: 42).order(:created_at).last
    expect(response).to have_http_status(:created)
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("superseded")
    transition = StateTransition.for_subject(job).where(to_state: "closed").recent.first
    expect(transition.metadata["closure_references"]).to eq([ { "type" => "job", "id" => new_job.id } ])
    expect(new_job.id).not_to eq(original_id)
    expect(parse_body.dig("job", "id")).to eq(new_job.id)
    expect(parse_body.dig("old_job", "id")).to eq(original_id)
    expect(parse_body["redirect_to"]).to eq(job_path(new_job))
    expect(RecoveryIntervention.last).to have_attributes(
      job:, source_workflow:, resulting_workflow: new_job.latest_workflow,
      resulting_step: new_job.latest_workflow.first_step,
      resulting_run: new_job.latest_workflow.first_step.latest_run,
      actor_type: "operator", actor_id: user.id, origin: "job_page",
      action: "restart", recovery_mode: "restart"
    )
    # The response names the replacement job, so the frontend must key its
    # cache merge off this id rather than assuming it matches the request.
    expect(parse_body).not_to have_key("actions")
  end

  it "refuses restart when another repair remains available" do
    job.update!(state: "failed")
    job.latest_workflow.update!(state: "failed", finished_at: 1.minute.ago)
    job.latest_workflow.steps.last.update!(state: "failed", finished_at: 1.minute.ago)
    finish_work_units_for(job)

    expect {
      post app_job_path(job, "restart"), as: :json
    }.not_to change(Job, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("repair_unavailable")
  end

  it "restarts a direct job preserving kind, title, body, and agent_provider" do
    direct = Factories.job(
      user: user,
      repository: repo,
      kind: "direct",
      issue_number: nil,
      issue_title: "Tighten the bolts",
      issue_body: "Please tighten all the bolts.",
      agent_provider: "claude"
    )
    make_restart_eligible(direct)

    expect {
      post app_job_path(direct, "restart"), as: :json
    }.to change(Job, :count).by(1)
      .and have_enqueued_job(RunJob)

    expect(response).to have_http_status(:created)
    expect(direct.reload).to be_closed
    expect(direct.closure_reason).to eq("superseded")

    new_job = Job.order(:created_at).last
    expect(new_job.kind).to eq("direct")
    expect(new_job.issue_title).to eq("Tighten the bolts")
    expect(new_job.issue_body).to eq("Please tighten all the bolts.")
    expect(new_job.agent_provider).to eq("claude")
    expect(new_job.issue_number).to be_nil
  end

  it "restarts a direct investigation job preserving investigation routing, planned execution, and dependencies" do
    planned_capabilities = { "os" => [ "macos" ] }
    direct = Factories.job(
      user: user,
      repository: repo,
      kind: "direct",
      issue_number: nil,
      issue_title: "Investigate the native smoke test",
      issue_body: "Find out why the native smoke test failed.",
      investigation: true,
      agent_provider: "codex",
      job_provider_setting: "codex",
      model: "gpt-5-codex",
      effort_level: "high",
      target_branch: "native-smoke",
      delivery_track: "native",
      planned_execution_project_label: "iOS",
      planned_execution_target_label: "//ios:smoke",
      planned_execution_capabilities: planned_capabilities,
      planned_execution_source: "explicit"
    )
    make_restart_eligible(direct)
    dependent = Factories.job(repository: repo, issue_number: 43)
    dependency = dependent.dependencies.create!(depends_on_job: direct, source: "manual")
    original_id = direct.id

    expect {
      post app_job_path(direct, "restart"), as: :json
    }.to change(Job, :count).by(1)

    new_job = Job.order(:created_at).last
    workflow = new_job.workflows.order(:created_at).last
    expected_requirement = {
      "project_label" => "iOS",
      "target_label" => "//ios:smoke",
      "capabilities" => planned_capabilities,
      "source" => "explicit"
    }

    expect(response).to have_http_status(:created)
    expect(direct.reload).to be_closed
    expect(direct.closure_reason).to eq("superseded")
    expect(new_job.id).not_to eq(original_id)
    expect(new_job).to be_investigation
    expect(new_job.agent_provider).to eq("codex")
    expect(new_job.job_provider_setting).to eq("codex")
    expect(new_job.model).to eq("gpt-5-codex")
    expect(new_job.effort_level).to eq("high")
    expect(new_job.issue_title).to eq("Investigate the native smoke test")
    expect(new_job.issue_body).to eq("Find out why the native smoke test failed.")
    expect(new_job.target_branch).to eq("native-smoke")
    expect(new_job.delivery_track).to eq("native")
    expect(new_job.planned_execution_project_label).to eq("iOS")
    expect(new_job.planned_execution_target_label).to eq("//ios:smoke")
    expect(new_job.planned_execution_capabilities).to eq(planned_capabilities)
    expect(new_job.planned_execution_source).to eq("explicit")
    expect(new_job.planned_execution_json).to eq(expected_requirement)
    expect(workflow.trigger_kind).to eq("investigation")
    expect(workflow.planned_execution_project_label).to eq("iOS")
    expect(workflow.planned_execution_target_label).to eq("//ios:smoke")
    expect(workflow.planned_execution_capabilities).to eq(planned_capabilities)
    expect(workflow.planned_execution_source).to eq("explicit")
    expect(workflow.planned_execution_json).to eq(expected_requirement)
    expect(workflow.steps.order(:position).pluck(:kind)).to eq(%w[prepare investigate submit_report])
    expect(workflow.steps.pluck(:kind)).not_to include("implement")
    expect(dependency.reload.depends_on_job_id).to eq(new_job.id)
  end

  it "preserves epic membership when restarting an issue-kind job that belongs to an epic" do
    epic = Factories.epic(user: user, repository: repo)
    job.update!(epic: epic)
    job.initial_run.tap { |run| run.start!; run.succeed!; run.save! }
    make_restart_eligible(job)

    expect {
      post app_job_path(job, "restart"), as: :json
    }.to change(Job, :count).by(1)

    new_job = Job.where(repository_id: repo.id, issue_number: 42).order(:created_at).last
    expect(response).to have_http_status(:created)
    expect(new_job.epic_id).to eq(epic.id)
  end

  it "rewires dependent job dependencies to point at the replacement job when restarted" do
    dependent = Factories.job(repository: repo, issue_number: 43)
    dependency = dependent.dependencies.create!(depends_on_job: job, source: "manual")
    job.initial_run.tap { |run| run.start!; run.succeed!; run.save! }
    make_restart_eligible(job)

    expect {
      post app_job_path(job, "restart"), as: :json
    }.to change(Job, :count).by(1)

    new_job = Job.where(repository_id: repo.id, issue_number: 42).order(:created_at).last
    expect(response).to have_http_status(:created)
    expect(dependency.reload.depends_on_job_id).to eq(new_job.id)
  end

  it "rolls back the original job close when replacement creation fails" do
    # Corrupt the kind via update_columns (bypasses validations) so the replacement
    # job creation fails with RecordInvalid, exercising the transaction rollback path.
    job.update_columns(kind: "invalid_kind")

    post app_job_path(job, "restart"), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(job.reload).to be_open
  end

  it "cancels active runs and closes the job" do
    run = job.initial_run
    run.start!
    run.save!

    post app_job_path(job, "cancel"), as: :json

    expect(response).to have_http_status(:ok)
    expect(run.reload).to be_cancelled
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("cancelled")
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.cancellation_requested"))
    expect(parse_body.dig("job", "state")).to eq("closed")
  end

  it "stops landing without closing the job" do
    job.update!(state: "implemented")
    job.approve!(via: "operator")
    job.start_landing!
    job.save!

    workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running", started_at: 5.minutes.ago)
    attach_work_unit(workflow)

    post app_job_path(job, "stop_landing"), as: :json

    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_implemented
    expect(job).to be_open
    expect(workflow.reload).to be_cancelled
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.landing_stopped"))
    expect(parse_body.dig("job", "state")).to eq("implemented")
  end

  it "rejects stop_landing when the job is not landing" do
    job.update!(state: "implemented")

    post app_job_path(job, "stop_landing"), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(job.reload).to be_implemented
  end

  it "approves and unapproves an implemented job (self policy — owner is user)" do
    job.update!(state: "implemented")
    job.initial_run.update_columns(state: "succeeded")
    finish_work_units_for(job)

    post app_job_path(job, "approve"), params: approval_params(job), as: :json

    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_approved
    expect(job.approved_via).to eq("operator")
    expect(job.approved_by_user).to eq(user)
    expect(parse_body["message"]).to include(I18n.t("api.job_lifecycle.approved"), I18n.t("api.job_lifecycle.approval_follow_up"))
    expect(parse_body.dig("job", "approved_by_user_id")).to eq(user.id)
    expect(job.job_approvals.where(user: user).count).to eq(1)
    expect(parse_body).not_to have_key("actions")

    post app_job_path(job, "unapprove"), as: :json

    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_implemented
    expect(job.approved_at).to be_nil
    expect(job.approved_via).to be_nil
    expect(job.approval_withdrawn_at).to be_present
    expect(job.job_approvals.where(user: user).count).to eq(1)
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.unapproved"))
    expect(parse_body).not_to have_key("actions")

    post app_job_path(job, "approve"), params: approval_params(job), as: :json

    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_approved
    expect(job.approval_withdrawn_at).to be_nil
  end

  it "returns a truthful retryable response instead of a raw 500 on approval lock contention" do
    job.update!(state: "implemented")
    finish_work_units_for(job)
    allow(JobApproval.connection).to receive(:exec_insert).and_wrap_original do |insert, sql, *args, **kwargs|
      raise ActiveRecord::LockWaitTimeout if sql.to_s.include?("job_approvals")

      insert.call(sql, *args, **kwargs)
    end

    post app_job_path(job, "approve"), params: approval_params(job), as: :json

    expect(response).to have_http_status(:service_unavailable)
    expect(parse_body).to include(
      "error" => include(
        "code" => "approval_retryable",
        "message" => I18n.t("api.job_lifecycle.approval_retryable")
      )
    )
  end

  it "refuses an approval for a revision the Job has moved past" do
    job.update!(state: "implemented")
    finish_work_units_for(job)
    stale_revision = job.entity_revision
    job.update!(branch_name: "moved-after-review")

    post app_job_path(job, "approve"), params: { expected_revision: stale_revision }, as: :json

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error")).to include(
      "code" => "approval_revision_mismatch",
      "message" => I18n.t("api.base.approval_job_changed")
    )
    expect(job.reload).to be_implemented
  end

  it "requires the revision reviewed by the operator" do
    job.update!(state: "implemented")
    finish_work_units_for(job)

    post app_job_path(job, "approve"), as: :json

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error")).to include(
      "code" => "expected_revision_required",
      "message" => I18n.t("api.base.approval_job_changed")
    )
    expect(job.reload).to be_implemented
  end

  it "accepts a stale retry when that user's approval already committed" do
    job.update!(state: "implemented")
    finish_work_units_for(job)
    stale_revision = job.entity_revision

    post app_job_path(job, "approve"), params: { expected_revision: stale_revision }, as: :json
    expect(response).to have_http_status(:ok)

    post app_job_path(job, "approve"), params: { expected_revision: stale_revision }, as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("message")).to eq(I18n.t("api.job_lifecycle.approval_already_applied"))
    expect(job.job_approvals.where(user:).count).to eq(1)
  end

  it "closes an implemented investigation job as reviewed" do
    investigation_job = Factories.job_record(
      repository: repo, issue_number: nil, kind: "direct", investigation: true, state: "implemented"
    )

    post app_job_path(investigation_job, "close_investigation"), as: :json

    expect(response).to have_http_status(:ok)
    expect(investigation_job.reload).to be_closed
    expect(investigation_job.closure_reason).to eq("investigation_reported")
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.investigation_closed"))
  end

  it "rejects close_investigation for a non-investigation implemented job" do
    job.update!(state: "implemented")

    post app_job_path(job, "close_investigation"), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(job.reload).to be_implemented
  end

  it "rejects close_investigation for an investigation job that hasn't reached implemented yet" do
    investigation_job = Factories.job_record(
      repository: repo, issue_number: nil, kind: "direct", investigation: true, state: "running"
    )

    post app_job_path(investigation_job, "close_investigation"), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(investigation_job.reload).to be_running
  end

  it "approves an implemented job while automatic visual diff work is active and cancels the obsolete visual diff" do
    job.update!(state: "implemented")
    job.initial_run.update_columns(state: "succeeded")
    finish_work_units_for(job)
    visual_diff = Workflow.create!(
      job: job,
      trigger_kind: "visual_diff",
      state: "queued",
      artifacts: { "visual_diff_source" => VisualDiffSubmission::AUTOMATIC_SOURCE }
    )
    visual_unit = attach_work_unit(visual_diff, kind: "visual_diff", state: "queued")

    post app_job_path(job, "approve"), params: approval_params(job), as: :json

    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_approved
    expect(visual_diff.reload).to be_cancelled
    expect(visual_diff.artifact("cancelled_reason")).to eq("visual_diff_obsolete")
    expect(visual_unit.reload).to be_cancelled
    expect(visual_unit.preemption_reason).to eq("visual_diff_obsolete")
    expect(parse_body).not_to have_key("actions")
  end

  it "approves an implemented job while a stack rebase is running" do
    job.update!(state: "implemented")
    job.initial_run.update_columns(state: "succeeded")
    finish_work_units_for(job)
    stack_rebase = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: job)

    stack_rebase.start!
    post app_job_path(job, "approve"), params: approval_params(job), as: :json

    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_approved
    expect(stack_rebase.reload).to be_running
    expect(stack_rebase.work_unit.reload).to be_running
  end

  it "approves while normal runtime work is active" do
    job.update!(state: "implemented")
    job.initial_run.update_columns(state: "succeeded")
    finish_work_units_for(job)
    retry_workflow = Workflow.create!(job: job, trigger_kind: "retry", state: "queued")
    attach_work_unit(retry_workflow, kind: "retry", state: "queued")

    post app_job_path(job, "approve"), params: approval_params(job), as: :json

    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_approved
    expect(job.job_approvals.where(user: user)).to exist
  end

  it "records an approval vote without transitioning when policy is not yet satisfied (two_person)" do
    repo.update!(review_policy: "two_person")
    job.update!(state: "implemented", owner_user_id: user.id)
    finish_work_units_for(job)

    post app_job_path(job, "approve"), params: approval_params(job), as: :json

    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_implemented
    expect(job.job_approvals.where(user: user).count).to eq(1)
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.approval_recorded"))
  end

  it "approves an implemented job with bearer token auth", :skip_sign_in do
    token = user.generate_api_token!
    job.update!(state: "implemented")
    finish_work_units_for(job)

    post app_job_path(job, "approve"), params: approval_params(job), headers: { "Authorization" => "Bearer #{token}" }, as: :json

    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_approved
    expect(job.approved_by_user).to eq(user)
    expect(parse_body["message"]).to include(I18n.t("api.job_lifecycle.approved"), I18n.t("api.job_lifecycle.approval_follow_up"))
  end

  it "reapproves a landing failure and dispatches landing right after the response" do
    repo.update!(approval_propagates_to_github: false)
    job.update!(
      state: "implemented",
      pr_number: 7,
      branch_name: "syrus/issue-42",
      github_mergeable_state: "clean",
      mergeability_checked_at: Time.current,
      landing_failure_reason: "auto_merge: PR mergeable_state is \"dirty\" and rebase cap reached"
    )
    job.latest_workflow.update!(state: "succeeded")
    job.initial_run.update_columns(state: "succeeded")
    finish_work_units_for(job)

    post app_job_path(job, "approve"), params: approval_params(job), as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("job", "state")).to eq("approved")
    expect(parse_body["message"]).to include(I18n.t("api.job_lifecycle.approved"), I18n.t("api.job_lifecycle.approval_follow_up"))
    expect(job.reload.landing_failure_reason).to be_nil

    expect { perform_enqueued_jobs(only: ApprovalFollowUpJob) }
      .to change { job.reload.workflows.where(trigger_kind: "auto_merge").count }.by(1)
      .and have_enqueued_job(RunJob)
    expect(job.reload).to be_landing
  end

  it "rejects approval when auto-merge is disabled" do
    repo.update!(auto_merge_enabled: false)
    job.update!(state: "implemented")

    post app_job_path(job, "approve"), params: approval_params(job), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(job.reload).to be_implemented
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_lifecycle.auto_merge_disabled", slug: repo.slug))
  end

  it "reopens a closed job" do
    job.close_with_reason!("cancelled")

    post app_job_path(job, "reopen"), as: :json

    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_open
    expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.reopened"))
    expect(parse_body.dig("job", "state")).to eq(job.state)
  end

  describe "local mode lifecycle" do
    let(:chat) { ChatSession.create!(user: user, mode: "local") }

    before { Feature.find_or_initialize_by(slug: "local_mode").update!(category: "Labs", name: "Local Mode", enabled: true) }

    it "opens an implemented job in local mode and links it to the chat" do
      implemented = Factories.job_record(repository: repo, state: "implemented", branch_name: "syrus/widget")

      post app_job_path(implemented, "open_in_local_mode"), params: { chat_id: chat.id }, as: :json

      expect(response).to have_http_status(:ok)
      expect(implemented.reload).to be_coding
      expect(implemented.linked_chat_id).to eq(chat.id)
      expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.local_mode_opened"))
    end

    it "falls back to the most recent local mode chat when chat_id is omitted" do
      implemented = Factories.job_record(repository: repo, state: "implemented", branch_name: "syrus/widget")
      chat # ensure it exists

      post app_job_path(implemented, "open_in_local_mode"), as: :json

      expect(response).to have_http_status(:ok)
      expect(implemented.reload.linked_chat_id).to eq(chat.id)
    end

    it "returns 422 when no local mode chat exists" do
      implemented = Factories.job_record(repository: repo, state: "implemented")

      post app_job_path(implemented, "open_in_local_mode"), as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_lifecycle.local_mode_chat_missing"))
    end

    it "returns 422 when the job is not implemented or approved" do
      running = Factories.job_record(repository: repo, state: "running")

      post app_job_path(running, "open_in_local_mode"), params: { chat_id: chat.id }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "cancels local mode for a taken-over job (has pr) returning it to implemented" do
      coding = Factories.job_record(repository: repo, state: "implemented", pr_number: 42)
      coding.update_columns(state: "coding", linked_chat_id: chat.id)

      post app_job_path(coding, "cancel_local_mode"), as: :json

      expect(response).to have_http_status(:ok)
      expect(coding.reload).to be_implemented
      expect(coding.linked_chat_id).to be_nil
    end

    it "closes a new coding job (no pr) when cancelling local mode" do
      coding = Factories.job_record(repository: repo, state: "running", kind: "direct", issue_number: nil)
      coding.update_columns(state: "coding", linked_chat_id: chat.id, pr_number: nil)

      post app_job_path(coding, "cancel_local_mode"), as: :json

      expect(response).to have_http_status(:ok)
      expect(coding.reload).to be_closed
      expect(coding.closure_reason).to eq("local_mode_cancelled")
    end

    it "returns 422 when cancelling local mode on a non-coding job" do
      implemented = Factories.job_record(repository: repo, state: "implemented")

      post app_job_path(implemented, "cancel_local_mode"), as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "returns 403 when local mode feature is disabled" do
      Feature.find_or_initialize_by(slug: "local_mode").update!(category: "Labs", name: "Local Mode", enabled: false)
      implemented = Factories.job_record(repository: repo, state: "implemented")

      post app_job_path(implemented, "open_in_local_mode"), as: :json

      expect(response).to have_http_status(:forbidden)
    end
  end

  it "does not expose another user's job" do
    # The first user created is the bootstrap admin, who may act on any job.
    user.update!(global_role: "user")
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
    other_job = Factories.job_with_run(repository: other_repo, issue_number: 99)

    post app_job_path(other_job, "cancel"), as: :json

    expect(response).to have_http_status(:not_found)
    expect(other_job.reload).to be_open
  end

  it "allows a global admin to mutate another user's job" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
    other_job = Factories.job(repository: other_repo, issue_number: 99)
    sign_in_as(Factories.user(admin: true))

    post app_job_path(other_job, "pause"), as: :json

    expect(response).to have_http_status(:ok)
    expect(other_job.reload).to be_manual_paused
  end

  it "does not let a global-admin run token mutate a job outside its invocation scope", :skip_sign_in do
    admin = Factories.user(admin: true)
    admin_repo = Factories.repository(user: admin, owner: "admin", name: "scoped")
    current_job = Factories.job_with_run(repository: admin_repo, issue_number: 100, run_attrs: { state: "running" })
    other_job = Factories.job_record(user: admin, repository: admin_repo, issue_number: 101, state: "queued")
    token = McpInvocationContext.issue_for_app_run(current_job.runs.first, expires_in: 5.minutes)
    allow_any_instance_of(AppApi::InternalCliInvocation).to receive(:allowed?).and_return(true)

    post "/api/v1/app/jobs/#{other_job.slug}/pause", headers: { "Authorization" => "Bearer #{token}" }, as: :json

    expect(response).to have_http_status(:not_found)
    expect(other_job.reload).not_to be_manual_paused
  end

  describe "lifecycle mutations with a repository member who does not own the job" do
    let(:read_member) { Factories.user }
    let(:write_member) { Factories.user }

    before do
      repo.repository_memberships.create!(user: read_member, role: "read")
      repo.repository_memberships.create!(user: write_member, role: "write")
    end

    it "403s cancel for a read-tier member" do
      sign_in_as(read_member)

      post app_job_path(job, "cancel"), as: :json

      expect(response).to have_http_status(:forbidden)
      expect(job.reload).to be_open
    end

    it "403s cancel for a write-tier member" do
      sign_in_as(write_member)

      post app_job_path(job, "cancel"), as: :json

      expect(response).to have_http_status(:forbidden)
      expect(job.reload).to be_open
    end

    it "403s stop_landing for a read-tier member" do
      job.update!(state: "implemented")
      job.approve!(via: "operator")
      job.start_landing!
      job.save!
      sign_in_as(read_member)

      post app_job_path(job, "stop_landing"), as: :json

      expect(response).to have_http_status(:forbidden)
      expect(job.reload).to be_landing
    end

    it "403s stop_landing for a write-tier member" do
      job.update!(state: "implemented")
      job.approve!(via: "operator")
      job.start_landing!
      job.save!
      sign_in_as(write_member)

      post app_job_path(job, "stop_landing"), as: :json

      expect(response).to have_http_status(:forbidden)
      expect(job.reload).to be_landing
    end

    it "403s approve for a read-tier member" do
      job.update!(state: "implemented")
      sign_in_as(read_member)

      post app_job_path(job, "approve"), params: approval_params(job), as: :json

      expect(response).to have_http_status(:forbidden)
      expect(job.job_approvals).to be_empty
    end

    it "allows approve for a write-tier member (recorded as a vote, self policy still needs the owner)" do
      job.update!(state: "implemented")
      finish_work_units_for(job)
      sign_in_as(write_member)

      post app_job_path(job, "approve"), params: approval_params(job), as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("message" => I18n.t("api.job_lifecycle.approval_recorded"))
      expect(job.job_approvals.where(user: write_member).count).to eq(1)
      expect(job.reload).to be_implemented
    end

    it "403s run_again for a read-tier member" do
      job.initial_run.tap { |run| run.start!; run.succeed!; run.save! }
      finish_work_units_for(job)
      sign_in_as(read_member)

      post app_job_path(job, "run_again"), as: :json

      expect(response).to have_http_status(:forbidden)
    end

    it "403s run_again for a write-tier member" do
      job.initial_run.tap { |run| run.start!; run.succeed!; run.save! }
      finish_work_units_for(job)
      sign_in_as(write_member)

      expect {
        post app_job_path(job, "run_again"), as: :json
      }.not_to change { job.reload.workflows.where(trigger_kind: "retry").count }

      expect(response).to have_http_status(:forbidden)
    end

    it "403s pause for a read-tier member" do
      sign_in_as(read_member)

      post app_job_path(job, "pause"), as: :json

      expect(response).to have_http_status(:forbidden)
      expect(job.reload).not_to be_manual_paused
    end

    it "403s pause and unpause for a write-tier member" do
      sign_in_as(write_member)

      post app_job_path(job, "pause"), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(job.reload).not_to be_manual_paused

      post app_job_path(job, "unpause"), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(job.reload).not_to be_manual_paused
    end
  end

  it "resolves a job by its human-readable slug for lifecycle actions" do
    slugged_job = Factories.job(
      repository: repo,
      issue_number: 99,
      issue_title: "Repair the forum floor"
    )
    slugged_job.initial_run.tap { |run| run.start!; run.succeed!; run.save! }
    finish_work_units_for(slugged_job)

    expect {
      post "/api/v1/app/jobs/#{slugged_job[:slug]}/run_again", as: :json
    }.to change { slugged_job.reload.workflows.where(trigger_kind: "retry").count }.by(1)

    expect(response).to have_http_status(:ok)
  end

  describe "dismissing an auxiliary workflow" do
    let(:read_member) { Factories.user }

    def dismiss_path(job_record, workflow) = "/api/v1/app/jobs/#{job_record.id}/workflows/#{workflow.id}/dismiss"

    Workflow::TriggerKind::IMPLEMENTED_STATE_COMPATIBLE_VALUES.each do |kind|
      it "retires a blocked #{kind} workflow with its work unit and clears needs-attention" do
        job.update!(state: "implemented")
        workflow = Workflow.create!(job: job, trigger_kind: kind, state: "blocked", artifacts: { "cannot_proceed" => { "reason" => "missing binary" } })
        unit = attach_work_unit(workflow, kind: kind, state: "blocked")
        job.set_needs_attention!(reason: "agent_cannot_proceed")

        post dismiss_path(job, workflow), as: :json

        expect(response).to have_http_status(:ok)
        expect(workflow.reload).to be_cancelled
        expect(unit.reload).to be_cancelled
        expect(unit.work_unit_locks.active).to be_empty
        expect(WorkUnit.where(workflow_id: workflow.id, state: WorkUnits::Ownership::ACTIVE_STATES)).to be_empty
        expect(job.reload.needs_attention).to be(false)
        expect(job).to be_implemented
        expect(parse_body["message"]).to eq(I18n.t("api.job_lifecycle.workflow_dismissed", slug: workflow.slug))
      end
    end

    %w[queued running].each do |state|
      it "cancels a #{state} auxiliary workflow and its work unit" do
        job.update!(state: "implemented")
        workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: state)
        unit = attach_work_unit(workflow, kind: "rebase", state: state)

        post dismiss_path(job, workflow), as: :json

        expect(response).to have_http_status(:ok)
        expect(workflow.reload).to be_cancelled
        expect(unit.reload).to be_cancelled
        expect(job.reload).to be_implemented
      end
    end

    it "rejects non-auxiliary workflows such as initial" do
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "blocked")

      post dismiss_path(job, workflow), as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(workflow.reload).to be_blocked
    end

    it "is a no-op for an already finished auxiliary workflow" do
      workflow = Workflow.create!(job: job, trigger_kind: "visual_diff", state: "succeeded")

      post dismiss_path(job, workflow), as: :json

      expect(response).to have_http_status(:ok)
      expect(workflow.reload).to be_succeeded
      expect(parse_body["message"]).to eq(I18n.t("api.job_lifecycle.workflow_already_finished", slug: workflow.slug, state: "succeeded"))
    end

    it "404s for a workflow that does not belong to the job" do
      other = Workflow.create!(job: Factories.job_with_run(repository: repo, issue_number: 43), trigger_kind: "rebase", state: "blocked")

      post dismiss_path(job, other), as: :json

      expect(response).to have_http_status(:not_found)
      expect(other.reload).to be_blocked
    end

    it "403s for a read-tier member" do
      repo.repository_memberships.create!(user: read_member, role: "read")
      workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "blocked")
      sign_in_as(read_member)

      post dismiss_path(job, workflow), as: :json

      expect(response).to have_http_status(:forbidden)
      expect(workflow.reload).to be_blocked
    end

    it "exposes the blocked workflow dismissal on the job payload for the needs-attention banner" do
      workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "blocked", artifacts: { "cannot_proceed" => { "reason" => "missing binary" } })
      job.set_needs_attention!(reason: "agent_cannot_proceed")

      get "/api/v1/app/jobs/#{job.id}", as: :json

      expect(parse_body.dig("job", "blocked_workflow_dismissal")).to include(
        "workflow_id" => workflow.id, "reason_text" => "missing binary", "app_dismiss_path" => dismiss_path(job, workflow)
      )
    end

    it "exposes dismissable and the blocked reason in the job workflows payload" do
      workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "blocked", artifacts: { "start_blocked_reason" => "main branch broken" })

      get "/api/v1/app/jobs/#{job.id}/workflows", as: :json

      entry = parse_body.fetch("workflows").find { |w| w["id"] == workflow.id }
      expect(entry).to include("dismissable" => true, "blocked_reason_text" => "main branch broken")
      expect(entry).not_to have_key("app_dismiss_path")
    end
  end

  describe "POST jobs/:id/reset" do
    let(:failed_job) { Factories.job_record(user: user, repository: repo, state: "failed", issue_number: 90, pr_number: 5, branch_name: "syrus/job-90") }

    before do
      user.update!(github_token: "ghp_test")
      stub_request(:patch, "https://api.github.com/repos/#{repo.slug}/pulls/5")
        .with(body: hash_including("state" => "closed"))
        .to_return_json(body: { state: "closed" })
      stub_request(:delete, %r{/repos/#{repo.slug}/git/refs/heads/syrus(?:/|%2F)job-90}).to_return(status: 204)
    end

    it "resets a failed Job in place, keeping its id" do
      source_workflow = failed_job.latest_workflow
      expect {
        post app_job_path(failed_job, "reset"), as: :json
      }.to change(RecoveryIntervention, :count).by(1)

      expect(response).to have_http_status(:ok), response.body
      expect(parse_body["job"]["id"]).to eq(failed_job.id)
      expect(failed_job.reload).to be_queued
      expect(failed_job.pr_number).to be_nil
      expect(a_request(:patch, "https://api.github.com/repos/#{repo.slug}/pulls/5")
        .with(body: hash_including("state" => "closed"))).to have_been_made
      expect(failed_job.workflows.where(trigger_kind: "initial")).to exist
      expect(RecoveryIntervention.last).to have_attributes(
        job: failed_job, source_workflow:, resulting_workflow: failed_job.latest_workflow,
        resulting_step: failed_job.latest_workflow.first_step,
        resulting_run: failed_job.latest_workflow.first_step.latest_run,
        actor_type: "operator", actor_id: user.id, origin: "job_page",
        action: "restart", recovery_mode: "restart"
      )
    end

    it "refuses a Job that is not failed" do
      running = Factories.job_record(user: user, repository: repo, state: "implemented", issue_number: 91)
      post app_job_path(running, "reset"), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(running.reload).to be_implemented
    end

    it "refuses a landing Job" do
      landing = Factories.job_record(user: user, repository: repo, state: "landing", issue_number: 92)
      post app_job_path(landing, "reset"), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("reset_jobs.refusals.landing", slug: landing.slug))
    end

    it "refuses a merged Job" do
      merged = Factories.job_record(user: user, repository: repo, state: "closed", closure_reason: "pr_merged", issue_number: 93)
      post app_job_path(merged, "reset"), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("reset_jobs.refusals.merged", slug: merged.slug))
    end

    it "refuses a Job with live stacked children" do
      child = Factories.job_record(user: user, repository: repo, state: "running", issue_number: 94, parent_job_id: failed_job.id, branch_name: "syrus/child")
      post app_job_path(failed_job, "reset"), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("reset_jobs.refusals.stacked_children", slugs: child.slug))
      expect(failed_job.reload).to be_failed
    end

    it "refuses a Job in an active merge train" do
      train = MergeTrain.create!(repository: repo, base_branch: repo.default_branch, priority: "medium", state: "grading")
      MergeTrainMember.create!(merge_train: train, job: failed_job, position: 0)
      post app_job_path(failed_job, "reset"), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("reset_jobs.refusals.merge_train", slug: failed_job.slug))
    end

    it "403s a read-tier member and 404s a user without access" do
      reader = Factories.user
      repo.repository_memberships.create!(user: reader, role: "read")
      sign_in_as(reader)
      post app_job_path(failed_job, "reset"), as: :json
      expect(response).to have_http_status(:forbidden)

      sign_in_as(Factories.user)
      post app_job_path(failed_job, "reset"), as: :json
      expect(response).to have_http_status(:not_found)
      expect(failed_job.reload).to be_failed
    end
  end
end
