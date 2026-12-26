class WorkflowAdmissionControlWakeup
  Result = Data.define(:workflow_ids, :auto_retry_attempt_ids) do
    def workflow_count = workflow_ids.size
    def auto_retry_count = auto_retry_attempt_ids.size
  end

  def self.call = new.call

  def call
    workflow_ids = wake_deferred_workflows
    auto_retry_attempt_ids = wake_auto_retries
    LandingQueueProcessorJob.perform_later
    Result.new(workflow_ids: workflow_ids, auto_retry_attempt_ids: auto_retry_attempt_ids)
  end

  private

  def wake_deferred_workflows
    WorkflowAdmissionCapacityWakeup.sleeper_workflows
      .map do |workflow|
        WorkflowPhaseAdmissionJob.enqueue_once(workflow.id)
        workflow.id
      end
  end

  def wake_auto_retries
    AutoRetryAttempt
      .includes(:job)
      .joins(:job)
      .where(performed_at: nil, skipped_reason: nil)
      .where.not(jobs: { state: Job::TERMINAL_STATES })
      .where("scheduled_at > ?", Time.current)
      .find_each
      .map do |attempt|
        attempt.update!(skipped_reason: "workflow admission control changed; reconciler will retry immediately", skipped_reason_code: "workflow_admission_changed")
        WorkEngine::Reconciler.request(source: self.class.name, job: attempt.job)
        attempt.id
      end
  end
end
