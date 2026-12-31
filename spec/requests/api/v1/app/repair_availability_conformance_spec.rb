require "rails_helper"

RSpec.describe "Job repair availability conformance", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:, auto_merge_enabled: true) }

  before do
    sign_in_as(user)
    allow(RunQueueResolver).to receive(:resolve_candidate).and_return(
      RunQueueResolver::Decision.new(queue_name: "runs", requirements: {}, sticky_resume: false, blocked_reason: nil, details: {})
    )
  end

  def payload(job)
    get "/api/v1/app/jobs/#{job.id}", as: :json
    expect(response).to have_http_status(:ok)
    JSON.parse(response.body)
  end

  def offered?(job, operation)
    payload(job).dig("actions", "repair_availability", operation, "available")
  end

  def repair(job, operation, **arguments)
    post "/api/v1/app/jobs/#{job.id}/repair", params: { operation:, **arguments }, as: :json
  end

  it "offers successful closure only for current structured no-change evidence" do
    job, workflow, run = failed_attempt
    workflow.update!(failure_reason: "no_changes_produced")
    expect(offered?(job, "close_no_change")).to be(false)
    repair(job, "close_no_change")
    expect(response).to have_http_status(:unprocessable_content)

    run.update!(agent_outcome: "no_changes_produced")
    expect(payload(job).dig("actions", "recovery_decision", "recommended_action")).to eq("close_no_change")
    repair(job, "close_no_change")
    expect(response).to have_http_status(:ok)
    expect(job.reload).to have_attributes(state: "closed", closure_reason: "not_needed")
  end

  %w[close_no_change abandon].each do |operation|
    it "withdraws retry and resume offers after #{operation} even with a failed workflow" do
      job, _workflow, run = failed_attempt(session: true)
      run.update!(agent_outcome: "no_changes_produced")
      before_close = payload(job).fetch("actions")
      expect(before_close.fetch("can_retry_from_failed_step")).to be(true)
      expect(before_close.dig("repair_availability", "resume_session", "available")).to be(true)

      repair(job, operation)
      expect(response).to have_http_status(:ok)
      actions = payload(job.reload).fetch("actions")
      expect(actions).to include("can_retry" => false, "can_retry_from_failed_step" => false,
        "retry_failed_step_action" => nil, "recovery_action" => nil)
      %w[retry_step resume_session].each do |key|
        expect(actions.dig("repair_availability", key)).to include("status" => "hidden", "reason_code" => "terminal_job")
      end
    end
  end

  it "rechecks for a pull request before treating an empty follow-up as successful" do
    job, workflow, run = failed_attempt
    workflow.update!(trigger_kind: "rebase")
    run.update!(agent_outcome: "no_changes_produced")
    expect(offered?(job, "close_no_change")).to be(true)

    job.update!(pr_number: 42)
    actions = payload(job).fetch("actions")
    expect(actions.dig("repair_availability", "close_no_change", "reason_code")).to eq("existing_pull_request")
    expect(actions.dig("recovery_decision", "recommended_action")).not_to eq("close_no_change")
    expect(actions.dig("repair_availability", "abandon", "available")).to be(true)
    repair(job, "close_no_change")
    expect(response).to have_http_status(:unprocessable_content)
    expect(job.reload).to have_attributes(state: "failed", pr_number: 42, closure_reason: nil)
  end

  it "allows abandonment of exhausted empty publication but rechecks delivery evidence" do
    job, _workflow, run = failed_attempt
    run.step.update!(details: { "failure_code" => "pr_open_no_commits_between" })
    job.update!(runaway_protection: "failed_workflows")
    expect(payload(job).dig("actions", "recovery_decision", "recommended_action")).to eq("abandon")
    job.update!(landed_sha: "a" * 40)
    %w[abandon close_no_change].each do |operation|
      expect(offered?(job, operation)).to be(false)
      repair(job, operation)
      expect(response).to have_http_status(:unprocessable_content)
    end
    job.update!(landed_sha: nil)
    repair(job, "abandon")
    expect(response).to have_http_status(:ok)
    expect(job.reload).to have_attributes(state: "closed", closure_reason: "cancelled")
  end

  it "holds a queued relaunch until manual unpause without cancelling it" do
    job, = failed_attempt
    repair(job, "hold")
    expect(response).to have_http_status(:unprocessable_content)
    workflow = Workflow.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "queued")
    expect(offered?(job, "hold")).to be(true)
    repair(job, "hold")
    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_manual_paused
    expect(job.recovery_interventions.last).to have_attributes(reason: "queued_relaunch", failure_evidence: { "release_condition" => "manual_unpause" })
    expect(workflow.reload).to be_queued
    expect(offered?(job, "hold")).to be(false)
    post "/api/v1/app/jobs/#{job.id}/unpause", as: :json
    expect(job.reload).not_to be_manual_paused
  end

  it "does not offer or execute lock release without administrative permission" do
    user.update!(global_role: "user")
    job, workflow, = failed_attempt
    unit = attach_work_unit(workflow, state: "failed")
    expect(offered?(job, "release_lock")).to be(false)
    repair(job, "release_lock", work_unit_id: unit.id)
    expect(response).to have_http_status(:unprocessable_content)
    expect(unit.work_unit_locks.active).not_to be_empty
  end

  it "binds release to the stale holder and refuses live work" do
    user.update!(global_role: "admin")
    _holder, workflow, run = failed_attempt
    job = Factories.job_record(user:, repository:, issue_number: 101, state: "approved")
    unit = attach_work_unit(workflow, state: "running")
    unit.work_unit_locks.create!(lock_key: WorkDefinitions.landing_lock_key_for(job))
    expect(payload(job).dig("actions", "releasable_work_unit_id")).to eq(unit.id)
    repair(job, "release_lock", work_unit_id: unit.id + 1)
    expect(response).to have_http_status(:unprocessable_content)
    run.update!(state: "running")
    expect(offered?(job, "release_lock")).to be(false)
    repair(job, "release_lock", work_unit_id: unit.id)
    expect(response).to have_http_status(:unprocessable_content)
    expect(unit.work_unit_locks.active).not_to be_empty
    run.update!(state: "failed")
    repair(job, "release_lock", work_unit_id: unit.id)
    expect(response).to have_http_status(:ok)
    expect(unit.reload).to be_cancelled
    expect(unit.work_unit_locks.active).to be_empty
  end

  def finish_work_units_for(job)
    WorkUnit.joins(:work_unit_members).where(work_unit_members: { job_id: job.id }).find_each do |unit|
      unit.mark_terminal!("succeeded")
    end
  end

  def failed_attempt(cleaned_up: false, session: false)
    job = Factories.job_with_run(user:, repository:, state: "failed",
      workflow_attrs: { state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago,
                        cleaned_up_at: cleaned_up ? Time.current : nil },
      step_attrs: { position: 1, state: "failed", finished_at: 1.minute.ago },
      run_attrs: { state: "failed", finished_at: 1.minute.ago })
    workflow = job.latest_workflow
    run = workflow.latest_run
    ProviderSession.create!(resumable: run, run:, session_id: "session-1", provider: job.agent_provider) if session
    [ job, workflow, run ]
  end

  it "reports a stale credential check if registration loses the failed source" do
    job, workflow, run = failed_attempt
    provider = AgentProviders.for(run.agent_provider)
    allow(provider).to receive(:configured_for_user?).and_return(true)
    allow(provider).to receive(:configured_for_account?).and_return(true)
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: false })
    run.step.update!(details: { "failure_code" => "provider_auth_expired" })
    option = payload(job).dig("actions", "agent_retries").find { |entry| entry["operation"] == "recheck_external" }
    allow_any_instance_of(RetryJobs::Modes::AgentRetry).to receive(:enqueue_probe).and_wrap_original do |original, **args|
      run.step.runs.create!(job:, trigger_kind: "initial", state: "failed")
      original.call(**args)
    end

    expect { post option.fetch("path"), as: :json }.not_to change(ProviderProbe, :count)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.dig("error", "code")).to eq("repair_unavailable")
    expect(workflow.reload).to be_failed
  end

  it "offers only the bound budget retry and rechecks it on submission" do
    job, workflow, run = failed_attempt
    provider = AgentProviders.for(run.agent_provider)
    allow(provider).to receive(:configured_for_user?).and_return(true)
    allow(provider).to receive(:configured_for_account?).and_return(true)
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: false })
    run.update!(agent_outcome: "error_max_turns", artifacts: { "exhausted_turn_budget" => 42 })
    option = payload(job).dig("actions", "agent_retries").sole
    expect(option).to include("operation" => "increase_budget", "max_turns" => 84)
    post option.fetch("path").sub(option.fetch("choice"), "stale"), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(workflow.reload).to be_failed
    post option.fetch("path"), as: :json
    expect(response).to have_http_status(:ok)
    expect(workflow.reload.latest_run.artifacts.dig("operator_retry", "max_turns")).to eq(84)
    expect(job.recovery_interventions.last.action).to eq("increase_budget")
  end

  it "preserves a no-progress guidance requirement after workspace cleanup" do
    job, workflow, run = failed_attempt(cleaned_up: true)
    workflow.update!(failure_reason: GraderLoopProgress::NO_PROGRESS_REASON)
    WorkflowSourceSnapshots.record!(workflow:, creator_step: run.step, source_ref: "refs/syrus/snapshot",
      source_sha: "a" * 40, tree_sha: "b" * 40)
    stub_snapshot_ref
    action = payload(job).dig("actions", "retry_from_source_action")
    expect(action.fetch("guidance_required")).to be(true)
    post action.fetch("path"), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(workflow.reload).to be_failed
    post action.fetch("path"), params: { retry_context: "Fix the clock dependency" }, as: :json
    expect(response).to have_http_status(:ok)
    expect(workflow.reload.artifact("replay_context")).to include("Fix the clock dependency")
  end

  def stub_snapshot_ref
    user.update!(github_token: "ghp_test")
    allow_any_instance_of(GitRunner).to receive(:run).and_call_original
    allow_any_instance_of(GitRunner).to receive(:run).with("ls-remote", anything, anything, any_args) do |_git, _command, _url, ref, *|
      "#{'a' * 40}\t#{ref}\n"
    end
  end

  def implementation_retry_job
    job = Factories.job(repository:, user:)
    job.update!(state: "failed")
    job.initial_run.update!(state: "failed", finished_at: 1.minute.ago)
    job.latest_workflow.update!(state: "failed", finished_at: 1.minute.ago)
    finish_work_units_for(job)
    job
  end

  # Each row is generated twice: one state accepted by the real request
  # executor and one state it refuses. Compare that result with the operation
  # entry serialized by the Job-detail request in the same state.
  {
    "rerun_graders" => {
      available: -> {
        job, workflow, run = failed_attempt(cleaned_up: true)
        allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
        allow(WorkflowSourceSnapshots::RerunPublisher).to receive(:ensure!)
        snapshot = WorkflowSourceSnapshots.record!(workflow:, creator_step: run.step, source_ref: "refs/syrus/snapshot",
          source_sha: "a" * 40, tree_sha: "b" * 40)
        run.step.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
          details: { "source_snapshot_id" => snapshot.id, "timed_out" => true })
        workflow.steps.create!(kind: "grader_collect", position: 2, state: "failed")
        expect(payload(job).dig("actions", "rerun_graders_action", "label")).to eq("Rerun failed graders")
        [ job, workflow ]
      },
      unavailable: -> { failed_attempt(cleaned_up: true) },
      request: ->(records) { post "/api/v1/app/jobs/#{records[0].id}/workflows/#{records[1].id}/retry_step?mode=rerun_graders", as: :json }
    },
    "retry_from_source" => {
      available: -> {
        job, workflow, run = failed_attempt(cleaned_up: true)
        WorkflowSourceSnapshots.record!(workflow:, creator_step: run.step, source_ref: "refs/syrus/snapshot",
          source_sha: "a" * 40, tree_sha: "b" * 40)
        stub_snapshot_ref
        expect(payload(job).dig("actions", "retry_from_source_action", "label")).to eq("Retry from source")
        [ job, workflow ]
      },
      unavailable: -> { failed_attempt(cleaned_up: true) },
      request: ->(records) { post "/api/v1/app/jobs/#{records[0].id}/workflows/#{records[1].id}/retry_step?mode=retry_from_source", as: :json }
    },
    "retry_step" => {
      available: -> { failed_attempt },
      unavailable: -> { failed_attempt(cleaned_up: true) },
      request: ->(records) { post "/api/v1/app/jobs/#{records[0].id}/workflows/#{records[1].id}/retry_step", as: :json }
    },
    "resume_session" => {
      available: -> { failed_attempt(session: true) },
      unavailable: -> { failed_attempt },
      request: ->(records) { post "/api/v1/app/jobs/#{records[0].id}/resume", params: { source_run_id: records[2].id }, as: :json }
    },
    "answer_question" => {
      available: -> {
        job, _workflow, run = failed_attempt
        question = AgentQuestion.create!(run:, asked_at: Time.current,
          questions: [ { "question" => "Ship it?", "options" => [ "Yes", "No" ], "multiple" => false } ])
        [ job, question ]
      },
      unavailable: -> {
        job, _workflow, run = failed_attempt
        question = AgentQuestion.create!(run:, asked_at: Time.current, answered_at: Time.current, answers: [ "Yes" ],
          questions: [ { "question" => "Ship it?", "options" => [ "Yes", "No" ], "multiple" => false } ])
        [ job, question ]
      },
      request: ->(records) { post "/api/v1/app/agent_questions/#{records[1].id}/answer", params: { answers: [ "Yes" ] }, as: :json }
    },
    "new_attempt" => {
      available: -> { [ implementation_retry_job ] },
      unavailable: -> { [ Factories.job_record(user:, repository:, state: "implemented") ] },
      request: ->(records) { post "/api/v1/app/jobs/#{records[0].id}/retry_implementation", as: :json }
    },
    "approve" => {
      available: -> { [ Factories.job_record(user:, repository:, state: "implemented") ] },
      unavailable: -> {
        disabled = Factories.repository(user:, auto_merge_enabled: false)
        [ Factories.job_record(user:, repository: disabled, state: "implemented") ]
      },
      request: ->(records) {
        job = records[0]
        post "/api/v1/app/jobs/#{job.id}/approve", params: { expected_revision: job.reload.entity_revision }, as: :json
      }
    },
    "reopen" => {
      available: -> {
        job = Factories.job_record(user:, repository:)
        job.close_with_reason!("cancelled")
        [ job ]
      },
      unavailable: -> { [ Factories.job_record(user:, repository:) ] },
      request: ->(records) { post "/api/v1/app/jobs/#{records[0].id}/reopen", as: :json }
    }
  }.each do |operation, generated|
    %i[available unavailable].each do |state|
      it "matches #{operation} availability to executor acceptance in the generated #{state} state" do
        records = instance_exec(&generated.fetch(state))
        job = records[0]
        offered = offered?(job, operation)

        instance_exec(records, &generated.fetch(:request))
        accepted = response.status.in?(200..299)

        expect(offered).to eq(accepted), response.body
        expect(offered).to eq(state == :available)
      end
    end
  end

  it "blocks rebuild and ejection before confirmation when GitHub credentials are missing" do
    epic = Factories.epic(user:, repository:, state: "in_progress")
    train = MergeTrain.create!(epic:, repository:, base_branch: repository.default_branch, state: "failed")
    jobs = [ 1, 2 ].map do |number|
      job = Factories.job_record(user:, repository:, epic:, state: "approved", issue_number: number,
        pr_number: number, branch_name: "feature-#{number}")
      train.members.create!(job:, position: number, head_sha: number.to_s * 40)
      job
    end
    workflow = Workflow.create!(job: jobs.last, trigger_kind: "merge_train", state: "failed", artifacts: { "merge_train_id" => train.id })
    step = Step.create!(workflow:, kind: "merge_train_build", state: "failed", position: 1)
    run = Run.create!(job: jobs.last, step:, trigger_kind: "merge_train", state: "failed")
    RunDiagnostic.create!(run:, error_class: "Steps::Base::StepFailed", problem_code: "merge_train_rebase_conflict",
      problem_evidence: { member_job_id: jobs.last.id })

    expect(user.github_token).to be_blank
    %w[rebuild_train eject_member].each do |operation|
      [ true, false ].each do |preview|
        repair(jobs.last, operation, train_id: train.id, preview:)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to eq(
          "code" => "train_credentials_unavailable",
          "message" => I18n.t!("repairs.availability.train_credentials_unavailable")
        )
      end
    end
    expect(train.members.reload.map(&:state)).to eq(%w[included included])
    expect(jobs.map { |job| job.reload.state }).to eq(%w[approved approved])
    expect(MergeTrain.where(epic:).count).to eq(1)
  end

  it "checks a train before confirmation and refuses a changed PR on execution" do
    epic = Factories.epic(user:, repository:, state: "in_progress")
    job = Factories.job_record(user:, repository:, epic:, state: "approved", pr_number: 21, branch_name: "feature")
    train = MergeTrain.create!(epic:, repository:, base_branch: repository.default_branch, state: "failed")
    train.members.create!(job:, position: 0, head_sha: "a" * 40)
    user.update!(github_token: "ghp_test")
    pr = { state: "open", mergeable: true, head: { sha: "a" * 40 } }
    stub_request(:get, "https://api.github.com/repos/#{repository.slug}/pulls/21").to_return_json(body: ->(_request) { pr })
    expect(offered?(job, "rebuild_train")).to be(true)
    repair(job, "rebuild_train", train_id: train.id, preview: true)
    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_approved
    pr[:state] = "closed"
    repair(job, "rebuild_train", train_id: train.id)
    expect(response).to have_http_status(:unprocessable_content)
    expect(job.reload).to be_approved
  end

  it "keeps every reserved operation hidden while it has no executor" do
    job = Factories.job_record(user:, repository:)
    entries = payload(job).dig("actions", "repair_availability")
    executable = %w[
      retry_step retry_from_source rerun_graders resume_session answer_question repair_ci new_attempt rebase
      rebuild_train eject_member hold close_no_change abandon release_lock recheck_external increase_budget switch_provider reconcile break_glass approve reopen
    ]
    reserved = Repairs::Availability::OPERATIONS - executable

    expect(entries.keys).to match_array(Repairs::Availability::OPERATIONS)
    expect(entries.values).to all(include("operation", "status", "available", "message"))
    expect(entries.values_at(*reserved)).to all(include("status" => "hidden", "available" => false, "reason_code" => "not_applicable"))
  end
end
