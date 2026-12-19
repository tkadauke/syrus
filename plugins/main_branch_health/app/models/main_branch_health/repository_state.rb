module MainBranchHealth
  class RepositoryState < ApplicationRecord
    self.table_name = "main_branch_health_repository_states"
    REPOSITORY_MUTEXES = Array.new(64) { Mutex.new }.freeze

    belongs_to :repository, inverse_of: :main_branch_health_state
    validates :repository_id, uniqueness: true

    def self.with_repository_lock(repository, &block)
      mutex = REPOSITORY_MUTEXES.fetch(repository.id % REPOSITORY_MUTEXES.length)
      mutex.synchronize { repository.main_branch_health_state.with_lock(&block) }
    end
  end
end
