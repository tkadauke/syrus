class RepositoryMembership < ApplicationRecord
  class LastAdminError < StandardError; end

  # A new grant has no row to lock. Serialize additions with readers that
  # hold the parent lock while checking the full audience.
  before_save -> { Repository.lock.select(:id).find(repository_id) }, if: :will_save_change_to_repository_id?

  after_commit -> { App::DashboardChromeCache.invalidate_user!(user_id) }
  include ValidatesAgentProvider

  # Ordered low to high -- see #at_least? and .at_least.
  ROLES = %w[read write admin].freeze
  ROLE_RANK = ROLES.each_with_index.to_h.freeze

  belongs_to :repository
  belongs_to :user
  belongs_to :installation, optional: true

  validates :role, inclusion: { in: ROLES }
  validates :user_id, uniqueness: { scope: :repository_id, message: "is already a member of this repository" }

  # Memberships whose role tier is at least `tier` (e.g. `at_least("write")`
  # matches both "write" and "admin" rows).
  scope :at_least, ->(tier) { where(role: ROLES.drop(ROLE_RANK.fetch(tier.to_s))) }

  def at_least?(tier)
    ROLE_RANK.fetch(role, -1) >= ROLE_RANK.fetch(tier.to_s, 0)
  end

  def update_role!(new_role)
    repository.with_lock do
      reload(lock: true)
      raise LastAdminError if role == "admin" && new_role != "admin" && repository.repository_memberships.at_least("admin").count <= 1

      update!(role: new_role)
    end
  end

  def destroy_preserving_admin!
    repository.with_lock do
      reload(lock: true)
      raise LastAdminError if role == "admin" && repository.repository_memberships.at_least("admin").count <= 1

      destroy!
    end
  end
end
