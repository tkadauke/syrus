class RuntimeSessionJobCleanupJob < ApplicationJob
  queue_as :cleanup

  retry_on RuntimeSessions::JobCleanup::Failed, wait: :polynomially_longer, attempts: 5
  discard_on ActiveRecord::RecordNotFound

  def perform(job_id, trigger:)
    job = Job.find(job_id)
    return unless job.state.in?(Job::TERMINAL_STATES)

    RuntimeSessions::JobCleanup.new(job, trigger: trigger).call
  end
end
