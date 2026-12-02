class ReapStaleBranchesJob < ApplicationJob
  include SkipIfPending

  queue_as :cleanup

  CLOSED_GRACE_PERIOD = 23.hours
  MAX_BRANCHES_PER_RUN = 100

  def perform(dry_run: false)
    scope = Job.where.not(branch_name: nil)
               .where(state: "closed")
               .where(branch_deleted_at: nil)
               .where(finished_at: ..CLOSED_GRACE_PERIOD.ago)
               .order(:branch_cleanup_attempted_at, :finished_at, :id)
               .limit(MAX_BRANCHES_PER_RUN)

    scope.includes(:repository, :user).each do |job|
      job.update_column(:branch_cleanup_attempted_at, Time.current) unless dry_run
      BranchCleanup::JobBranch.call(job: job, dry_run: dry_run)
    rescue => e
      Rails.logger.warn("[ReapStaleBranchesJob] failed to delete #{job.repository.slug}@#{job.branch_name}: #{e.message}")
    end
  end
end
