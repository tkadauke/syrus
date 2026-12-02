class MemoryOffboarding
  class PendingPurge < StandardError; end

  def self.prepare!(user)
    provider = Syrus::Memory.provider
    return true unless provider&.fetch(:capabilities, [])&.include?(:user_purge)

    operation = MemoryPurgeOperation.find_or_create_by!(user:, provider_key: provider.fetch(:key)) do |record|
      record.provider_name = provider.fetch(:name)
    end
    return true if operation.resolved?

    MemoryPurgeJob.perform_later(operation.id) unless operation.running?
    false
  end

  def self.deletion_allowed?(user)
    operations = MemoryPurgeOperation.where(user_id: user.id)
    !operations.exists? || !operations.unresolved.exists?
  end
end
