class BaseRefreshRetryEnqueuer
  Result = Data.define(:workflow, :checkpoint, :error, :launch_result) do
    def success? = workflow.present? && error.blank?
  end

  def self.call(...) = new(...).call

  def initialize(job:, source_workflow: nil, reason:, agent_provider: nil)
    @job = job
    @source_workflow = source_workflow
    @reason = reason.to_s.strip
    @agent_provider = agent_provider.to_s.presence
  end

  def call
    return failure("A reason is required for a base refresh retry.") if reason.blank?

    source = selected_source_workflow
    if source&.job_id == job.id && (checkpoint = RunCheckpoint.published.where(workflow_id: source.id).recent.first) &&
        (existing = reserved_retry_for(source, checkpoint))
      return Result.new(workflow: existing, checkpoint: checkpoint, error: nil, launch_result: nil)
    end

    eligibility = BaseRefreshRetryEligibility.call(job: job, source_workflow_id: source&.id)
    return failure(eligibility.message) unless eligibility.eligible?
    source = eligibility.workflow
    checkpoint = eligibility.checkpoint

    base_ref = job.effective_base_branch.to_s.presence
    return failure("The Job has no effective base ref to refresh onto.") unless base_ref

    base_sha = RepositoryContent.for(effective_base_repository, user: job.user).resolve(base_ref, max_age: 0).id
    workflow, existing = instantiate_retry!(source, checkpoint, base_ref, base_sha)
    return Result.new(workflow: workflow, checkpoint: checkpoint, error: nil, launch_result: nil) if existing

    workflow.set_artifact!(RebaseTarget::BRANCH_ARTIFACT, WorkflowWorkspace.new(workflow).branch_name)
    launch = WorkUnits::Launcher.start!(workflow)
    if launch.not_started?
      return Result.new(workflow: workflow, checkpoint: checkpoint,
                        error: "Base refresh retry did not start: #{launch.reason || 'unknown start block'}", launch_result: launch)
    end

    job.reload.clear_needs_attention!(reason: "agent_cannot_proceed")
    Result.new(workflow: workflow, checkpoint: checkpoint, error: nil, launch_result: launch)
  rescue WorkUnits::Launcher::LockConflict
    failure("Active mutation work must finish before starting a base refresh retry.")
  rescue RepositoryContent::Error => e
    failure("The current effective base could not be resolved: #{e.message}")
  rescue ArgumentError => e
    failure(e.message)
  end

  private

  attr_reader :job, :source_workflow, :reason, :agent_provider

  def selected_source_workflow
    source_workflow || job.workflows.where(state: %w[failed blocked]).reorder(created_at: :desc, id: :desc).first
  end

  def effective_base_repository
    job.base_on_upstream_default? ? job.base_repository : job.repository
  end

  def instantiate_retry!(source, checkpoint, base_ref, base_sha)
    # The Job's and the source Workflow's ancestry, top down (NY40), before
    # instantiating the retry: provisioning may take a User lock, the source's
    # artifacts are written after, and a Job state change refreshes its Epic.
    Job.transaction do
      Lineage.lock_all!([ job, source ])
      job.reload(lock: true)
      source.reload(lock: true)
      if (existing = reserved_retry_for(source, checkpoint))
        return [ existing, true ]
      end

      eligibility = BaseRefreshRetryEligibility.call(job: job, source_workflow_id: source.id)
      raise ArgumentError, eligibility.message unless eligibility.eligible?
      raise ArgumentError, "Job is not ready to retry after failure." unless job.may_retry_after_failure?

      job.retry_after_failure!
      # The rebuild is a new attempt, so an earlier failed landing no longer
      # describes the Job. Left set, RunJob's start-time retry eligibility
      # check refused the queued retry as landing_failed and cancelled it.
      job.landing_failure_reason = nil
      job.landing_failure_code = nil
      job.save!
      workflow = WorkUnits::Launcher.instantiate(
        kind: "base_refresh_retry", job: job, agent_provider: agent_provider,
        artifacts: provenance(source, checkpoint, base_ref, base_sha)
      )
      source.set_artifact!("base_refresh_retry_checkpoint_id", checkpoint.id)
      source.set_artifact!("base_refresh_retry_workflow_id", workflow.id)
      [ workflow, false ]
    end
  end

  def reserved_retry_for(source, checkpoint)
    workflow_id = source.artifact("base_refresh_retry_workflow_id")
    return unless source.artifact("base_refresh_retry_checkpoint_id").to_i == checkpoint.id && workflow_id.present?

    job.workflows.find_by(id: workflow_id)
  end

  def provenance(source, checkpoint, base_ref, base_sha)
    snapshot = WorkflowSourceSnapshots.current_for(source)
    {
      "checkpoint_ref" => checkpoint.remote_ref, "checkpoint_sha" => checkpoint.commit_sha,
      "checkpoint_id" => checkpoint.id,
      "checkpoint_source_run_id" => checkpoint.run_id, "checkpoint_source_workflow_id" => source.id,
      "base_refresh_source_snapshot_id" => snapshot&.id, "base_refresh_source_snapshot_ref" => snapshot&.source_ref,
      "base_refresh_source_snapshot_sha" => snapshot&.source_sha,
      "base_refresh_old_base_ref" => source.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT).presence || job.mergeability_base_ref.presence || base_ref,
      "base_refresh_old_base_sha" => checkpoint.base_sha.presence || source.artifact(RebaseTarget::BASE_SHA_ARTIFACT).presence || job.mergeability_base_sha,
      RebaseTarget::BASE_BRANCH_ARTIFACT => base_ref, RebaseTarget::BASE_SHA_ARTIFACT => base_sha,
      "base_refresh_reason" => reason
    }.compact
  end

  def failure(message)
    Result.new(workflow: nil, checkpoint: nil, error: message, launch_result: nil)
  end
end
