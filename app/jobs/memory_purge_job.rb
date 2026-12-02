class MemoryPurgeJob < ApplicationJob
  queue_as :cleanup

  retry_on StandardError, wait: :polynomially_longer, attempts: 10

  def perform(operation_id)
    operation = MemoryPurgeOperation.find(operation_id)
    return if operation.resolved?

    operation.update!(state: "running", attempts: operation.attempts + 1, last_error: nil)
    purged = Syrus::Memory.user_purge(user: operation.user)
    raise "#{operation.provider_name} did not confirm the user purge" unless purged

    operation.update!(state: "completed", completed_at: Time.current, last_error: nil)
  rescue StandardError => error
    operation&.update!(state: "failed", last_error: "#{error.class}: #{error.message}") unless operation&.resolved?
    raise
  end
end
