module BranchCleanup
  # Deletes a closed Job's Syrus branch the safe way: first keep the Job's
  # final diff reviewable (DiffReviewVersions::FinalSnapshot), then let
  # Reconciler refuse anything still in use -- live or stacked work, an active
  # Workflow or merge train, an open PR on the ref, or a branch moved past the
  # recorded Syrus SHA. Stamps branch_deleted_at once the ref is gone.
  #
  # Shared by the stale-branch reaper and AbandonedJobCleanup.
  class JobBranch
    def self.call(...) = new(...).call

    def initialize(job:, dry_run: false)
      @job = job
      @dry_run = dry_run
    end

    # Returns a Reconciler::Result. :skipped means nothing was attempted.
    def call
      return Reconciler::Result.new(status: :skipped, reason: "job has no branch") if job.branch_name.blank?
      return Reconciler::Result.new(status: :deleted, reason: "branch already deleted") if job.branch_deleted_at.present?

      unless dry_run
        snapshot = DiffReviewVersions::FinalSnapshot.materialize(job: job, user: job.user)
        unless snapshot.materialized?
          Rails.logger.warn("[BranchCleanup::JobBranch] skipped #{job.repository.slug}@#{job.branch_name}: final review snapshot unavailable (#{snapshot.reason})")
          return Reconciler::Result.new(status: :protected, reason: "final review snapshot unavailable (#{snapshot.reason})")
        end
      end

      result = Reconciler.new(
        repository: job.repository, user: job.user, branch_name: job.branch_name,
        recorded_sha: job.head_sha, require_recorded_sha: true,
        owner_job: job, dry_run: dry_run
      ).call
      job.update_column(:branch_deleted_at, Time.current) if result.deleted? && !dry_run
      result
    end

    private

    attr_reader :job, :dry_run
  end
end
