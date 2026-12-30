module ReviewWorkspacePlugin
  class EligibleJobs
    def self.call(user:, scope: Syrus::Host::Jobs.all) = new(user:, scope:).call

    def initialize(user:, scope:)
      @user = user
      @scope = scope
    end

    def call
      jobs = candidate_scope.includes(:repository, :epic, dependencies: [ :depends_on_job, :depends_on_epic ]).to_a

      jobs.sort_by { |job| ordering_key(job) }
    end

    private

    attr_reader :user, :scope

    def candidate_scope
      writable_repository_ids = Syrus::Host::Repositories.writable_by(user).select(:id)
      writable_jobs = Syrus::Host::Jobs.where(user_id: user.id).or(Syrus::Host::Jobs.where(repository_id: writable_repository_ids))
      scoped_writable_jobs = scope.where(id: writable_jobs.select(:id))

      # Which Jobs await approval is core's single definition, shared with
      # the approve action and the "awaiting approval" filter preset.
      Syrus::Host::Jobs.awaiting_approval_by(user, scope: Syrus::Host::Jobs.visible_to(user, scope: scoped_writable_jobs))
    end

    def ordering_key(job)
      [
        job.dependencies_satisfied? ? 0 : 1,
        Syrus::Host::Jobs.priority_rank(job.priority),
        job.finished_at || job.updated_at || job.created_at,
        job.id
      ]
    end
  end
end
