module MemoryOffboardingSpecHelper
  def complete_memory_offboarding!(user)
    return unless user&.persisted?

    user.begin_memory_offboarding!
    MemoryPurgeOperation.where(user_id: user.id).unresolved.find_each do |operation|
      MemoryPurgeJob.perform_now(operation.id)
    end
    user.destroy!
  end
end

RSpec.configure do |config|
  config.include MemoryOffboardingSpecHelper
end
