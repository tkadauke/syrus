class MemoryPurgeJob < ApplicationJob
  queue_as :cleanup

  retry_on StandardError, wait: :polynomially_longer, attempts: 10 do |job, error|
    operation = MemoryPurgeOperation.find_by(id: job.arguments.first)
    operation&.update!(state: "failed", last_error: MemoryPurgeOperation.safe_error(error)) unless operation&.resolved?
  end

  def perform(operation_id)
    operation = MemoryPurgeOperation.find(operation_id)
    error = nil
    operation.with_lock do
      return if operation.resolved?

      operation.update!(state: "running", attempts: operation.attempts + 1, last_error: nil)
      begin
        purged = Syrus::Memory.user_purge(user: operation.user, provider_key: operation.provider_key)
        raise "#{operation.provider_name} did not confirm the user purge" unless purged

        operation.update!(state: "completed", completed_at: Time.current, last_error: nil)
      rescue StandardError => caught
        error = caught
        operation.update!(state: "enqueued", last_error: MemoryPurgeOperation.safe_error(caught))
      end
    end
    raise error if error
  end

  def retry_job(options = {})
    enqueued = super
    raise(enqueue_error || "Could not enqueue memory purge retry") unless enqueued

    enqueued
  rescue StandardError => error
    operation = MemoryPurgeOperation.find_by(id: arguments.first)
    operation&.update!(state: "failed", last_error: MemoryPurgeOperation.safe_error(error)) unless operation&.resolved?
    raise
  end
end
