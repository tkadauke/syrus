class ProviderAdmissionWakeup
  Result = Data.define(:provider, :workflow_ids, :auto_retry_attempt_ids) do
    def workflow_count = workflow_ids.size
    def auto_retry_count = auto_retry_attempt_ids.size
    def as_json(*)
      {
        provider: provider,
        workflow_ids: workflow_ids,
        workflow_count: workflow_count,
        auto_retry_attempt_ids: auto_retry_attempt_ids,
        auto_retry_count: auto_retry_count
      }
    end
  end

  def self.call(provider:, user: nil)
    new(provider: provider, user: user).call
  end

  def self.preview(provider:, user: nil)
    new(provider: provider, user: user).preview
  end

  def initialize(provider:, user: nil)
    @provider = provider.to_s
    @user = user
  end

  def call
    workflow_ids = wake_workflows
    auto_retry_attempt_ids = wake_auto_retries
    Result.new(provider: provider, workflow_ids: workflow_ids, auto_retry_attempt_ids: auto_retry_attempt_ids)
  end

  def preview
    Result.new(
      provider: provider,
      workflow_ids: workflows.map(&:id),
      auto_retry_attempt_ids: attempts.map(&:id)
    )
  end

  private

  attr_reader :provider, :user

  def wake_workflows
    workflows.map do |workflow|
      clear_provider_start_block!(workflow)
      WorkUnits::Launcher.start!(workflow)
      workflow.id
    end
  end

  def workflows
    work_unit_workflows.uniq(&:id).reject { |workflow| circuit_open_for?(workflow.user, workflow.provider_account) }
  end

  def work_unit_workflows
    scope = WorkUnit
      .joins(:workflow)
      .where(state: "blocked", blocked_reason: WorkUnits::Gates::ProviderAvailability::REASON)
      .where(workflows: { agent_provider: provider, state: "queued" })
      .where.not(workflows: { id: Workflow.joins(steps: :runs).select("workflows.id") })
      .includes(workflow: [ :user, :provider_account ])
      .order(:id)
    scope = scope.joins(:work_intent).where(work_intents: { actor_id: user.id }) if user
    scope.map(&:workflow)
  end

  def wake_auto_retries
    attempts.map do |attempt|
      attempt.update!(skipped_reason: "provider circuit reopened; reconciler will retry immediately", skipped_reason_code: "provider_circuit_reopened")
      WorkEngine::Reconciler.request(source: self.class.name, job: attempt.job)
      attempt.id
    end
  end

  def attempts
    scope = AutoRetryAttempt
      .includes(workflow: :provider_account, job: { user: :provider_accounts })
      .joins(:job)
      .where(agent_provider: provider, performed_at: nil, skipped_reason: nil)
      .where.not(jobs: { state: Job::TERMINAL_STATES })
      .where("scheduled_at > ?", Time.current)
      .order(:scheduled_at, :id)
    scope = scope.where(jobs: { user_id: user.id }) if user
    scope.to_a.reject do |attempt|
      account = attempt.workflow.provider_account if attempt.workflow.agent_provider == attempt.agent_provider
      account ||= attempt.job.user.default_provider_account(attempt.agent_provider)
      circuit_open_for?(attempt.job.user, account)
    end
  end

  def circuit_open_for?(owner, provider_account)
    ProviderCircuitBreaker.call(
      provider,
      include_logs: false,
      user: owner,
      provider_account: provider_account
    ).open?
  end

  def clear_provider_start_block!(workflow)
    start_block = WorkUnits::StartBlock.for(workflow)
    provider_blocked = %w[provider_circuit provider_usage_limit provider_availability].include?(start_block.reason.to_s)
    return unless provider_blocked

    workflow.update!(
      artifacts: workflow.artifacts.to_h.except(
        "start_blocked_reason",
        "start_blocked_at",
        "start_blocked_last_seen_at",
        "start_blocked_next_check_at",
        "start_blocked_details",
        "pause_reason",
        "pause_kind",
        "pause_started_at",
        "pause_last_seen_at",
        "pause_next_check_at",
        "pause_details"
      )
    )
  end
end
