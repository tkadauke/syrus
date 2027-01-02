# Job visibility starts with repository access, mirroring Epic's pattern, then
# applies enabled per-origin restrictions through Job.visible_to. Global admins
# bypass origin restrictions entirely.
#
# Job access deliberately separates execution ownership from repository-level
# collaboration. Repository writers may collaborate on reviews and claim
# visible work; review-policy approvers may review without write-tier access.
# Only the effective execution owner (or an admin) may mutate execution.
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

  # Check ownership on the loaded records so a locked repair uses the same
  # owner as its mutation. Resolve visibility for the whole train in one read.
  def self.manage_all_executions?(user, jobs)
    return true if user&.admin?
    return false unless user && jobs.all? { |job| job.effective_owner_id == user.id }

    ids = jobs.map(&:id).uniq
    Job.visible_to(user).where(id: ids).count == ids.size
  end

  # Relational counterpart of review? for pickers. Apply visibility before
  # every alternative, including policy approvers with read-only membership.
  def self.reviewable_by(user)
    scope = Job.visible_to(user)
    return scope if user.admin?

    two_person = Repository.where(review_policy: "two_person")
    final_say = Repository.where(review_policy: "final_say",
      id: RepositoryFinalApprover.where(user:).select(:repository_id))
    scope.effectively_owned_by(user)
      .or(scope.where(repository_id: Repository.writable_by(user).select(:id)))
      .or(scope.where(repository_id: two_person.select(:id)).where.not(user_id: user.id))
      .or(scope.where(repository_id: final_say.select(:id)))
  end

  def review?
    admin? || (visible? && (repository_writer? || review_policy.eligible_approver?(user)))
  end

  def claim?
    admin? || (visible? && repository_writer?)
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

  def repository_writer?
    record.repository.member_at_least?(user, "write")
  end

  def review_policy
    ReviewPolicies.for(record.repository.review_policy).new(record)
  end
end
