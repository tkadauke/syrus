class JobExecutionOwnership
  Result = Data.define(:job, :workflow, :execution_rebound, :execution_unchanged_reason) do
    def execution_rebound? = execution_rebound
    def execution_unchanged? = execution_unchanged_reason.present?
  end

  def self.claim!(job:, user:)
    new(job: job, execution_user: user).claim!
  end

  def self.assign_owner!(job:, user:)
    new(job: job, execution_user: user).assign_owner!
  end

  # A claim taken while an attempt had already started leaves that attempt
  # pinned to its owner (see change_ownership!), but it is still a claim:
  # the next attempt belongs to the claimant. WorkUnits::Launcher calls this
  # before it creates one. Applying the claim uses the same ownership-change
  # path as claiming directly: an unstarted attempt is rebound, while an
  # attempt with a started Run keeps its pin.
  def self.apply_pending_claim!(job:)
    return if job.claimed_by_user_id.blank?
    return if (job.owner_user_id || job.user_id) == job.claimed_by_user_id

    new(job: job, execution_user: job.claimed_by_user).claim!
  end

  def self.release_claim!(job:)
    job.update!(claimed_by_user: nil, claimed_at: nil)
    Result.new(job: job, workflow: nil, execution_rebound: false, execution_unchanged_reason: nil)
  end

  def initialize(job:, execution_user:)
    @job = job
    @execution_user = execution_user
  end

  def claim!
    change_ownership!(claim: true)
  end

  def assign_owner!
    change_ownership!(claim: false)
  end

  private

  attr_reader :job, :execution_user

  def change_ownership!(claim:)
    workflow = nil
    rebound = false
    unchanged_reason = nil

    Job.transaction do
      job.lock!
      ownership_changed = job.owner_user_id.presence != execution_user.id &&
        (job.owner_user_id.present? || job.user_id != execution_user.id)
      workflow = active_workflow if ownership_changed
      work_unit = workflow&.work_unit
      work_intent = work_unit&.work_intent
      if workflow
        work_intent&.lock!
        work_unit&.lock!
        workflow.lock!
        unchanged_reason = "execution_already_started" if workflow.runs.where.not(started_at: nil).exists?
      end

      attributes = {}
      defer_owner_change = unchanged_reason.present? && (claim || workflow.user_id != job.user_id)
      # A started attempt must retain both its Workflow user and the matching
      # effective Job owner unless it still runs as the creator, whom RunJob
      # accepts independently. Defer a claim or a reassignment away from a
      # non-creator owner until the attempt becomes terminal.
      if claim || defer_owner_change
        attributes.merge!(claimed_by_user: execution_user, claimed_at: Time.current)
      end
      unless defer_owner_change
        attributes[:owner_user] = execution_user
        if job.job_provider_setting_default?
          provider = resolved_provider
          attributes[:agent_provider] = provider
          if provider != job.agent_provider
            attributes[:model] = nil
            attributes[:effort_level] = nil
          end
        end
      end
      job.update!(attributes)

      if workflow && unchanged_reason.nil?
        rebind_workflow!(workflow, work_intent: work_intent)
        rebound = true
      end
    end

    wake_and_broadcast!(workflow) if rebound
    Result.new(
      job: job.reload,
      workflow: workflow&.reload,
      execution_rebound: rebound,
      execution_unchanged_reason: unchanged_reason
    )
  end

  def active_workflow
    job.workflows.where(state: %w[queued running blocked]).reorder(created_at: :desc, id: :desc).first
  end

  def resolved_provider
    Job::ProviderSetting::Default.new.resolve(job.tap { |record| record.owner_user = execution_user })
  end

  def rebind_workflow!(workflow, work_intent:)
    provider = job.workflow_agent_provider
    account = execution_user.default_provider_account(provider)
    artifacts = workflow.artifacts.to_h.merge(
      "agent_provider_selection" => job.job_provider_setting_default? ? "default" : "explicit",
      "execution_owner_rebound_at" => Time.current.iso8601
    )

    work_intent&.update!(actor: execution_user)
    workflow.resume_for_execution_takeover! if workflow.blocked?
    workflow.update!(
      user: execution_user,
      agent_provider: provider,
      provider_account: account,
      model: job.model,
      effort_level: job.effort_level,
      artifacts: artifacts
    )
    workflow.runs.where(started_at: nil).find_each do |run|
      run.update!(
        user: execution_user,
        agent_provider: provider,
        provider_account: account,
        model: job.model,
        effort_level: job.effort_level
      )
    end
    StepDispatcher.refresh_default_workflow_agent_provider!(workflow)
  end

  def wake_and_broadcast!(workflow)
    WorkUnits::Launcher.start!(workflow)
    AppEvents.broadcast(
      user: execution_user,
      type: "updated",
      resource: "workflow",
      id: workflow.id,
      changed: [ "execution_owner", "provider_admission" ]
    )
  end
end
