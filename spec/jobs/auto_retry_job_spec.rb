require "rails_helper"

RSpec.describe AutoRetryJob do
  include ActiveJob::TestHelper

  let(:job) { Factories.job(agent_provider: "claude") }
  let(:workflow) { job.latest_workflow }
  let(:step) { workflow.first_step }
  let(:run) { step.runs.first }

  it "retires an already queued retry of a failed break-glass run without launching work" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    workflow.update_columns(trigger_kind: "break_glass_repair")
    expect { described_class.perform_now(attempt.id) }.not_to change(Workflow, :count)
    expect(attempt.reload).to have_attributes(skipped_reason_code: "fresh_confirmation_required", performed_at: nil)
  end

  it "defers a pending retry before stale evaluation while a repair owns the Job" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    allow(BreakGlass::Fence).to receive(:synchronize).and_wrap_original do |original, ids, **options, &block|
      attach_work_unit(Workflow.create!(job:, trigger_kind: "break_glass_repair", agent_provider: "claude"))
      original.call(ids, **options, &block)
    end
    expect_any_instance_of(AutoRetryAttempt).not_to receive(:stale_pending_reason)
    expect { described_class.perform_now(attempt.id) }.to have_enqueued_job(described_class).with(attempt.id)
    expect(attempt.reload).to have_attributes(skipped_reason: nil, performed_at: nil)
    expect(attempt.scheduled_at).to be > Time.current
  end

  it "preserves shared backoff when only a secondary stack member is under repair" do
    member = Factories.job_record(repository: job.repository, user: job.user, issue_number: 703)
    workflow.update!(trigger_kind: "stack_rebase")
    attempt = failed_attempt!(retry_kind: "failed_step")
    stack = attach_work_unit(workflow, member_jobs: [ job, member ], state: "blocked",
      blocked_reason: "auto_retry_backoff", blocked_details: { "auto_retry_attempt_id" => attempt.id })
    attach_work_unit(Workflow.create!(job: member, trigger_kind: "break_glass_repair", agent_provider: "claude"))

    expect_any_instance_of(AutoRetryAttempt).not_to receive(:stale_pending_reason)
    expect { described_class.perform_now(attempt.id) }.to have_enqueued_job(described_class).with(attempt.id)
    expect(attempt.reload).to have_attributes(skipped_reason: nil, performed_at: nil)
    expect(stack.reload).to have_attributes(state: "blocked", blocked_reason: "auto_retry_backoff")
  end

  it "does not dispatch a step or workflow retry when the recovery plan requires an operator" do
    plan = instance_double(
      Recovery::Plan::Result, automatic?: false, operator_review_step?: false,
      declaration: instance_double(Steps::Base::Declaration)
    )

    %w[failed_step retry_workflow].each do |retry_kind|
      expect(described_class.dispatch_action(
        plan:, retry_kind:, fresh_workflow_required: retry_kind == "retry_workflow"
      )).to be_nil
    end
  end

  it "does not relaunch a preserved merge train for an operator-reviewed step" do
    plan = instance_double(
      Recovery::Plan::Result, operator_review_step?: true,
      declaration: nil, automatic?: false
    )

    expect(described_class.dispatch_action(
      plan:, retry_kind: AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND,
      fresh_workflow_required: false
    )).to be_nil
  end

  it "never dispatches an automatic ladder operation on an operator-reviewed step" do
    plan = instance_double(Recovery::Plan::Result, operator_review_step?: true)
    described_class::LADDER_MODES.each_key do |retry_kind|
      expect(described_class.dispatch_action(plan:, retry_kind:, fresh_workflow_required: true)).to be_nil
    end
  end

  def failed_attempt!(retry_kind:)
    run.update_columns(state: "failed", agent_outcome: "worker_died", agent_provider: "claude", finished_at: Time.current)
    step.update_columns(state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current, cleaned_up_at: (Time.current if retry_kind == "retry_workflow"))
    job.update_columns(state: "failed")
    AutoRetryAttempt.create!(
      job: job,
      workflow: workflow,
      run: run,
      agent_provider: "claude",
      failure_classification: "worker_died",
      retry_kind: retry_kind,
      attempt_number: 1,
      scheduled_at: Time.current
    )
  end

  # A database error on the first read raised before the attempt was loaded,
  # so the rescue that marks an attempt skipped never ran and nothing retried
  # the job: the attempt stayed pending and blocked every later retry of its
  # Workflow (F171). Transient database errors redeliver the job.
  it "redelivers itself when the attempt cannot be read" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    calls = 0
    allow(AutoRetryAttempt).to receive(:includes).and_wrap_original do |original, *args, **kwargs|
      calls += 1
      raise ActiveRecord::ConnectionNotEstablished, "MySQL server has gone away" if calls == 1

      original.call(*args, **kwargs)
    end

    expect { described_class.perform_now(attempt.id) }.to have_enqueued_job(described_class).with(attempt.id)
  end

  def failed_agentic_attempt!(retry_kind:)
    agent_step = workflow.steps.find_by!(kind: "implement")
    agent_run = agent_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "failed",
      agent_outcome: "worker_died",
      finished_at: Time.current
    )
    ProviderSession.create!(
      resumable: agent_run,
      provider: "claude",
      session_id: "claude-thread",
      transcript_jsonl: "{}\n"
    )
    agent_step.update_columns(state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current)
    job.update_columns(state: "failed")
    attempt = AutoRetryAttempt.create!(
      job: job,
      workflow: workflow,
      run: agent_run,
      agent_provider: "claude",
      failure_classification: "worker_died",
      retry_kind: retry_kind,
      attempt_number: 1,
      scheduled_at: Time.current
    )
    [ attempt, agent_step, agent_run ]
  end

  it "uses the failed-step retry path when the workspace is still available" do
    attempt = failed_attempt!(retry_kind: "failed_step")

    expect {
      described_class.perform_now(attempt.id)
    }.to change { step.runs.count }.by(1)
      .and change(RecoveryIntervention, :count).by(1)

    expect(attempt.reload.performed_at).to be_present
    expect(workflow.reload).to be_running
    expect(step.reload).to be_queued
    expect(RecoveryIntervention.last).to have_attributes(
      actor_type: "system", origin: "auto_retry_job", action: "retry_fresh_session",
      source_workflow: workflow, resulting_workflow: workflow, resulting_step: step
    )
  end

  it "clears dead-worker affinity before a plan-driven failed-step retry" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    workflow.update!(worker_hostname: "worker-dead", worker_storage_key: "storage-dead")
    allow(WorkflowWorkspaceLifecycle).to receive(:clear_routing_affinity!).and_call_original

    described_class.perform_now(attempt.id)

    expect(WorkflowWorkspaceLifecycle).to have_received(:clear_routing_affinity!).with(
      workflow,
      actor: "auto_retry_job",
      reason: "owning worker died"
    )
    expect(workflow.reload).to have_attributes(worker_hostname: nil, worker_storage_key: nil)
  end

  it "clears unprovisioned-worker affinity before a plan-driven prepare retry" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    attempt.update!(failure_classification: AutoRetryAttempt::WORKER_ENVIRONMENT_MISSING_CLASSIFICATION)
    run.create_run_failure_classification!(
      classification: AutoRetryAttempt::WORKER_ENVIRONMENT_MISSING_CLASSIFICATION,
      retryable: true,
      confidence: 1.0,
      classified_at: Time.current
    )
    run.create_run_diagnostic!(
      error_class: "Steps::Prepare::PrepareFailed",
      error_message: "worker is missing a required system dependency",
      problem_code: AutoRetryAttempt::WORKER_ENVIRONMENT_MISSING_CLASSIFICATION
    )
    workflow.update!(worker_hostname: "worker-unprovisioned", worker_storage_key: "storage-unprovisioned")
    allow(WorkflowWorkspaceLifecycle).to receive(:clear_routing_affinity!).and_call_original

    described_class.perform_now(attempt.id)

    expect(WorkflowWorkspaceLifecycle).to have_received(:clear_routing_affinity!).with(
      workflow,
      actor: "auto_retry_job",
      reason: "worker is missing a system dependency prepare needs",
      storage_lost: false
    )
    expect(workflow.reload).to have_attributes(worker_hostname: nil, worker_storage_key: nil)
  end

  it "re-places a running worker_died grader retry through queue placement on a fresh host" do
    workflow.update_columns(
      state: "running",
      worker_hostname: "worker-old",
      worker_storage_key: "storage-old"
    )
    step.update_columns(kind: "grader", state: "running")
    run.update_columns(
      state: "failed",
      agent_outcome: "worker_died",
      agent_provider: "claude",
      finished_at: Time.current
    )
    run.create_run_failure_classification!(
      classification: "worker_died",
      retryable: true,
      confidence: 0.95,
      classified_at: Time.current
    )
    attempt = AutoRetryAttempt.create!(
      job: job,
      workflow: workflow,
      run: run,
      agent_provider: "claude",
      failure_classification: "worker_died",
      retry_kind: "failed_step",
      attempt_number: 1,
      scheduled_at: Time.current
    )

    expect {
      described_class.perform_now(attempt.id)
    }.to change { step.runs.where(state: "queued").count }.by(1)

    replacement = step.runs.order(:id).last
    expect(attempt.reload.performed_at).to be_present
    expect(replacement).not_to eq(run)
    expect(workflow.reload.worker_hostname).to be_nil
    expect(workflow.worker_storage_key).to be_nil
    expect(workflow.last_workspace_hostname).to eq("worker-old")
    expect(workflow.last_workspace_storage_key).to eq("storage-old")
    expect(workflow.workflow_workspace_events.last.event_type).to eq("storage_lost")
  end

  # Found by the simulator fuzzer: a grader's worker died, the Job was paused
  # by hand, and the in-place retry ran while the pause held. The pause stops
  # the replacement Run from being queued, so the attempt was skipped for good
  # ("replacement run could not be queued") and, once the Job was unpaused,
  # nothing reran the grader: the Step stayed running behind a failed Run
  # until a reconciler repair failed it. A pause is a hold, not a refusal: the
  # attempt waits for it and reruns the Step in place once it lifts.
  it "waits out a manual pause instead of skipping a running in-place retry" do
    workflow.update_columns(state: "running")
    step.update_columns(kind: "grader", state: "running")
    run.update_columns(state: "failed", agent_outcome: "worker_died", agent_provider: "claude", finished_at: Time.current)
    run.create_run_failure_classification!(
      classification: "worker_died", retryable: true, confidence: 0.95, classified_at: Time.current
    )
    attempt = AutoRetryAttempt.create!(
      job: job, workflow: workflow, run: run, agent_provider: "claude",
      failure_classification: "worker_died", retry_kind: "failed_step", attempt_number: 1, scheduled_at: Time.current
    )
    job.update_columns(manual_paused: true, manual_paused_at: Time.current)

    expect {
      described_class.perform_now(attempt.id)
    }.not_to change { step.runs.count }

    expect(attempt.reload.skipped_reason).to be_nil
    expect(attempt.performed_at).to be_nil
    expect(attempt.scheduled_at).to be > Time.current
    expect(enqueued_jobs.map { |enqueued| enqueued["job_class"] }).to include("AutoRetryJob")

    job.update_columns(manual_paused: false, manual_paused_at: nil)

    expect {
      described_class.perform_now(attempt.id)
    }.to change { step.runs.where(state: "queued").count }.by(1)
    expect(attempt.reload.performed_at).to be_present
  end

  it "reruns a running idempotent grader after transient Git transport failure without clearing healthy affinity" do
    workflow.update_columns(state: "running", worker_hostname: "worker-current", worker_storage_key: "storage-current")
    step.update_columns(kind: "grader", state: "running")
    run.update_columns(state: "failed", agent_provider: "claude", finished_at: Time.current)
    run.create_run_diagnostic!(
      error_class: "WorkflowSourceSnapshots::InfrastructureStateError",
      error_message: "immutable source checkout failed: Failed to connect to github.com port 443",
      problem_code: "git_transport_transient"
    )
    expect(run.reload.run_failure_classification).to have_attributes(
      classification: "git_transport_transient",
      retryable: true
    )
    attempt = AutoRetryAttempt.create!(
      job: job,
      workflow: workflow,
      run: run,
      agent_provider: "claude",
      failure_classification: "git_transport_transient",
      retry_kind: "failed_step",
      attempt_number: 1,
      scheduled_at: Time.current
    )

    expect {
      described_class.perform_now(attempt.id)
    }.to change { step.runs.where(state: "queued").count }.by(1)

    expect(attempt.reload.performed_at).to be_present
    expect(workflow.reload).to have_attributes(
      worker_hostname: "worker-current",
      worker_storage_key: "storage-current"
    )
  end

  it "targets the Step that produced the automatic retry" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    allow(RetryFailedStepEnqueuer).to receive(:call).and_call_original

    described_class.perform_now(attempt.id)

    expect(RetryFailedStepEnqueuer).to have_received(:call).with(
      workflow: workflow,
      agent_provider: "claude",
      disable_session_resume: true,
      restart_grade_loop: false,
      failed_step: step
    )
  end

  # The attempt is gated on the plan for its own Step and Run. A workflow-level
  # shape (here a stale grader-loop stop marker, which nothing clears) used to
  # replace that plan at execution, so the retry ran with the shape's target
  # and flags and was recorded as the shape's operator-only recovery.
  it "executes and records the plan it gated on, not a workflow-level shape" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    workflow.set_artifact!(GraderLoopProgress::STOP_ARTIFACT_KEY, { "reason" => "an earlier loop stopped" })
    allow(RetryFailedStepEnqueuer).to receive(:call).and_call_original

    described_class.perform_now(attempt.id)

    expect(RetryFailedStepEnqueuer).to have_received(:call).with(hash_including(failed_step: step))
    expect(RecoveryIntervention.where(job: job).pluck(:recovery_kind)).not_to include("no_progress")
  end

  it "releases a pending attempt when retry execution crashes" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    failure = ArgumentError.new("broken retry")
    allow(RetryFailedStepEnqueuer).to receive(:call).and_raise(failure)

    expect {
      described_class.perform_now(attempt.id)
    }.to raise_error(ArgumentError) { |error| expect(error).to equal(failure) }

    expect(attempt.reload.skipped_reason).to include(failure.class.name, failure.message)
  end

  it "disables provider resume for agent-resume-unavailable failed-step attempts" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    attempt.update!(failure_classification: "agent_resume_unavailable")

    described_class.perform_now(attempt.id)

    retry_run = step.runs.order(:created_at).last
    expect(retry_run.parent_session_id).to eq(Steps::Base::DISABLE_AGENT_RESUME)
  end

  it "honors the operator-only recovery plan for a provider-auth failure" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    attempt.update!(failure_classification: ProviderAuthFailure::CLASSIFICATION)
    attempt.run.create_run_failure_classification!(
      classification: ProviderAuthFailure::CLASSIFICATION,
      retryable: false, confidence: 1.0, classified_at: Time.current
    )
    attempt.run.create_run_diagnostic!(
      error_class: "CodexInvocation::Error",
      error_message: "provider authentication expired",
      problem_code: ProviderAuthFailure::CLASSIFICATION
    )
    attempt.run.association(:run_failure_classification).reset
    allow(RetryWorkflowEnqueuer).to receive(:call)
    allow(RetryFailedStepEnqueuer).to receive(:call)

    described_class.perform_now(attempt.id)

    expect(RetryWorkflowEnqueuer).not_to have_received(:call)
    expect(RetryFailedStepEnqueuer).not_to have_received(:call)
    expect(attempt.reload.skipped_reason).to eq("failure is not retryable: provider_auth_expired")
  end

  # Regression: a reviewer's content refusal was resumed in the same provider
  # session four times and refused identically each time.
  describe "a content refusal" do
    let(:attempt) do
      failed_attempt!(retry_kind: "resume_failed_step").tap do |a|
        a.update!(failure_classification: ProviderContentRefusal::CLASSIFICATION)
        a.run.update!(agent_provider: "codex")
        a.run.create_run_failure_classification!(
          classification: ProviderContentRefusal::CLASSIFICATION,
          retryable: true, confidence: 1.0, classified_at: Time.current
        )
        a.run.create_run_diagnostic!(
          error_class: "AgentInvocation::Error",
          error_message: "provider refused this content",
          problem_code: ProviderContentRefusal::CLASSIFICATION
        )
        a.run.association(:run_failure_classification).reset
      end
    end

    it "reruns the failed step on another provider in a fresh session" do
      allow(ProviderRouting::Resolver).to receive(:call)
        .and_return([ double(provider: "codex"), double(provider: "claude") ])
      allow(App::ProviderAvailability).to receive(:for_user).and_return(nil)
      allow(RetryFailedStepEnqueuer).to receive(:call)
        .and_return(RetryFailedStepEnqueuer::Result.new(run: nil, workflow: workflow, step: nil, error: nil))

      described_class.perform_now(attempt.id)

      expect(RetryFailedStepEnqueuer).to have_received(:call).with(
        hash_including(workflow: workflow, agent_provider: "claude", disable_session_resume: true)
      )
    end

    it "does not retry into the same provider when no other is available" do
      allow(ProviderRouting::Resolver).to receive(:call).and_return([ double(provider: "codex") ])
      allow(RetryFailedStepEnqueuer).to receive(:call)

      described_class.perform_now(attempt.id)

      expect(RetryFailedStepEnqueuer).not_to have_received(:call)
    end
  end

  it "starts a fresh workflow when a failed-step attempt requires workspace reconstruction" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    workflow.set_artifact!("workspace_recovery_failure", {
      "classification" => "workspace_recovery_failed",
      "retryable" => true
    })
    result = RetryWorkflowEnqueuer::Result.new(workflow: instance_double(Workflow), error: nil, circuit: nil)
    allow(RetryWorkflowEnqueuer).to receive(:call).and_return(result)
    allow(RetryFailedStepEnqueuer).to receive(:call)

    described_class.perform_now(attempt.id)

    expect(RetryWorkflowEnqueuer).to have_received(:call).with(
      job: job,
      agent_provider: "claude",
      artifacts: { "auto_retry_attempt_id" => attempt.id },
      provider_validation: :none,
      automatic: true
    )
    expect(RetryFailedStepEnqueuer).not_to have_received(:call)
  end

  it "uses RetryWorkflowEnqueuer for retry-workflow attempts" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    result = RetryWorkflowEnqueuer::Result.new(workflow: instance_double(Workflow), error: nil, circuit: nil)
    allow(RetryWorkflowEnqueuer).to receive(:call).and_return(result)

    described_class.perform_now(attempt.id)

    expect(RetryWorkflowEnqueuer).to have_received(:call).with(
      job: job,
      agent_provider: "claude",
      artifacts: { "auto_retry_attempt_id" => attempt.id },
      provider_validation: :none,
      automatic: true
    )
    expect(attempt.reload.performed_at).to be_present
  end

  it "records a plan-driven in-place retry as failed_step and releases the fresh-workflow slot" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    workflow.update!(cleaned_up_at: nil)
    run.update!(agent_outcome: "timeout")
    run.create_run_failure_classification!(
      classification: "timeout", retryable: true, confidence: 1.0,
      reason: "execution timed out", classified_at: Time.current
    )

    described_class.perform_now(attempt.id)

    expect(attempt.reload).to have_attributes(
      retry_kind: "failed_step", retry_workflow_uniqueness_key: nil
    )
    expect(attempt.performed_at).to be_present
    expect(job.reload).to be_running
    expect(RecoveryIntervention.last).to have_attributes(
      source_workflow: workflow, resulting_workflow: workflow, recovery_mode: "failed_step"
    )
  end

  # Regression: the reconciler repairs a PR branch that moved before pr_open
  # pushed by retrying the workflow, but the retryability recheck skipped the
  # attempt as "not retryable: branch_diverged" and the Job stayed failed.
  it "performs a reconciler retry for a diverged PR branch it was scheduled to repair" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    attempt.update!(failure_classification: "branch_diverged")
    allow(RunFailureClassifier).to receive(:persist!)
      .and_return(RunFailureClassifier::Result.new(classification: "branch_diverged", confidence: 0.95, retryable: false, reason: "The PR branch changed.", diagnostic_summary: nil, classifier_inputs: {}))
    result = RetryWorkflowEnqueuer::Result.new(workflow: instance_double(Workflow), error: nil, circuit: nil)
    allow(RetryWorkflowEnqueuer).to receive(:call).and_return(result)

    described_class.perform_now(attempt.id)

    expect(RetryWorkflowEnqueuer).to have_received(:call)
    expect(attempt.reload.skipped_reason).to be_nil
    expect(attempt.performed_at).to be_present
  end

  it "uses the plan's fresh-session recovery for the failed agentic step" do
    attempt, agent_step, _agent_run = failed_agentic_attempt!(retry_kind: "resume_failed_step")

    expect {
      described_class.perform_now(attempt.id)
    }.to change { agent_step.runs.count }.by(1)

    expect(attempt.reload.performed_at).to be_present
    expect(workflow.reload).to be_running
    expect(agent_step.reload).to be_queued

    resumed_run = agent_step.runs.order(:created_at).last
    expect(resumed_run.parent_session_id).to eq(Steps::Base::DISABLE_AGENT_RESUME)
    expect(resumed_run.agent_provider).to eq("claude")
    expect(resumed_run.workflow_id).to eq(workflow.id)
  end

  it "does not provider-resume a resume-failed-step attempt when provider resume is unavailable" do
    attempt, agent_step, _agent_run = failed_agentic_attempt!(retry_kind: "resume_failed_step")
    attempt.update!(failure_classification: "agent_resume_unavailable")

    described_class.perform_now(attempt.id)

    retry_run = agent_step.runs.order(:created_at).last
    expect(retry_run.parent_session_id).to eq(Steps::Base::DISABLE_AGENT_RESUME)
    expect(retry_run.prompt).to eq(attempt.run.prompt)
  end

  it "does not resume the same provider session after Codex context-window exhaustion" do
    attempt, agent_step, agent_run = failed_agentic_attempt!(retry_kind: "resume_failed_step")
    attempt.update!(agent_provider: "codex", failure_classification: "mcp_sidecar_failure")
    agent_run.update_columns(agent_provider: "codex", agent_outcome: ProviderPromptTooLong::OUTCOME)
    RunDiagnostic.create!(
      run: agent_run,
      error_class: "Steps::Base::StepFailed",
      error_message: "agent didn't call submit_visual_review"
    )
    JobLog.append!(
      run: agent_run,
      chunk: "[codex error] Codex ran out of room in the model's context window. Start a new thread or clear earlier history before retrying.",
      kind: "system"
    )

    expect {
      described_class.perform_now(attempt.id)
    }.not_to change { agent_step.runs.count }

    expect(attempt.reload.skipped_reason).to eq("failure is not retryable: provider_prompt_too_long (was mcp_sidecar_failure)")
    expect(attempt.performed_at).to be_nil
    expect(agent_run.run_failure_classification.reload).to have_attributes(
      classification: "provider_prompt_too_long",
      retryable: false
    )
  end

  it "clears same-attempt backoff when the retry is skipped as non-retryable" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    unit = workflow.work_unit
    unit.work_intent.update!(state: "failed")
    unit.update!(
      state: "blocked",
      blocked_reason: "auto_retry_backoff",
      blocked_until: 5.minutes.ago,
      blocked_details: {
        "auto_retry_attempt_id" => attempt.id,
        "retry_kind" => attempt.retry_kind,
        "failure_classification" => attempt.failure_classification
      }
    )
    RunDiagnostic.create!(
      run: run,
      error_class: "Steps::Base::StepFailed",
      error_message: "provider authentication expired",
      problem_code: "provider_auth_expired"
    )
    allow(WorkEngine::Reconciler).to receive(:request)

    described_class.perform_now(attempt.id)

    expect(attempt.reload.skipped_reason).to eq("failure is not retryable: provider_auth_expired (was worker_died)")
    expect(unit.reload).to have_attributes(state: "failed", blocked_reason: nil, blocked_until: nil, blocked_details: {})
    expect(unit.work_unit_locks.active).to be_empty
    expect(WorkEngine::Reconciler).not_to have_received(:request)
  end

  it "falls back to a retry workflow when a failed-step retry lost its workspace" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    workflow.update!(cleaned_up_at: Time.current)
    result = RetryWorkflowEnqueuer::Result.new(workflow: instance_double(Workflow), error: nil, circuit: nil)
    allow(RetryWorkflowEnqueuer).to receive(:call).and_return(result)

    described_class.perform_now(attempt.id)

    expect(RetryWorkflowEnqueuer).to have_received(:call).with(
      job: job,
      agent_provider: "claude",
      artifacts: { "auto_retry_attempt_id" => attempt.id },
      provider_validation: :none,
      automatic: true
    )
    expect(attempt.reload.performed_at).to be_present
  end

  it "records skipped attempts when the retry primitive rejects the run" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    allow(RetryWorkflowEnqueuer).to receive(:call).and_return(
      RetryWorkflowEnqueuer::Result.new(workflow: nil, error: "A Run is already in progress", circuit: nil)
    )

    described_class.perform_now(attempt.id)

    expect(attempt.reload.skipped_reason).to eq("A Run is already in progress")
    expect(attempt.performed_at).to be_nil
  end

  it "records skipped failed-step attempts when the retry primitive rejects the run" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    allow(RetryFailedStepEnqueuer).to receive(:call).and_return(
      RetryFailedStepEnqueuer::Result.new(run: nil, workflow: workflow, step: step, error: "No failed step to retry.")
    )

    described_class.perform_now(attempt.id)

    expect(attempt.reload.skipped_reason).to eq("No failed step to retry.")
    expect(attempt.performed_at).to be_nil
  end

  it "retries failed steps with the provider recorded on the retry attempt" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    attempt.update!(agent_provider: "codex")
    allow(RetryFailedStepEnqueuer).to receive(:call).and_return(
      RetryFailedStepEnqueuer::Result.new(run: instance_double(Run), workflow: workflow, step: step, error: nil)
    )

    described_class.perform_now(attempt.id)

    expect(RetryFailedStepEnqueuer).to have_received(:call).with(
      workflow: workflow,
      agent_provider: "codex",
      disable_session_resume: true,
      restart_grade_loop: false,
      failed_step: step
    )
    expect(attempt.reload.performed_at).to be_present
  end

  it "reschedules failed-step attempts when another active WorkUnit owns the lock" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    allow(RetryFailedStepEnqueuer).to receive(:call).and_return(
      RetryFailedStepEnqueuer::Result.new(
        run: nil,
        workflow: workflow,
        step: step,
        error: "copy no longer drives the result",
        reason_code: RetryFailedStepEnqueuer::ACTIVE_WORK_LOCK_ERROR
      )
    )

    expect {
      described_class.perform_now(attempt.id)
    }.to have_enqueued_job(described_class).with(attempt.id)

    expect(attempt.reload.skipped_reason).to be_nil
    expect(attempt.performed_at).to be_nil
    expect(attempt.scheduled_at).to be > Time.current
    expect(workflow.reload).to be_failed
  end

  %w[failed_step fresh_session].each do |kind|
    it "reschedules #{kind} attempts before reopening when another active WorkUnit owns the job lock" do
      attempt = failed_attempt!(retry_kind: kind)
      workflow.work_unit.mark_terminal!("failed")
      owner_workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: job)

      expect {
        described_class.perform_now(attempt.id)
      }.to have_enqueued_job(described_class).with(attempt.id)

      expect(attempt.reload.skipped_reason).to be_nil
      expect(attempt.performed_at).to be_nil
      expect(attempt.scheduled_at).to be > Time.current
      expect(workflow.reload).to be_failed
      expect(owner_workflow.work_unit.reload).to be_queued
    end
  end

  it "defers worker-died retries while the failed host still has critical pressure" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    workflow.update!(worker_hostname: "worker-critical")
    WorkerHostHealthSample.create!(
      hostname: "worker-critical",
      role: "worker",
      version: "test",
      observed_at: Time.current,
      memory_used_percent: 97.0,
      raw_metrics: {}
    )
    allow(RetryWorkflowEnqueuer).to receive(:call)

    expect {
      described_class.perform_now(attempt.id)
    }.to have_enqueued_job(described_class).with(attempt.id)

    attempt.reload
    expect(attempt.performed_at).to be_nil
    expect(attempt.skipped_reason).to be_nil
    expect(attempt.failed_worker_hostname).to eq("worker-critical")
    expect(attempt.failed_worker_health_level).to eq("critical")
    expect(attempt.failed_worker_health_reasons).to include("memory 97.0% >= 95%")
    expect(attempt.failed_worker_sample_observed_at).to be_present
    expect(attempt.failed_worker_retry_deferred_until.to_i).to eq(attempt.scheduled_at.to_i)
    expect(attempt.failed_worker_retry_context).to include(
      "reason" => "failed_worker_host_still_critical",
      "failed_worker_hostname" => "worker-critical",
      "retry_kind" => "retry_workflow",
      "workflow_id" => workflow.id,
      "run_id" => run.id
    )
    expect(job.workflows.count).to eq(1)
    expect(RetryWorkflowEnqueuer).not_to have_received(:call)
  end

  # Regression: this check only looked for a *later* successful workflow, so a
  # retry whose own source then succeeded passed it, started, and was
  # cancelled by the reconciler moments later -- leaving a requested
  # WorkIntent behind that the launcher materialized again and again.
  it "skips an attempt whose own source workflow has since succeeded" do
    attempt = failed_attempt!(retry_kind: "resume_failed_step")
    workflow.update_columns(state: "succeeded", finished_at: Time.current)
    job.update_columns(state: "approved")
    allow(RetryFailedStepEnqueuer).to receive(:call)

    described_class.perform_now(attempt.id)

    expect(attempt.reload.skipped_reason).to eq("source workflow was already superseded by a successful workflow")
    expect(attempt.performed_at).to be_nil
    expect(RetryFailedStepEnqueuer).not_to have_received(:call)
  end

  # The reconciler's CancelStaleAutoRetryWorkflow also treats a source whose
  # branch divergence was recovered by the current PR branch as superseded;
  # this check did not. A retry the operator kept through "retry from the
  # current PR branch" left pending attempts alive, one fired, passed this
  # check, launched, and was cancelled as stale -- the same disagreement the
  # source-succeeded case above had, with the same relaunch loop behind it.
  it "skips an attempt whose source divergence was recovered by the current PR branch" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    workflow.set_artifact!("branch_divergence_recovery", { "action" => "superseded_by_current_pr_branch" })
    allow(RetryWorkflowEnqueuer).to receive(:call)

    described_class.perform_now(attempt.id)

    expect(attempt.reload.skipped_reason).to eq("source workflow was already superseded by a successful workflow")
    expect(RetryWorkflowEnqueuer).not_to have_received(:call)
  end

  it "skips stale attempts after a newer workflow has already succeeded" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    Workflow.create!(
      job: job,
      trigger_kind: "retry",
      state: "succeeded",
      created_at: workflow.finished_at + 1.minute,
      started_at: workflow.finished_at + 1.minute,
      finished_at: workflow.finished_at + 2.minutes
    )
    job.update!(state: "implemented")
    allow(RetryWorkflowEnqueuer).to receive(:call)

    described_class.perform_now(attempt.id)

    expect(attempt.reload.skipped_reason).to eq("source workflow was already superseded by a successful workflow")
    expect(attempt.performed_at).to be_nil
    expect(RetryWorkflowEnqueuer).not_to have_received(:call)
  end

  it "does not treat a newer successful rebase as superseding an active repair retry" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    workflow.update_columns(trigger_kind: "ci_failure")
    Workflow.create!(
      job: job,
      trigger_kind: "rebase",
      state: "succeeded",
      created_at: workflow.finished_at + 1.minute,
      started_at: workflow.finished_at + 1.minute,
      finished_at: workflow.finished_at + 2.minutes
    )
    allow(RetryWorkflowEnqueuer).to receive(:call).and_return(
      RetryWorkflowEnqueuer::Result.new(workflow: instance_double(Workflow), error: nil, circuit: nil)
    )

    described_class.perform_now(attempt.id)

    expect(attempt.reload).to have_attributes(performed_at: be_present, skipped_reason: nil)
    expect(RetryWorkflowEnqueuer).to have_received(:call)
  end

  it "treats newer successful validation as superseding an active repair retry" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    workflow.update_columns(trigger_kind: "ci_failure")
    validated = Workflow.create!(
      job: job,
      trigger_kind: "retry",
      state: "succeeded",
      created_at: workflow.finished_at + 1.minute,
      started_at: workflow.finished_at + 1.minute,
      finished_at: workflow.finished_at + 2.minutes
    )
    validated.steps.create!(kind: "grader_collect", position: 0, state: "succeeded")
    allow(RetryWorkflowEnqueuer).to receive(:call)

    described_class.perform_now(attempt.id)

    expect(attempt.reload.skipped_reason).to eq("source workflow was already superseded by a successful workflow")
    expect(attempt.performed_at).to be_nil
    expect(RetryWorkflowEnqueuer).not_to have_received(:call)
  end

  # Regression: a retry_workflow attempt for an older failed retry fired after
  # a newer retry and its checkpoint resume (prepare + pr_open, no grader) had
  # implemented the Job. The resume is not a validating Workflow, so the
  # validation rule kept the older failure live and the attempt launched a
  # fresh retry that re-implemented finished work.
  it "skips a retry_workflow attempt whose source a newer whole-Job attempt replaced" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    workflow.update_columns(trigger_kind: "retry")
    newer = Workflow.create!(
      job: job, trigger_kind: "retry", state: "failed",
      created_at: workflow.finished_at + 1.minute, finished_at: workflow.finished_at + 10.minutes
    )
    newer.steps.create!(kind: "grader_collect", position: 0, state: "succeeded")
    newer.steps.create!(kind: "pr_open", position: 1, state: "failed")
    resume = Workflow.create!(
      job: job, trigger_kind: "retry", state: "succeeded",
      created_at: workflow.finished_at + 15.minutes, finished_at: workflow.finished_at + 20.minutes
    )
    resume.steps.create!(kind: "prepare", position: 0, state: "succeeded")
    resume.steps.create!(kind: "pr_open", position: 1, state: "succeeded")
    job.update_columns(state: "implemented")
    allow(RetryWorkflowEnqueuer).to receive(:call)

    expect { described_class.perform_now(attempt.id) }.not_to change(Workflow, :count)

    expect(attempt.reload.skipped_reason)
      .to eq("source workflow was already superseded by newer attempt Workflow ##{newer.id} (failed)")
    expect(attempt.performed_at).to be_nil
    expect(RetryWorkflowEnqueuer).not_to have_received(:call)
    expect(AutoRetryAttempt.skip_reason_category(attempt.skipped_reason_code)).to eq("source_workflow_superseded")
  end

  it "still launches the retry while the only newer attempt is the one answering this source" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    workflow.update_columns(trigger_kind: "retry")
    answer = Workflow.create!(job: job, trigger_kind: "retry", state: "queued", created_at: workflow.finished_at + 1.minute)
    answer.set_artifact!("auto_retry_attempt_id", attempt.id)

    expect(Workflows::AutoRetrySupersession.superseded?(workflow)).to be(false)
    expect(attempt.stale_pending_reason).to be_nil
  end

  it "skips pending attempts for terminal jobs" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    job.update_columns(state: "closed", closure_reason: "pr_merged")
    allow(RetryWorkflowEnqueuer).to receive(:call)

    described_class.perform_now(attempt.id)

    expect(attempt.reload.skipped_reason).to eq("job is terminal")
    expect(attempt.performed_at).to be_nil
    expect(RetryWorkflowEnqueuer).not_to have_received(:call)
  end

  it "skips stale provider-delay attempts when fresh classification no longer matches" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    run.update_columns(agent_outcome: nil)
    attempt.update!(failure_classification: "rate_limited")
    RunFailureClassification.create!(
      run: run,
      classification: "rate_limited",
      retryable: true,
      confidence: 0.9,
      reason: "stale deployed classifier result",
      classified_at: 20.minutes.ago
    )
    RunDiagnostic.create!(
      run: run,
      error_class: "GitRunner::GitError",
      error_message: "fatal: ambiguous argument 'HEAD': unknown revision or path not in the working tree."
    )

    expect {
      described_class.perform_now(attempt.id)
    }.not_to change { step.runs.count }

    expect(attempt.reload.skipped_reason).to eq("failure classification changed from rate_limited to git_failure before retry")
    expect(attempt.performed_at).to be_nil
    expect(run.run_failure_classification.reload.classification).to eq("git_failure")
  end

  it "skips stale turn_failed attempts when fresh classification shows expired provider auth" do
    attempt, agent_step, agent_run = failed_agentic_attempt!(retry_kind: "resume_failed_step")
    attempt.update!(failure_classification: "turn_failed")
    agent_run.update_columns(agent_provider: "codex", agent_outcome: ProviderAuthFailure::OUTCOME)
    RunDiagnostic.create!(
      run: agent_run,
      error_class: "CodexInvocation::Error",
      error_message: "Failed to refresh token: auth error code: token_expired"
    )
    allow(WorkEngine::Reconciler).to receive(:request)

    expect {
      described_class.perform_now(attempt.id)
    }.not_to change { agent_step.runs.count }

    expect(attempt.reload.skipped_reason).to eq("failure is not retryable: provider_auth_expired (was turn_failed)")
    expect(attempt.performed_at).to be_nil
    expect(agent_run.run_failure_classification.reload).to have_attributes(
      classification: "provider_auth_expired",
      retryable: false
    )
    # Deliberately NOT re-requested: a permanent verdict has nothing to
    # reconcile toward, and asking planned another retry immediately.
    expect(WorkEngine::Reconciler).not_to have_received(:request)
  end

  # Runs 121870/121914 produced ~460,000 attempts at two per second. The skip
  # wrote a budget-exempt reason, so attempt_number never left 1, the planner
  # always saw budget available, and the reconciler request at the end of the
  # skip kicked off the next round immediately.
  describe "a failure that was never retryable" do
    it "charges the retry budget so the planner runs out instead of spinning" do
      attempt, _agent_step, agent_run = failed_agentic_attempt!(retry_kind: "resume_failed_step")
      attempt.update!(failure_classification: "turn_failed")
      agent_run.update_columns(agent_provider: "codex", agent_outcome: ProviderAuthFailure::OUTCOME)
      RunDiagnostic.create!(
        run: agent_run,
        error_class: "CodexInvocation::Error",
        error_message: "Failed to refresh token: auth error code: token_expired"
      )

      described_class.perform_now(attempt.id)

      attempt.reload
      counted = AutoRetryAttempt.charged_for(
        job: job,
        agent_provider: attempt.agent_provider,
        failure_classification: attempt.failure_classification
      )
      expect(counted).to include(attempt)
    end

    it "does not report a change that did not happen" do
      attempt, _agent_step, agent_run = failed_agentic_attempt!(retry_kind: "resume_failed_step")
      attempt.update!(failure_classification: "provider_auth_expired")
      agent_run.update_columns(agent_provider: "codex", agent_outcome: ProviderAuthFailure::OUTCOME)
      RunDiagnostic.create!(
        run: agent_run,
        error_class: "CodexInvocation::Error",
        error_message: "Failed to refresh token: auth error code: token_expired"
      )

      described_class.perform_now(attempt.id)

      expect(attempt.reload.skipped_reason).to eq("failure is not retryable: provider_auth_expired")
      expect(attempt.skipped_reason).not_to include("changed")
    end

    it "clears same-attempt backoff without re-requesting the reconciler" do
      attempt, _agent_step, agent_run = failed_agentic_attempt!(retry_kind: "resume_failed_step")
      attempt.update!(failure_classification: "provider_auth_expired")
      agent_run.update_columns(agent_provider: "codex", agent_outcome: ProviderAuthFailure::OUTCOME)
      RunDiagnostic.create!(
        run: agent_run,
        error_class: "CodexInvocation::Error",
        error_message: "Failed to refresh token: auth error code: token_expired"
      )
      allow(WorkUnits::AutoRetryBackoff).to receive(:clear!)
      allow(WorkEngine::Reconciler).to receive(:request)

      described_class.perform_now(attempt.id)

      expect(WorkUnits::AutoRetryBackoff).to have_received(:clear!).with(attempt)
      expect(WorkEngine::Reconciler).not_to have_received(:request)
    end
  end

  it "skips stale usage-limit attempts when a default-provider job now resolves to another provider" do
    attempt = failed_attempt!(retry_kind: "failed_step")
    attempt.update!(failure_classification: ProviderUsageLimit::CLASSIFICATION, scheduled_at: 1.hour.from_now)
    job.update!(job_provider_setting: "default")
    job.user.update_columns(agent_provider: "codex", codex_api_key: "ck-test")
    allow(WorkEngine::Reconciler).to receive(:request)
    allow(RetryFailedStepEnqueuer).to receive(:call)

    described_class.perform_now(attempt.id)

    expect(attempt.reload.skipped_reason).to eq("default provider changed from claude to codex; reconciler will retry with codex")
    expect(attempt.performed_at).to be_nil
    expect(RetryFailedStepEnqueuer).not_to have_received(:call)
    expect(WorkEngine::Reconciler).to have_received(:request).with(source: "AutoRetryJob", job: job)
  end

  it "reschedules the same attempt when the provider circuit is still open" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    retry_after = 10.minutes.from_now
    open_circuit = ProviderCircuitBreaker::Decision.new(
      provider: "claude",
      open: true,
      reason: "provider transient failures",
      retry_after: retry_after,
      failure_count: 5,
      job_count: 3,
      signature: nil
    )
    allow(ProviderCircuitBreaker).to receive(:call).and_return(open_circuit)

    expect {
      described_class.perform_now(attempt.id)
    }.to have_enqueued_job(described_class).with(attempt.id)

    expect(attempt.reload.scheduled_at.to_i).to eq(retry_after.to_i)
    expect(attempt.skipped_reason).to be_nil
    expect(attempt.performed_at).to be_nil
    expect(job.workflows.count).to eq(1)
  end

  it "lets retry-as-new-workflow attempts reach workflow admission when failover is configured" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    open_circuit = ProviderCircuitBreaker::Decision.new(
      provider: "claude",
      open: true,
      reason: "provider transient failures",
      retry_after: 10.minutes.from_now,
      failure_count: 5,
      job_count: 3,
      signature: nil
    )
    result = RetryWorkflowEnqueuer::Result.new(workflow: instance_double(Workflow), error: nil, circuit: nil)
    allow(ProviderCircuitBreaker).to receive(:call).and_return(open_circuit)
    ProviderRoutingRule.create!(
      scope_type: "user",
      scope_id: job.user_id,
      task_key: "retry",
      candidates: [ { "provider" => "claude" }, { "provider" => "codex" } ]
    )
    allow(RetryWorkflowEnqueuer).to receive(:call).and_return(result)

    described_class.perform_now(attempt.id)

    expect(RetryWorkflowEnqueuer).to have_received(:call).with(
      job: job,
      agent_provider: "claude",
      artifacts: { "auto_retry_attempt_id" => attempt.id },
      provider_validation: :none,
      automatic: true
    )
    expect(attempt.reload.performed_at).to be_present
  end

  # The circuit check is skipped for a fresh-workflow retry because routing can
  # fail over to another provider. A retry that then runs in place on the
  # failed provider never gets that failover: it must not start on a provider
  # whose circuit is open.
  it "never retries in place on a provider whose circuit it skipped for a failover" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    workflow.update_columns(cleaned_up_at: nil)
    open_circuit = ProviderCircuitBreaker::Decision.new(
      provider: "claude", open: true, reason: "provider transient failures",
      retry_after: 10.minutes.from_now, failure_count: 5, job_count: 3, signature: nil
    )
    allow(ProviderCircuitBreaker).to receive(:call).and_return(open_circuit)
    ProviderRoutingRule.create!(
      scope_type: "user", scope_id: job.user_id, task_key: "retry",
      candidates: [ { "provider" => "claude" }, { "provider" => "codex" } ]
    )
    allow(RetryWorkflowEnqueuer).to receive(:call)
      .and_return(RetryWorkflowEnqueuer::Result.new(workflow: instance_double(Workflow), error: nil, circuit: nil))
    allow(RetryFailedStepEnqueuer).to receive(:call).and_call_original

    described_class.perform_now(attempt.id)

    expect(RetryFailedStepEnqueuer).not_to have_received(:call).with(hash_including(agent_provider: "claude"))
    expect(attempt.reload).to have_attributes(skipped_reason: nil, performed_at: nil)
    expect(attempt.scheduled_at.to_i).to eq(open_circuit.retry_after.to_i)
  end

  it "reschedules the same attempt when RetryWorkflowEnqueuer returns a circuit-open result" do
    attempt = failed_attempt!(retry_kind: "retry_workflow")
    retry_after = 10.minutes.from_now
    open_circuit = ProviderCircuitBreaker::Decision.new(
      provider: "claude",
      open: true,
      reason: "provider transient failures",
      retry_after: retry_after,
      failure_count: 5,
      job_count: 3,
      signature: nil
    )
    closed_circuit = ProviderCircuitBreaker::Decision.new(
      provider: "claude",
      open: false,
      reason: "provider healthy",
      retry_after: nil,
      failure_count: 0,
      job_count: 0,
      signature: nil
    )
    allow(ProviderCircuitBreaker).to receive(:call).and_return(closed_circuit)
    allow(RetryWorkflowEnqueuer).to receive(:call).and_return(
      RetryWorkflowEnqueuer::Result.new(
        workflow: nil,
        error: "Claude appears degraded until #{retry_after.to_fs(:db)}; automatic retries are paused.",
        circuit: open_circuit
      )
    )

    expect {
      described_class.perform_now(attempt.id)
    }.to have_enqueued_job(described_class).with(attempt.id)

    expect(attempt.reload.scheduled_at.to_i).to eq(retry_after.to_i)
    expect(attempt.skipped_reason).to be_nil
    expect(attempt.performed_at).to be_nil
    expect(job.workflows.count).to eq(1)
  end
  # The relaunch MergeTrainFailureHandler schedules when it keeps an assembled
  # train alive. Every one of these guards exists because an active train with
  # no runtime is wedged landing: nothing dispatches a replacement while it is
  # active, and the stale-train reaper's verdict ("no active Workflow or
  # WorkUnit owns it") buries whatever actually failed.
  describe "a preserved merge train" do
    let(:epic) { Factories.epic(user: job.user, repository: job.repository) }

    def preserved_train_attempt!(step_kind: "merge_train_assemble", classification: "application_error", retryable: false)
      train = MergeTrain.create!(
        epic: epic, repository: job.repository, base_branch: "main",
        integration_branch: "syrus/merge-train-epic-#{epic.id}-x"
      )
      MergeTrainMember.create!(merge_train: train, job: job, position: 0)
      # The Job's implementation WorkUnit is done by the time it is a train
      # member; leaving it active would make the relaunch defer to it as the
      # owner of `job:<id>`.
      WorkUnit.joins(:work_unit_locks).where(work_unit_locks: { lock_key: "job:#{job.id}" }).update_all(state: "succeeded")
      train_workflow = Workflow.create!(
        job: job, trigger_kind: "merge_train", state: "failed",
        artifacts: { "merge_train_id" => train.id },
        failure_reason: "merge_train: assemble lost the landing lock"
      )
      train_step = Step.create!(
        workflow: train_workflow, kind: step_kind, state: "failed", position: 1,
        details: { "remediation" => "resume_step" }
      )
      train_run = Run.create!(
        job: job, step: train_step, trigger_kind: "merge_train",
        state: "failed", agent_provider: "claude", finished_at: Time.current
      )
      RunFailureClassification.create!(
        run: train_run, classification: classification, retryable: retryable,
        confidence: 0.9, reason: "Operator review is required.", classified_at: Time.current
      )
      attempt = AutoRetryAttempt.create!(
        job: job, workflow: train_workflow, run: train_run, agent_provider: "claude",
        failure_classification: classification,
        retry_kind: AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND,
        attempt_number: 1, scheduled_at: Time.current
      )
      [ attempt, train, train_workflow, train_step ]
    end

    it "resumes the preserved workflow in place instead of rebuilding the train" do
      attempt, train, train_workflow, train_step = preserved_train_attempt!

      expect {
        described_class.perform_now(attempt.id)
      }.to change { train_step.runs.count }.by(1)

      expect(attempt.reload.performed_at).to be_present
      expect(train_workflow.reload).to be_running
      expect(train_step.reload).to be_queued
      expect(train.reload).not_to be_terminal
      expect(MergeTrain.count).to eq(1)
    end

    # The failures that earn preservation -- a lost landing lock, a base that
    # moved, no capable worker -- are all classified non-retryable. The generic
    # guard would skip exactly the attempts the train is waiting on.
    it "is not skipped for being non-retryable" do
      attempt, = preserved_train_attempt!

      described_class.perform_now(attempt.id)

      expect(attempt.reload.skipped_reason).to be_nil
      expect(attempt.performed_at).to be_present
    end

    # Regression: landing_validation_unproven's remediation is
    # restart_workflow, so the relaunch took the fresh-workflow branch, which
    # refuses a Job that is landing ("already approved for landing"); the
    # train was then torn down and its members lost their approval.
    it "relaunches the land step of a landing Job whose failure asks for a workflow restart" do
      attempt, train, train_workflow, train_step = preserved_train_attempt!(
        step_kind: "merge_train_land", classification: "landing_validation_unproven", retryable: true
      )
      job.update_columns(state: "landing")

      workflows_before = job.workflows.count
      expect {
        described_class.perform_now(attempt.id)
      }.to change { train_step.runs.count }.by(1)
      expect(job.workflows.count).to eq(workflows_before)

      expect(attempt.reload.skipped_reason).to be_nil
      expect(attempt.performed_at).to be_present
      expect(train.reload).not_to be_terminal
      expect(train_workflow.reload).to be_running
    end

    it "tears the train down when the preserved workspace has been swept" do
      attempt, train, train_workflow, = preserved_train_attempt!
      train_workflow.update_columns(cleaned_up_at: Time.current)
      stub_request(:delete, %r{https://api.github.com/repos/#{job.repository.slug}/git/refs/heads/}).to_return(status: 204)

      described_class.perform_now(attempt.id)

      expect(train.reload).to be_terminal
      expect(train.failure_reason).to include("assemble lost the landing lock")
      expect(attempt.reload.skipped_reason).to include("could not be relaunched")
    end

    it "does nothing to a train that is already terminal" do
      attempt, train, = preserved_train_attempt!
      train.update!(state: "failed", finished_at: Time.current)

      described_class.perform_now(attempt.id)

      expect(attempt.reload.skipped_reason).to include("no longer active")
      expect(train.reload.finished_at).to be_present
    end
  end

  # A WAIT on a typed probe is not an attempt: while the dependency's probe
  # fails, the one attempt the ladder already charged waits, and nothing else
  # moves (formal/SyrusModel/ProbeWait.lean wait_never_advances_ladder).
  describe "waiting on a typed probe" do
    let(:now) { Time.zone.parse("2026-12-24 12:00:00") }

    def network_attempt!
      run.update_columns(state: "failed", agent_provider: "claude", finished_at: Time.current)
      run.create_run_diagnostic!(error_class: "Steps::Prepare::PrepareFailed",
        problem_code: "prepare_network_transient", problem_provenance: "structured")
      step.update_columns(state: "failed", finished_at: Time.current)
      workflow.update_columns(state: "failed", finished_at: Time.current)
      job.update_columns(state: "failed")
      AutoRetryAttempt.create!(
        job: job, workflow: workflow, run: run, agent_provider: "claude",
        failure_classification: "prepare_network_transient", retry_kind: "failed_step", attempt_number: 1, scheduled_at: now
      )
    end

    def probe_result(status, retry_at: nil)
      Probes::Result.new(probe: :network, status: status, code: (status == :passed ? nil : :network_unreachable), retry_at: retry_at)
    end

    def cursor_for(attempt)
      RepairLadderCursor.lock_for(job: job, agent_provider: "claude", problem_code: attempt.failure_classification)
    end

    before { travel_to(now) }
    after { travel_back }

    it "holds the same attempt while the probe fails, without creating, skipping or charging anything" do
      attempt = network_attempt!
      allow(Probes::Network).to receive(:call).and_return(probe_result(:failed))
      rung = cursor_for(attempt).rung_index

      expect { described_class.perform_now(attempt.id) }
        .not_to change { [ AutoRetryAttempt.count, cursor_for(attempt).rung_index, cursor_for(attempt).waits_used ] }
        .from([ 1, rung, 0 ])

      attempt.reload
      expect(attempt).to have_attributes(performed_at: nil, skipped_reason: nil, probe_wait: "network", probe_wait_started_at: now)
      expect(attempt.scheduled_at).to eq(now + ProbeWait::POLL_INTERVAL)
    end

    it "reschedules the attempt for the probe's own retry time" do
      attempt = network_attempt!
      retry_at = now + 20.minutes
      allow(Probes::Network).to receive(:call).and_return(probe_result(:failed, retry_at: retry_at))

      expect { described_class.perform_now(attempt.id) }.to have_enqueued_job(described_class).with(attempt.id).at(retry_at)
    end

    it "keeps the wait's start across looks, so the wait stays bounded" do
      attempt = network_attempt!
      allow(Probes::Network).to receive(:call).and_return(probe_result(:failed))
      described_class.perform_now(attempt.id)

      travel_to(now + 10.minutes)
      described_class.perform_now(attempt.id)

      expect(attempt.reload.probe_wait_started_at).to eq(now)
    end

    it "lets the attempt run once the probe passes" do
      attempt = network_attempt!
      allow(Probes::Network).to receive(:call).and_return(probe_result(:passed))
      retried = []
      allow_any_instance_of(described_class).to receive(:perform_retry) { |_job, retried_attempt| retried << retried_attempt.id; double(success?: true) }

      described_class.perform_now(attempt.id)

      expect(retried).to eq([ attempt.id ])
      expect(attempt.reload.performed_at).to be_present
    end

    it "lets the attempt run when the wait's cap has run out, so a probe that never clears cannot hold it forever" do
      attempt = network_attempt!
      attempt.update!(probe_wait: "network", probe_wait_started_at: now - RepairLadder::WAIT_CAP - 1.minute)
      allow(Probes::Network).to receive(:call).and_return(probe_result(:failed))
      retried = []
      allow_any_instance_of(described_class).to receive(:perform_retry) { |_job, retried_attempt| retried << retried_attempt.id; double(success?: true) }

      described_class.perform_now(attempt.id)

      expect(retried).to eq([ attempt.id ])
    end

    it "does not wait on a failure that has no declared probe" do
      attempt = network_attempt!
      attempt.update_columns(failure_classification: "worker_died")
      allow(Probes::Network).to receive(:call)

      expect(described_class.new.send(:reschedule_if_probe_failing, attempt)).to be(false)
      expect(Probes::Network).not_to have_received(:call)
    end
  end
end
