module DataInvariants
  # Request-local projection for the administrator's inventory. Filing always
  # reauthorizes the saved operator under the rule lock via JobPolicy#operator.
  class JobPolicyInventory
    def initialize(rules)
      candidates = rules.select(&:automatic_job_candidate?)
      @eligible = Set.new
      return if candidates.empty? || !DataInvariants.enabled?

      user_ids = candidates.map(&:job_policy_user_id).compact.uniq
      users = Syrus::Host::Users.where(id: user_ids).index_by(&:id)
      managers = ActionGrant.where(action: %w[manage_job_policy file_job], user_id: user_ids, target_id: candidates.map(&:target_id))
        .group(:user_id, :target_id).having("COUNT(DISTINCT action) = 2").pluck(:user_id, :target_id).to_set
      viewers = ViewGrant.where(resource: %w[rules violations], user_id: user_ids, rule_id: candidates.map(&:id))
        .group(:user_id, :rule_id).having("COUNT(DISTINCT resource) = 2").pluck(:user_id, :rule_id).to_set
      repositories = candidates.map { |rule| rule.job_settings.fetch("repository_id") }.uniq
      active = Syrus::Host::Repositories.active.where(id: repositories).pluck(:id).to_set
      load_writers(user_ids, active.to_a)

      candidates.each do |rule|
        user = users[rule.job_policy_user_id]
        repo_id = rule.job_settings.fetch("repository_id")
        next unless user && active.include?(repo_id)
        next unless user.admin? || (managers.include?([ user.id, rule.target_id ]) &&
          viewers.include?([ user.id, rule.id ]) && writer?(user.id, repo_id))

        @eligible << rule.id
      end
    end

    def eligible?(rule) = @eligible.include?(rule.id)

    private

    # Match Repositories.writable_by for each operator without combining
    # one user's direct or team grants with another user's policy.
    def load_writers(user_ids, repository_ids)
      @direct = Syrus::Host::RepositoryMembershipRecord.at_least("write")
        .where(user_id: user_ids, repository_id: repository_ids).pluck(:user_id, :repository_id).to_set
      @memberships = Syrus::Host::TeamMembershipRecord.where(user_id: user_ids).pluck(:user_id, :team_id).group_by(&:first)
      @team_grants = Syrus::Host::TeamRepositoryRecord.at_least("write")
        .where(repository_id: repository_ids).pluck(:team_id, :repository_id).to_set
    end

    def writer?(user_id, repo_id)
      @direct.include?([ user_id, repo_id ]) ||
        @memberships.fetch(user_id, []).any? { |_, team_id| @team_grants.include?([ team_id, repo_id ]) }
    end
  end
end
