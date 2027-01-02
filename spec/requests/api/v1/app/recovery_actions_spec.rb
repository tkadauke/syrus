require "rails_helper"

RSpec.describe "Recovery actions", type: :request do
  let(:user) { Factories.user(admin: true) }
  let(:job) { Factories.job_record(user:, state: "failed") }
  let(:target) { { type: "job", id: job.id.to_s, revision: job.entity_revision.to_s } }
  let(:fields) { { reason: "Repair interrupted scheduling" } }

  before { sign_in_as(user) }

  def read(operation = :discover, **options)
    post "/api/v1/app/actions/#{operation}", params: {
      account: user.id, route: "/admin", provider: "core.recovery", selection: [], **options
    }, as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("rows")
  end

  def request_repair(command, **options)
    path = options.key?(:token) ? "submit" : "preview"
    post "/api/v1/app/admin/recovery/#{path}", params: { command:, account: user.id, fields:, **options }, as: :json
    response.parsed_body
  end

  it "discovers operator commands and binds lookup to the selected Job" do
    expect(read.pluck("key")).to include("wake_landing_queue", "force_state_transition")
    rows = read(:lookup, command: "force_state_transition", query: job.slug)
    expect(rows).to contain_exactly(include(target.stringify_keys))
  end

  it "leaves the queue alone until the operator confirms and deduplicates submission" do
    token = request_repair("wake_landing_queue").fetch("token")
    result = request_repair("wake_landing_queue", token:)
    expect(result).to include("chat_id")
    expect(request_repair("wake_landing_queue", token:)).to eq(result)
    pending = ChatSession.find(result["chat_id"]).pending_actions.sole
    expect(pending).to be_pending
    expect(pending.reason).to eq(fields[:reason])
    expect { pending.confirm!(user:) }.to have_enqueued_job(LandingQueueProcessorJob)
    expect(pending.reload).to be_confirmed
  end

  it "rejects a different record, modified evidence or a changed revision" do
    fields[:event] = "retry_after_failure"
    token = request_repair("force_state_transition", target:).fetch("token")
    other = Factories.job_record(user:, state: "failed")
    request_repair("force_state_transition", target: target.merge(id: other.id.to_s), token:)
    expect(response).to have_http_status(:conflict)
    request_repair("force_state_transition", target:, token:, fields: fields.merge(reason: "changed"))
    expect(response).to have_http_status(:conflict)
    job.update!(priority: "high")
    request_repair("force_state_transition", target:, token:)
    expect(response).to have_http_status(:conflict)
    expect(ChatPendingAction.where(user:)).to be_empty
  end

  it "refuses a Job changed after the submission loaded its target" do
    fields[:event] = "retry_after_failure"
    token = request_repair("force_state_transition", target:).fetch("token")
    submission = Actions::RecoveryRequest.new(user, "force_state_transition", target, fields.stringify_keys)
    job.update!(priority: "high")

    expect { submission.submit!(token) }.to raise_error(Actions::RecoveryRequest::Stale)
    expect(ChatPendingAction.where(user:)).to be_empty
  end

  it "rejects unavailable targets and unknown operations" do
    %w[rebuild_merge_train eject_train_member hold_job_relaunches repair_queue_affinity replace_pr_branch_with_workflow_output
      adopt_current_pr_head retry_from_current_pr_branch rerun_ci_repair base_refresh_retry_job cancel_stale_work
      reenqueue_work force_landing_recheck emergency_land reconcile_job_state force_state_transition delete].each do |command|
      request_repair(command, target:)
      expect(response).to have_http_status(:conflict), command
    end
  end

  it "hides commands and denies writes after access loss" do
    token = request_repair("wake_landing_queue").fetch("token")
    user.update!(global_role: "user")
    expect(read).to be_empty
    request_repair("wake_landing_queue", token:)
    expect(response).to have_http_status(:forbidden)
  end

  it "does not apply a reviewed transition after the Job has changed" do
    fields[:event] = "retry_after_failure"
    token = request_repair("force_state_transition", target:).fetch("token")
    result = request_repair("force_state_transition", target:, token:)
    pending = ChatSession.find(result.fetch("chat_id")).pending_actions.sole
    job.update!(priority: "high")
    expect { pending.confirm!(user:) }.to raise_error(PendingActions::PreconditionMoot)
    expect(job.reload).to be_failed
    expect(pending.reload.execution_status).to eq("moot")
  end

  it "binds train review to all member heads and refuses a moved PR" do
    user.update!(github_token: "ghp_test")
    repository = Factories.repository(user:, auto_merge_enabled: true)
    epic = Factories.epic(user:, repository:, state: "in_progress")
    member = Factories.job_record(user:, repository:, epic:, state: "approved", pr_number: 21, branch_name: "feature")
    train = MergeTrain.create!(epic:, repository:, base_branch: repository.default_branch, state: "failed")
    train.members.create!(job: member, position: 0, head_sha: "a" * 40)
    allow(RunQueueResolver).to receive(:resolve_candidate).and_return(
      RunQueueResolver::Decision.new(queue_name: "runs", requirements: {}, sticky_resume: false, blocked_reason: nil, details: {})
    )
    pr = { state: "open", mergeable: true, head: { sha: "a" * 40 } }
    stub_request(:get, "https://api.github.com/repos/#{repository.slug}/pulls/21").to_return_json(body: ->(_) { pr })
    selected = { type: "job", id: member.id.to_s, revision: member.entity_revision.to_s }
    fields[:train_id] = train.id.to_s
    review = request_repair("rebuild_merge_train", target: selected)
    expect(review.fetch("details")).to include("train_id" => train.id, "heads" => { member.id.to_s => "a" * 40 })
    pr[:head][:sha] = "b" * 40
    request_repair("rebuild_merge_train", target: selected, token: review.fetch("token"))
    expect(response).to have_http_status(:conflict)
    expect(member.reload).to be_approved
    expect(train.reload.state).to eq("failed")
  end

  it "loads the train membership once as more approved Jobs join the same repair" do
    repository = Factories.repository(user:, auto_merge_enabled: true)
    epic = Factories.epic(user:, repository:, state: "in_progress")
    train = MergeTrain.create!(epic:, repository:, base_branch: repository.default_branch, state: "failed")
    allow(RunQueueResolver).to receive(:resolve_candidate).and_return(
      RunQueueResolver::Decision.new(queue_name: "runs", requirements: {}, sticky_resume: false, blocked_reason: nil, details: {})
    )
    add_member = lambda do |number|
      member = Factories.job_record(user:, repository:, epic:, state: "approved", issue_number: number,
        pr_number: number, branch_name: "feature-#{number}")
      train.members.create!(job: member, position: number, head_sha: number.to_s * 40)
      member
    end
    reads = lambda do |expected|
      count = 0
      listener = ->(*args) { count += 1 if args.last[:sql].match?(/SELECT .*FROM .?merge_train_members\b/i) }
      ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
        rows = read(:lookup, command: "rebuild_merge_train", query: "")
        expect(rows.pluck("id")).to include(*expected.map { |member| member.id.to_s })
      end
      count
    end
    members = [ add_member.call(1) ]
    baseline = reads.call(members)
    members.concat((2..5).map { |n| add_member.call(n) })
    expect(reads.call(members)).to be <= baseline
  end

  it "supports rejecting a pending repair without applying it" do
    token = request_repair("wake_landing_queue").fetch("token")
    result = request_repair("wake_landing_queue", token:)
    pending = ChatSession.find(result.fetch("chat_id")).pending_actions.sole
    expect { pending.reject!(user:) }.not_to have_enqueued_job(LandingQueueProcessorJob)
    expect(pending.reload).to be_rejected
  end

  def propose(command, target)
    review = request_repair(command, target:)
    expect(review).to include("token")
    result = request_repair(command, target:, token: review.fetch("token"))
    ChatSession.find(result.fetch("chat_id")).pending_actions.sole
  end

  it "applies a state transition through the audited owner workflow" do
    fields[:event] = "retry_after_failure"
    action = propose("force_state_transition", target)
    expect(job.reload).to be_failed
    action.confirm!(user:)
    expect(job.reload).to be_queued
    expect(action.reload.before_snapshot).to be_present
    expect(action.after_snapshot).to be_present
  end

  it "holds a scheduled relaunch through the execution policy" do
    job.update!(runaway_protection: { "active" => true })
    action = propose("hold_job_relaunches", target)
    action.confirm!(user:)
    expect(job.reload).to be_manual_paused
    expect(job.recovery_interventions.last).to have_attributes(actor_id: user.id, action: "hold")
  end

  it "repairs the selected provider evidence and keeps its original status" do
    evidence = ProviderAvailabilityEvidence.create!(user:, provider: "codex", source: "invocation",
      status: "rate_limited", observed_at: Time.current)
    selected = read(:lookup, command: "repair_provider_circuit_evidence", query: "evidence-#{evidence.id}").sole
    fields[:repair_status] = "transient"
    action = propose("repair_provider_circuit_evidence", selected)
    action.confirm!(user:)
    expect(evidence.reload).to have_attributes(repair_status: "transient", status: "rate_limited", repaired_by_user_id: user.id)
  end

  it "accepts the admin user page revision for recovery until the user changes" do
    subject_user = Factories.user
    get "/api/v1/app/admin/users/#{subject_user.id}", as: :json
    current = { type: "user", id: subject_user.id.to_s, revision: response.parsed_body.fetch("action_revision") }
    fields[:provider] = "codex"
    request_repair("wake_provider_admission", target: current)
    expect(response).to have_http_status(:ok)

    subject_user.update!(scheduling_paused: true)
    request_repair("wake_provider_admission", target: current)
    expect(response).to have_http_status(:conflict)
  end

  it "scopes provider operations to the chosen user and requires positive evidence" do
    selected = read(:lookup, command: "clear_provider_circuit", query: user.id.to_s).sole
    fields[:provider] = "codex"
    request_repair("clear_provider_circuit", target: selected)
    expect(response).to have_http_status(:conflict)
    fields[:positive_evidence] = "Probe succeeded"
    propose("clear_provider_circuit", selected).confirm!(user:)
    expect(ProviderAvailabilityEvidence.where(user:, provider: "codex").positive).to exist
    wake = propose("wake_provider_admission", selected)
    expect(wake.payload).to include("user_id" => user.id, "provider" => "codex")
    wake.confirm!(user:)
    expect(wake.reload).to be_confirmed
  end

  it "checks the owned coding checkout again on its worker before discarding changes" do
    allow(Feature).to receive(:coding_mode_enabled?).and_return(true)
    repository = Factories.repository(user:)
    chat = ChatSession.create!(user:, repository:, mode: "coding", coding_checkout_branch: "feature")
    selected = read(:lookup, command: "reset_workspace", query: chat.id.to_s).sole
    fields.merge!(head_sha: "a" * 40, confirmation: "RESET WORKSPACE")
    review = request_repair("reset_workspace", target: selected)
    # The web process cannot inspect the worker checkout.
    allow(ChatWorkspace).to receive(:coding_checkout_snapshot).and_return(
      { exists: true, current_branch: "feature", full_head_sha: "b" * 40 }
    )
    perform_enqueued_jobs(only: RecoveryWorkspaceResetJob) do
      request_repair("reset_workspace", target: selected, token: review.fetch("token"))
    end
    expect(AdminAction.where(user:, action: "workspace_reset_refused")).to exist
    expect(AdminAction.where(user:, action: "reset_workspace")).not_to exist
  end

  context "with a diverged PR" do
    let(:job) do
      user.update!(github_token: "ghp_test")
      Factories.job_record(user:, state: "failed", branch_name: "topic", pr_number: 31)
    end
    let(:workflow) { Workflow.create!(job:, trigger_kind: "retry", state: "failed") }

    before do
      stub_repository_content(job.repository, ref: "topic", files: { "readme" => "published" })
      sha = RepositoryContent.for(job.repository, user:).resolve("topic").id
      job.update!(mergeability_head_sha: sha)
      workflow.set_artifact!("branch_divergence", { "remote_sha" => sha, "local_sha" => "a" * 40, "branch" => "topic" })
      stub_request(:get, "https://api.github.com/repos/#{job.repository.slug}/pulls/31")
        .to_return_json(body: { state: "open", head: { sha: }, base: { sha: "b" * 40, ref: "main" } })
      fields[:workflow_id] = workflow.id.to_s
    end

    it "adopts the reviewed PR head and records the operator" do
      action = propose("adopt_current_pr_head", target)
      action.confirm!(user:)
      expect(workflow.reload.artifact("branch_divergence_recovery")).to include(
        "current_pr_head_sha" => job.mergeability_head_sha, "user_id" => user.id
      )
    end

    it "requires the replacement phrase and refuses a moved branch on the worker" do
      request_repair("replace_pr_branch_with_workflow_output", target:)
      expect(response).to have_http_status(:conflict)
      fields[:confirmation] = "REPLACE PR BRANCH"
      action = propose("replace_pr_branch_with_workflow_output", target)
      expect { action.confirm!(user:) }.to have_enqueued_job(BranchDivergenceRecoveryJob).with(workflow.id, user.id, action.id)
      stub_repository_content(job.repository, ref: "topic", files: { "readme" => "changed" })
      BranchDivergenceRecoveryJob.perform_now(workflow.id, user.id, action.id)
      expect(workflow.reload.artifact("branch_divergence_recovery")).to be_nil
      expect(workflow.artifact("branch_divergence_recovery_error")).to include("user_id" => user.id)
    end

    it "starts the retry with the reviewed source pin before any checkout" do
      action = propose("retry_from_current_pr_branch", target)
      action.confirm!(user:)
      retry_workflow = job.workflows.find_by!(trigger_kind: "manual_agentic_run")
      expect(retry_workflow.artifact("pending_source_retry")).to eq("ref" => "refs/heads/topic", "sha" => job.mergeability_head_sha)
      expect(retry_workflow.runs).to exist
      expect(workflow.reload.artifact("branch_divergence_recovery")).to include("user_id" => user.id)
    end

    it "publishes the reviewed object even if HEAD changes after the worker check" do
      fields[:confirmation] = "REPLACE PR BRANCH"
      action = propose("replace_pr_branch_with_workflow_output", target)
      action.confirm!(user:)
      Dir.mktmpdir do |dir|
        allow(WorkflowWorkspace).to receive(:path_for).and_call_original
        allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(Pathname.new(dir))
        git = GitRunner.new
        allow(GitRunner).to receive(:new).and_return(git)
        head = "a" * 40
        published = nil
        allow(git).to receive(:run) do |operation, *args, **|
          if operation == "push"
            head = "c" * 40
            published = args.last.split(":").first.sub("HEAD", head)
          else
            head
          end
        end
        BranchDivergenceRecoveryJob.perform_now(workflow.id, user.id, action.id)
        expect(published).to eq("a" * 40)
        expect(workflow.reload.artifact("branch_divergence_recovery")).to include("action" => "force_pushed")
      end
    end

    def failing_checks
      stub_request(:get, "https://api.github.com/repos/#{job.repository.slug}/commits/#{job.mergeability_head_sha}/check-runs?per_page=100")
        .to_return_json(body: { check_runs: [ { name: "lint", status: "completed", conclusion: "failure" } ] })
    end

    it "starts CI repair for the confirmed failing commit" do
      failing_checks
      action = propose("rerun_ci_repair", target)
      action.confirm!(user:)
      expect(job.workflows.find_by!(trigger_kind: "ci_failure").artifact("head_sha")).to eq(job.mergeability_head_sha)
      expect(job.reload.last_ci_handled_sha).to eq(job.mergeability_head_sha)
    end

    it "refreshes landing checks and wakes the processor" do
      failing_checks
      stub_request(:get, %r{/compare/}).to_return_json(body: { behind_by: 1 })
      action = propose("force_landing_recheck", target)
      expect { action.confirm!(user:) }.to have_enqueued_job(LandingQueueProcessorJob)
      expect(job.reload.pr_checks_state).to eq("failing")
      expect(action.reload.payload.dig("refreshed_state", "pr_checks_sha")).to eq(job.mergeability_head_sha)
    end
  end

  it "keeps emergency landing in the matching Coding Mode chat and withdraws a moved head" do
    allow(Feature).to receive(:coding_mode_enabled?).and_return(true)
    allow(Feature).to receive(:emergency_land_enabled?).and_return(true)
    job.update!(state: "implemented", auto_merge_enabled: true, branch_name: "topic")
    Workflow.create!(job:, trigger_kind: "initial", state: "failed", problem_code: "base_moved")
    chat = ChatSession.create!(user:, repository: job.repository, mode: "coding")
    fields[:chat_id] = chat.id.to_s
    revision = stub_repository_content(job.repository, ref: "topic", files: {})
    action = propose("emergency_land", target)
    expect(action.chat_session).to eq(chat)
    expect(action.payload).to include("head_sha" => revision.id, "branch_name" => "topic")
    stub_repository_content(job.repository, ref: "topic", files: { "changed" => "new" })
    expect { action.confirm!(user:) }.to raise_error(PendingActions::PreconditionMoot)
    expect(action.reload).to be_cancelled
    expect(job.reload).to be_implemented
  end

  it "retires only the selected terminal work unit's locks" do
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed")
    unit = attach_work_unit(workflow, state: "failed")
    selected = read(:lookup, command: "retire_terminal_work_unit", query: unit.id.to_s).sole
    action = propose("retire_terminal_work_unit", selected)
    expect(unit.work_unit_locks.active).to exist
    action.confirm!(user:)
    expect(unit.work_unit_locks.active).not_to exist
  end

  it "uses the source workflow's exact published checkpoint for refreshed-base retry" do
    repository = job.repository
    source = Workflow.create!(job:, trigger_kind: "initial", state: "failed", artifacts: { RebaseTarget::BASE_SHA_ARTIFACT => "old-base" })
    step = Step.create!(workflow: source, kind: "implement", position: 0, state: "succeeded")
    run = step.runs.create!(job:, user:, trigger_kind: "initial", state: "succeeded", base_sha: "old-base")
    stub_repository_content(repository, files: {})
    ref = RunCheckpoint.remote_ref_for(run)
    sha = stub_repository_content(repository, ref:, files: {}).id
    run.update!(head_sha: sha)
    RunCheckpoint.create!(run:, workflow: source, step:, job:, repository:, user:, step_kind: "implement",
      commit_sha: sha, base_sha: "old-base", remote_ref: ref, status: "published", published_at: Time.current)
    fields[:workflow_id] = source.id.to_s
    action = propose("base_refresh_retry_job", target)
    expect(action.payload).to include("source_workflow_id" => source.id, "head_sha" => sha)
    action.confirm!(user:)
    expect(job.reload).to be_queued
  end

  it "restricts re-enqueue, queue affinity and cancellation to the reviewed active work" do
    job.update!(state: "running")
    workflow = Workflows::Initial.instantiate(job:, agent_provider: "claude")
    workflow.update!(state: "running")
    attach_work_unit(workflow, state: "running")
    run = Run.create!(job:, user:, step: workflow.first_step, trigger_kind: "initial", state: "queued")
    fields[:run_id] = run.id.to_s
    expect(read(current: target)).to include(include("key" => "repair_queue_affinity", "disabled" => I18n.t!("recovery_actions.no_dead_queue")))
    action = propose("reenqueue_work", target)
    expect { action.confirm!(user:) }.to have_enqueued_job(RunJob).with(run.id)
    action = propose("cancel_stale_work", target)
    expect(action.payload).to include("run_ids" => [ run.id ], "workflow_ids" => [ workflow.id ])
    action.confirm!(user:)
    expect(run.reload).to be_cancelled
    expect(workflow.reload).to be_cancelled
  end

  it "starts an exact waiting Workflow without substituting another queued Run" do
    job.update!(state: "queued")
    workflow = Workflows::Initial.instantiate(job:, agent_provider: "claude")
    attach_work_unit(workflow)
    other = Workflows::Initial.instantiate(job:, agent_provider: "claude")
    another_run = Run.create!(job:, user:, step: other.first_step, trigger_kind: "initial", state: "queued")
    fields[:workflow_id] = workflow.id.to_s
    expect(read(:lookup, command: "reenqueue_work", query: "")).to include(include("id" => job.id.to_s))
    action = propose("reenqueue_work", target)
    expect { action.confirm!(user:) }.not_to have_enqueued_job(RunJob).with(another_run.id)
    expect(workflow.first_step.runs).to exist
  end

  it "withdraws a Workflow repair when its first Run appears" do
    workflow = Workflows::Initial.instantiate(job:, agent_provider: "claude")
    attach_work_unit(workflow)
    fields[:workflow_id] = workflow.id.to_s
    action = propose("reenqueue_work", target)
    Run.create!(job:, user:, step: workflow.first_step, trigger_kind: "initial", state: "queued")
    expect { action.confirm!(user:) }.to raise_error(PendingActions::PreconditionMoot)
  end

  it "filters before the lookup limit and does not query each candidate" do
    add_waiting = lambda do
      candidate = Factories.job_record(user:, state: "queued")
      attach_work_unit(Workflows::Initial.instantiate(job: candidate, agent_provider: "claude"))
      candidate
    end
    oldest = add_waiting.call
    9.times { Factories.job_record(user:, state: "failed") }
    lookup = -> { read(:lookup, command: "reenqueue_work", query: "") }
    expect(lookup.call).to include(include("id" => oldest.id.to_s))
    queries = lambda do
      count = 0
      listener = ->(*args) { count += 1 if args.last[:sql].match?(/SELECT .*FROM .?(runs|workflows|jobs)\b/i) }
      ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { lookup.call }
      count
    end
    baseline = queries.call
    5.times { add_waiting.call }
    expect(queries.call).to be <= baseline
  end

  it "reroutes a confirmed dead queue and clears the stale worker affinity", :ci_only do
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!
    SolidQueue::Process.create!(hostname: "live", kind: "worker", last_heartbeat_at: Time.current,
      metadata: { "hostname" => "live", "queues" => [ "runs" ], "capabilities" => { "os" => [ "linux" ] } },
      name: "live:1", pid: 123, created_at: Time.current)
    job.update!(state: "running")
    workflow = Workflow.create!(job:, user:, trigger_kind: "manual", state: "running", agent_provider: "claude",
      worker_hostname: "gone", worker_storage_key: "gone")
    step = workflow.steps.create!(kind: "manual", position: 0, iteration: 1)
    run = Run.create!(job:, user:, step:, trigger_kind: "manual", state: "queued", agent_provider: "claude")
    queue_job = SolidQueue::Job.create!(class_name: "RunJob", queue_name: "resume-gone", priority: 0,
      arguments: JSON.generate("arguments" => [ run.id ]), created_at: 10.minutes.ago, updated_at: 10.minutes.ago)
    SolidQueue::ReadyExecution.create!(job_id: queue_job.id, queue_name: queue_job.queue_name, priority: 0, created_at: 10.minutes.ago)
    fields[:run_id] = run.id.to_s
    action = propose("repair_queue_affinity", target)
    expect { action.confirm!(user:) }.to have_enqueued_job(RunJob).with(run.id).on_queue("runs")
    expect(workflow.reload.worker_storage_key).to be_nil
    expect(SolidQueue::Job.exists?(queue_job.id)).to be(false)
  ensure
    clear_solid_queue_test_tables!
  end

  it "presents a scoped reconciliation plan and records the operator's repair" do
    fields[:mode] = "mark_queued"
    action = propose("reconcile_job_state", target)
    expect(action.payload).to include("target_state" => "queued")
    action.confirm!(user:)
    expect(job.reload).to be_queued
  end

  it "only offers ejection for the diagnosed member of the exact failed train" do
    user.update!(github_token: "ghp_test")
    repository = Factories.repository(user:, auto_merge_enabled: true)
    epic = Factories.epic(user:, repository:, state: "in_progress")
    train = MergeTrain.create!(epic:, repository:, base_branch: repository.default_branch, state: "failed")
    members = [ 1, 2 ].map do |number|
      member = Factories.job_record(user:, repository:, epic:, state: "approved", issue_number: number,
        pr_number: number, branch_name: "feature-#{number}")
      train.members.create!(job: member, position: number, head_sha: number.to_s * 40)
      stub_request(:get, "https://api.github.com/repos/#{repository.slug}/pulls/#{number}")
        .to_return_json(body: { state: "open", mergeable: true, head: { sha: number.to_s * 40 } })
      member
    end
    workflow = Workflow.create!(job: members.last, trigger_kind: "merge_train", state: "failed", artifacts: { "merge_train_id" => train.id })
    step = Step.create!(workflow:, kind: "merge_train_build", state: "failed", position: 1)
    run = Run.create!(job: members.last, step:, trigger_kind: "merge_train", state: "failed")
    RunDiagnostic.create!(run:, error_class: "Steps::Base::StepFailed", problem_code: "merge_train_rebase_conflict",
      problem_evidence: { member_job_id: members.last.id })
    allow(RunQueueResolver).to receive(:resolve_candidate).and_return(
      RunQueueResolver::Decision.new(queue_name: "runs", requirements: {}, sticky_resume: false, blocked_reason: nil, details: {})
    )
    expect(read(:lookup, command: "eject_train_member", query: "").pluck("id")).to contain_exactly(members.last.id.to_s)
    expect(read(:lookup, command: "eject_train_member", query: members.first.slug)).to be_empty
    selected = read(:lookup, command: "eject_train_member", query: members.last.slug).sole
    fields[:train_id] = (train.id + 1).to_s
    request_repair("eject_train_member", target: selected)
    expect(response).to have_http_status(:conflict)
    fields[:train_id] = train.id.to_s
    action = propose("eject_train_member", selected)
    expect(action.payload).to include("train_id" => train.id, "eject" => members.last.id)
    expect(members.map { |member| member.reload.state }).to all(eq("approved"))
  end

  it "marks a selected Run classification without changing its original diagnosis" do
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed")
    step = Step.create!(workflow:, kind: "implement", state: "failed", position: 1)
    run = Run.create!(job:, step:, trigger_kind: "initial", state: "failed")
    evidence = RunFailureClassification.create!(run:, classification: "provider_error", retryable: true, classified_at: Time.current)
    selected = read(:lookup, command: "repair_provider_circuit_evidence", query: "classification-#{evidence.id}").sole
    fields[:repair_status] = "inconclusive"
    propose("repair_provider_circuit_evidence", selected).confirm!(user:)
    expect(evidence.reload).to have_attributes(repair_status: "inconclusive", classification: "provider_error")
  end

  it "consumes the current coding revision once and records the completed reset" do
    allow(Feature).to receive(:coding_mode_enabled?).and_return(true)
    repository = Factories.repository(user:)
    chat = ChatSession.create!(user:, repository:, mode: "coding", coding_checkout_branch: "feature")
    current = { type: "chat", id: chat.id.to_s, revision: chat.entity_revision.to_s }
    expect(read(current:)).to include(include("key" => "reset_workspace", "disabled" => nil))
    fields.merge!(head_sha: "a" * 40, confirmation: "RESET WORKSPACE")
    review = request_repair("reset_workspace", target: current)
    # The checkout lives on the chat worker. Exercise its scheduling and
    # audit here, leaving the actual Git reset to the workspace integration spec.
    allow(ChatWorkspace).to receive(:coding_checkout_snapshot).and_return(
      { exists: true, current_branch: "feature", full_head_sha: "a" * 40 }
    )
    allow(ChatWorkspace).to receive(:reset_coding_workspace!).with(chat, repository, confirm_discard: true) do |session, repo|
      session.update!(coding_checkout_branch: repo.default_branch)
    end
    perform_enqueued_jobs(only: RecoveryWorkspaceResetJob) do
      request_repair("reset_workspace", target: current, token: review.fetch("token"))
    end
    expect(chat.reload.coding_checkout_branch).to eq(repository.default_branch)
    expect(AdminAction.where(user:, action: "reset_workspace")).to exist
    request_repair("reset_workspace", target: current, token: review.fetch("token"))
    expect(response).to have_http_status(:conflict)
  end

  it "marks a stale current Job as blocked and never substitutes a differently typed ID" do
    stale = target.merge(revision: "stale")
    expect(read(current: stale)).to include(include("key" => "force_state_transition", "disabled" => I18n.t!("recovery_actions.stale")))
    expect(read(:lookup, command: "force_state_transition", query: "chat-#{job.id}")).to be_empty
  end
end
