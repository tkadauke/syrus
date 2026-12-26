class RetryWorkflowEnqueuer
  # Maintenance workflows that a retry should re-run AS THEMSELVES rather than
  # escalating to the initial chain.
  #
  # Retrying used to always instantiate "retry", whatever had failed. A rebase
  # whose force_push failed therefore re-ran prepare, implement, both reviews,
  # every grader and pr_open -- discarding a finished, PR-opened implementation
  # to recover from a failed push. Re-running the rebase is both correct and
  # orders of magnitude cheaper.
  #
  # Deliberately only the pure-maintenance kinds. auto_merge and merge_train own
  # job lifecycle and have their own retry paths (LandingRetrier), so they
  # are not in scope here.
  SELF_RETRYING_TRIGGER_KINDS = %w[ rebase stack_rebase main_branch_repair ].freeze
  ACTIVE_RETRY_MESSAGE = "A retry workflow is already queued or running for this Job.".freeze

  Result = Data.define(:workflow, :error, :circuit, :reason_code) do
    def initialize(reason_code: nil, **attributes)
      super(reason_code: reason_code, **attributes)
    end

    def success? = workflow.present?
  end

  class ProviderValidation
    MODES = {
      configured: "RetryWorkflowEnqueuer::ProviderValidation::Configured",
      retry_alternate: "RetryWorkflowEnqueuer::ProviderValidation::RetryAlternate",
      none: "RetryWorkflowEnqueuer::ProviderValidation::None"
    }.freeze

    def self.for(mode)
      MODES.fetch(mode.to_sym).constantize
    rescue KeyError
      raise ArgumentError, "unknown retry provider validation: #{mode.inspect}"
    end

    def initialize(job)
      @job = job
    end

    def agent_provider_allowed?(_agent_provider)
      raise NotImplementedError
    end

    private

    attr_reader :job
  end

  class ProviderValidation::Configured < ProviderValidation
    def agent_provider_allowed?(agent_provider)
      job.user.reload.agent_provider_configured?(agent_provider)
    end
  end

  class ProviderValidation::RetryAlternate < ProviderValidation
    def agent_provider_allowed?(agent_provider)
      job.retry_with_agent_providers.include?(agent_provider)
    end
  end

  class ProviderValidation::None < ProviderValidation
    def agent_provider_allowed?(_agent_provider)
      true
    end
  end

  def self.call(...) = new(...).call

  def initialize(job:, agent_provider: nil, artifacts: nil, provider_validation: :configured, automatic: false,
                 resume_checkpoint: true, retry_kind: nil)
    @job = job
    @agent_provider = agent_provider.to_s.presence
    @artifacts = retry_artifacts(artifacts)
    @provider_validation = ProviderValidation.for(provider_validation).new(job)
    @automatic = automatic
    @resume_checkpoint = resume_checkpoint
    @retry_kind = retry_kind.to_s.presence
  end

  def call
    return failure("Runaway protection active — clear by retrying manually.") if automatic? && job.runaway_protection.present?
    # An ingested outside PR is retried by rerunning its ingest graders on the
    # PR head. The generic retry template would start an agent rewriting a
    # contributor's branch.
    return retry_outside_pr_ingest if job.external_pr?

    original_job_state = job.reload.state
    eligibility = RetryWorkflowEligibility.call(job: job)
    reconcile_ready_pr! if eligibility.code == "pr_ready"
    return failure(eligibility.message) unless eligibility.eligible?
    return failure("That agent is not available for retry.", reason_code: "agent_unavailable") unless agent_provider_allowed?
    return circuit_failure if automatic? && provider_circuit.open? && !provider_failover_candidate?

    job.sync_skip_prepare_from_source!

    failure_result = nil
    workflow = nil
    # Epic before Job (NY40): retrying can change the Job's state, which
    # refreshes its Epic. Then reloaded as with_lock would.
    Job.transaction do
      Lineage.lock!(job)
      job.reload(lock: true)
      eligibility = RetryWorkflowEligibility.call(job: job)
      reconcile_ready_pr! if eligibility.code == "pr_ready"
      if eligibility.eligible?
        state_error = prepare_job_state_for_retry
        if state_error
          failure_result = failure(state_error)
        else
          release_blocked_workflow_units!
          workflow = instantiate_retry_workflow
        end
      else
        failure_result = failure(eligibility.message)
      end
    end

    return failure_result if failure_result

    WorkUnits::Launcher.start!(workflow)
    restore_non_failed_retry_state!(original_job_state)
    Result.new(workflow: workflow, error: nil, circuit: nil, reason_code: nil)
  rescue WorkUnits::Launcher::LockConflict
    failure(ACTIVE_RETRY_MESSAGE)
  end

  private

  def retry_outside_pr_ingest
    ingest = ExternalPrIngestRetryEnqueuer.call(job: job)
    Result.new(workflow: ingest.workflow, error: ingest.error, circuit: nil, reason_code: nil)
  end

  attr_reader :job, :agent_provider, :artifacts, :provider_validation

  # A blocked implementation Workflow keeps its WorkUnit, and the job lock,
  # active while it waits for an operator. The retry is that answer, so the
  # blocked attempt is retired here; otherwise the retry collides with its
  # lock and is refused as "already queued or running", which left an
  # agent-blocked Job unretryable by hand or by the reconciler.
  #
  # Its open operator questions are withdrawn with it (F143): a cannot-proceed
  # block files one, and answering it would resume the replaced Workflow.
  def release_blocked_workflow_units!
    job.active_runtime_workflows.select(&:blocked?).each do |blocked_workflow|
      AgentQuestion.active.where(run_id: blocked_workflow.runs.select(:id)).find_each do |question|
        question.withdraw!(source: "retry")
      end
      unit = blocked_workflow.work_unit
      unit.mark_terminal!("cancelled") if unit&.active?
    end
  end

  def retry_artifacts(raw_artifacts)
    WorkflowArtifactSanitizer.without_branch_divergence(raw_artifacts).presence
  end

  def agent_provider_allowed?
    return true if agent_provider.blank?

    provider_validation.agent_provider_allowed?(agent_provider)
  end

  def automatic?
    @automatic
  end

  def effective_agent_provider
    agent_provider.presence || job.workflow_agent_provider
  end

  def provider_circuit
    @provider_circuit ||= ProviderCircuitBreaker.call(
      effective_agent_provider,
      include_logs: false,
      user: job.user,
      provider_account: retry_provider_account
    )
  end

  def retry_provider_account
    workflow = job.latest_workflow
    return workflow.provider_account if workflow&.agent_provider == effective_agent_provider

    job.user.default_provider_account(effective_agent_provider)
  end

  def provider_failover_candidate?
    return false unless ProviderRouting::Resolver.rule_configured?(job: job, task_key: "retry")

    ProviderRouting::Resolver.call(job: job, task_key: "retry").any? do |candidate|
      candidate.provider != effective_agent_provider
    end
  end

  def circuit_failure
    failure(provider_circuit_message, circuit: provider_circuit)
  end

  def provider_circuit_message
    label = App::Presentation.agent_provider_label(provider_circuit.provider)
    until_text = provider_circuit.retry_after ? " until #{provider_circuit.retry_after.to_fs(:db)}" : ""
    "#{label} appears degraded#{until_text}; automatic retries are paused."
  end

  def prepare_job_state_for_retry
    # A manual retry clears runaway protection and resets the workflow-count
    # watermark so the fresh attempt starts with a clean counter.
    if job.runaway_protection.present? && !automatic?
      job.update!(
        runaway_protection:    nil,
        runaway_protection_at: nil,
        reopened_at:           Time.current
      )
    end

    # If the Job is :failed, or still stale-:running after a cancelled
    # workflow, transition back to :queued so the new workflow starts from
    # a coherent parent state before Workflow#start drives it active again.
    if job.failed? || job.running?
      return "Job is not ready to retry yet." unless job.may_retry_after_failure?

      job.retry_after_failure!
      job.save!
    elsif job.triaging?
      return "Job is not ready to retry yet." unless job.may_queue_reopened_retry?

      job.queue_reopened_retry!
      job.save!
    end

    nil
  end

  def reconcile_ready_pr!
    return unless job.failed? && job.may_retry_after_failure?

    job.retry_after_failure!
    job.mark_implemented! if job.may_mark_implemented?
    job.save!
  end

  def instantiate_retry_workflow
    if @resume_checkpoint
      checkpoint_resume = RunCheckpointResume.call(job: job, agent_provider: agent_provider, artifacts: artifacts)
      return checkpoint_resume.workflow if checkpoint_resume.success?
    end

    WorkUnits::Launcher.instantiate(kind: retry_kind, job: job, artifacts: artifacts, agent_provider: agent_provider)
  end

  # Starting the retry may lift the Job out of :implemented; put it back. Only
  # from the states that start produces, read under the Job's lock: this runs
  # after the retry's transaction, and a Job closed, approved or failed in
  # between must keep that state, not be written back to implemented.
  RETRY_START_STATES = %w[queued running].freeze

  def restore_non_failed_retry_state!(original_state)
    return unless original_state == "implemented"

    Job.transaction do
      Lineage.lock!(job)
      job.reload(lock: true)
      return unless job.state.in?(RETRY_START_STATES)

      job.update_columns(state: original_state, updated_at: Time.current)
    end
  end

  # The kind of the most recent failed workflow, when re-running it is the right
  # remedy; otherwise the initial-chain retry.
  def retry_kind
    return @retry_kind if @retry_kind

    kind = job.workflows.where(state: "failed").order(:created_at, :id).last&.trigger_kind
    SELF_RETRYING_TRIGGER_KINDS.include?(kind) ? kind : "retry"
  end

  def failure(message, circuit: nil, reason_code: nil)
    Result.new(workflow: nil, error: message, circuit: circuit, reason_code: reason_code)
  end
end
