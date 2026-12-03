class MemoryOffboarding
  class PendingPurge < StandardError; end

  def self.prepare!(user)
    provider = Syrus::Memory.provider
    return true unless provider&.fetch(:capabilities, [])&.include?(:user_purge)

    operation = MemoryPurgeOperation.find_or_create_by!(user:, provider_key: provider.fetch(:key)) do |record|
      record.provider_name = provider.fetch(:name)
    end
    enqueue = operation.with_lock do
      return true if operation.resolved?
      next false if operation.enqueued? || operation.running?

      operation.update!(state: "enqueued", last_error: nil)
      true
    end
    enqueue_operation(operation) if enqueue
    false
  end

  def self.deletion_allowed?(user)
    !MemoryPurgeOperation.where(user_id: user.id).unresolved.exists?
  end

  def self.enqueue_operation(operation)
    enqueued = MemoryPurgeJob.perform_later(operation.id)
    raise "Could not enqueue memory purge" unless enqueued
  rescue StandardError => error
    operation.update!(state: "failed", last_error: MemoryPurgeOperation.safe_error(error))
    raise
  end
  private_class_method :enqueue_operation
end
