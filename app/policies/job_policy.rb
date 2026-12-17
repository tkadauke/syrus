# Job visibility starts with repository access, mirroring Epic's pattern, then
# applies enabled per-origin restrictions through Job.visible_to. Global admins
# bypass origin restrictions entirely.
#
# Job access deliberately separates execution ownership from repository-level
# collaboration. Repository writers may review or claim visible work, but only
# the effective execution owner (or an admin) may mutate its execution.
class JobPolicy < ApplicationPolicy
  def show?
    admin? || visible?
  end

  def write?
    manage_execution?
  end

  def manage_execution?
    admin? || (visible? && record.effective_owner_id == user&.id)
  end

  def review?
    admin? || (visible? && record.repository.member_at_least?(user, "write"))
  end

  def claim?
    review?
  end

  def unclaim?
    visible? && record.claimed_by_user_id == user&.id
  end

  def administer?
    admin?
  end

  # Scope intentionally does NOT bypass for admins: `Current.user.jobs` never
  # did, and the index/find call sites this backs must not change visibility.
  # Admin bypass lives on the per-record predicates above.
  class Scope < ApplicationPolicy::Scope
    def resolve
      scope.visible_to(user)
    end
  end

  private

  def visible?
    Job.visible_to(user).exists?(id: record.id)
  end
end
