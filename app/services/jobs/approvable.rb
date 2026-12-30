module Jobs
  # The one definition of "this Job can be approved", shared by the approve
  # action (Jobs::ApprovalCommand), the Review workspace and the "awaiting
  # approval" filter preset, so a Job the action accepts is never missing
  # from the lists and the lists never offer a Job the action refuses.
  #
  # A Job can be approved when it is implemented, is user-facing work rather
  # than an investigation (which closes instead) or infrastructure, is not
  # paused by hand (resume it first), and has auto-merge on for itself or its
  # repository. Work in flight on the Job (a waiting rebase, review steps
  # still finishing) does not block approval, so it does not hide the Job.
  #
  # A user may approve such a Job when they are an admin, or when they are
  # not its creator, or are its effective owner (Job#can_add_job_approval?).
  # It awaits that user's approval until they have a current approval on it.
  module Approvable
    module_function

    def scope(base = Job.all)
      base.where(state: "implemented", investigation: false, manual_paused: false, kind: Job::Kind.user_facing_values)
        .where(id: auto_merge_job_ids(base))
    end

    # require_auto_merge: false is for approvals that record a vote without
    # asking Syrus to land (an agent's approve tool, a confirmed pending
    # action); the lists and the approve button always require it.
    def approvable?(job, require_auto_merge: true)
      job.implemented? && !job.investigation? && !job.manual_paused? &&
        Job::Kind.user_facing_values.include?(job.kind.to_s) &&
        (!require_auto_merge || job.auto_merge_enabled?) && job.may_approve?
    end

    def approvable_by?(job, user, require_auto_merge: true)
      return false unless user && approvable?(job, require_auto_merge:)

      user.admin? || job.can_add_job_approval?(user)
    end

    def awaiting_approval_by(user, base = Job.all)
      jobs = scope(base)
      return jobs.none unless user

      unless user.admin?
        jobs = jobs.where("COALESCE(jobs.owner_user_id, jobs.user_id) = :id OR jobs.user_id <> :id", id: user.id)
      end
      jobs.where.not(id: current_approval_job_ids(user))
    end

    def auto_merge_job_ids(base)
      Job.unscoped.left_joins(:repository)
        .where(id: base.select(:id))
        .where("jobs.auto_merge_enabled = :on OR repositories.auto_merge_enabled = :on", on: true)
        .select(:id)
    end

    def current_approval_job_ids(user)
      JobApproval.joins(:job)
        .where(user_id: user.id)
        .where.not(approved_at: nil)
        .where("jobs.approval_withdrawn_at IS NULL OR job_approvals.approved_at > jobs.approval_withdrawn_at")
        .select(:job_id)
    end
  end
end
