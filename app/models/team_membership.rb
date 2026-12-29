class TeamMembership < ApplicationRecord
  class LastOwnerError < StandardError; end

  # A new grant has no row to lock. Serialize additions with readers that
  # hold the parent lock while checking the full audience.
  before_save -> { Team.lock.select(:id).find(team_id) }, if: :will_save_change_to_team_id?

  after_commit -> { App::DashboardChromeCache.invalidate_user!(user_id) }
  # Ordered low to high, matching RepositoryMembership's convention -- an
  # owner can manage the team's membership and repository grants.
  ROLES = %w[member owner].freeze

  belongs_to :team
  belongs_to :user

  validates :role, inclusion: { in: ROLES }
  validates :user_id, uniqueness: { scope: :team_id, message: "is already a member of this team" }

  def update_role!(new_role)
    team.with_lock do
      reload(lock: true)
      raise LastOwnerError if role == "owner" && new_role != "owner" && team.team_memberships.where(role: "owner").count <= 1

      update!(role: new_role)
    end
  end

  def destroy_preserving_owner!
    team.with_lock do
      reload(lock: true)
      raise LastOwnerError if role == "owner" && team.team_memberships.where(role: "owner").count <= 1

      destroy!
    end
  end
end
