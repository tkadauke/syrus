# Shared authorization inputs for read-only provider results. Each caller
# checks its own provider registrations and any provider-specific versions.
class ProviderAccessScope
  attr_reader :repository_ids

  def initialize(user)
    @user = user
    @repository_ids = (user.admin? ? Repository.all : Repository.accessible_to(user)).order(:id).pluck(:id).freeze
  end

  def digest(registrations = [])
    user = @user
    Digest::SHA256.hexdigest([
      user.id, user.global_role, user.locale, repository_ids, Current.delegated_repository_ids,
      RepositoryMembership.where(user:).order(:repository_id).pluck(:repository_id, :role),
      TeamMembership.where(user:).order(:team_id).pluck(:team_id, :role),
      TeamRepository.where(team_id: TeamMembership.where(user:).select(:team_id)).order(:id).pluck(:repository_id, :role),
      Syrus::PluginRegistry.all_plugins.select(&:enabled?).map(&:name).sort, registrations
    ].to_json)
  end
end
