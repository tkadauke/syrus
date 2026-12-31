module Jobs
  # The single, idempotent approval boundary used by human and agent surfaces.
  # The receipt is derived from durable state, so a retry after a lost response
  # reports the approval that committed instead of attempting it a second time.
  class ApprovalCommand
    class AutoMergeDisabled < ArgumentError; end

    Result = Data.define(:status, :job, :approval_created, :landing_workflow, :github_message) do
      def success? = status.in?([ :approved, :already_applied, :approval_recorded ])
      def transitioned? = status == :approved
      def already_applied? = status == :already_applied
      def retryable? = status == :retryable
      def stale? = status == :stale
    end

    RETRYABLE_DATABASE_ERRORS = [
      ActiveRecord::LockWaitTimeout,
      ActiveRecord::Deadlocked,
      ActiveRecord::ConnectionNotEstablished
    ].freeze

    # A Job reload drops every loaded association, so each later
    # `job.repository` read the Repository again -- two statements, as its
    # default scope preloads the main-branch-health state. The reloads after
    # the approval commits refresh the Job's own row, and keep the Repository
    # and creator read under the row lock while the row still points at them.
    # The locked reload keeps nothing: auto-merge eligibility and the
    # approver's permission are judged on what it reads. Nor is the Epic kept:
    # landing changes it.
    CARRIED_PARENTS = %i[repository user].freeze

    # expected_revision / expected_head identify what the approver reviewed.
    # Both are checked under the Job row lock, after the idempotent-replay
    # check. Mutation Step success takes the same ancestry lock, so a new
    # effective implementation HEAD cannot appear between the authoritative
    # check and persistence (formal/SyrusModel/ReviewRevision.lean). nil skips
    # the corresponding check.
    def self.call(job:, user:, via: "operator", evidence: {}, perform_side_effects: true, require_auto_merge: false,
      expected_revision: nil, expected_head: nil)
      new(job:, user:, via:, evidence:, perform_side_effects:, require_auto_merge:, expected_revision:, expected_head:).call
    end

    def self.applied?(job:, user:)
      durable = Job.find(job.id)
      durable.job_approvals.where(user: user).exists? &&
        durable.approval_recorded? && durable.state.in?(%w[approved landing closed])
    end

    def initialize(job:, user:, via:, evidence:, perform_side_effects:, require_auto_merge:, expected_revision: nil,
      expected_head: nil)
      @expected_revision = expected_revision
      @expected_head = expected_head
      @job = job
      @user = user
      @via = via
      @evidence = evidence
      @perform_side_effects = perform_side_effects
      @require_auto_merge = require_auto_merge
    end

    def call
      result = persist
      return result unless result.success? && @perform_side_effects

      github_message = Job::ApprovalPropagator.approve(result.job, user: @user).message if result.transitioned?
      landing_workflow = LandingQueueProcessor.try_land!(result.job) if result.transitioned? && result.job.approved?
      Result.new(**result.to_h.merge(job: reload_job(result.job), github_message:, landing_workflow:))
    rescue *RETRYABLE_DATABASE_ERRORS
      reconcile_after_ambiguous_database_failure
    end

    private

    def persist
      status = nil
      approval_created = false

      Job.transaction do
        # Epic before Job (NY40): approving refreshes the Epic's rollup, which
        # locks the Epic row, so it is locked first and the refresh reuses it.
        epic = Epic.lock.find_by(id: @job.epic_id) if @job.epic_id
        @job.reload(lock: true)
        @job.association(:epic).target = epic if epic && @job.epic_id == epic.id
        if applied_to_durable_job?
          status = :already_applied
          next
        end
        if @expected_revision && @expected_revision != @job.entity_revision
          status = :stale
          next
        end
        if @expected_head && @expected_head != Workflows::ImmutableReviewHeadBarrier.reviewed_head_sha(@job.latest_workflow)
          status = :stale
          next
        end

        if @require_auto_merge && !@job.auto_merge_enabled?
          raise AutoMergeDisabled, "auto-merge is disabled for #{@job.repository.slug}"
        end
        raise ArgumentError, "job must be in implemented state" unless @job.implemented?
        raise ArgumentError, "approval is not permitted" unless Jobs::Approvable.approvable_by?(@job, @user, require_auto_merge: @require_auto_merge)

        approval = @job.job_approvals.find_or_initialize_by(user: @user)
        approval_created = approval.new_record?
        if stale_withdrawn?(approval)
          approval.approved_at = Time.current
        else
          approval.approved_at ||= Time.current
        end
        approval.save!

        if approval_transition_satisfied? && @job.may_approve?
          @job.approve!(via: @via, by_user: @user, evidence: @evidence)
          status = :approved
        else
          status = :approval_recorded
        end
      end

      Metrics::ProductUsage.record(:job_approved) if approval_created
      Result.new(status:, job: reload_job(@job), approval_created:, landing_workflow: nil, github_message: nil)
    end

    def reload_job(job)
      parents = CARRIED_PARENTS.filter_map do |name|
        association = job.association(name)
        [ name, association.target ] if association.loaded? && association.target
      end
      job.reload
      parents.each do |name, target|
        association = job.association(name)
        association.target = target if job[association.reflection.foreign_key] == target.id
      end
      job
    end

    def applied_to_durable_job?
      @job.job_approvals.where(user: @user).exists? &&
        @job.approval_recorded? && @job.state.in?(%w[approved landing closed])
    end

    def stale_withdrawn?(approval)
      @job.approval_withdrawn? && approval.approved_at.present? &&
        approval.approved_at <= @job.approval_withdrawn_at
    end

    def approval_transition_satisfied?
      policy = ReviewPolicies.for(@job.repository.review_policy).new(@job)
      policy.satisfied? || (@user.admin? && !policy.multi_person?)
    end

    def reconcile_after_ambiguous_database_failure
      @job = Job.find(@job.id)
      return Result.new(status: :already_applied, job: @job, approval_created: false,
        landing_workflow: nil, github_message: nil) if applied_to_durable_job?

      Result.new(status: :retryable, job: @job, approval_created: false,
        landing_workflow: nil, github_message: nil)
    rescue *RETRYABLE_DATABASE_ERRORS
      Result.new(status: :retryable, job: @job, approval_created: false,
        landing_workflow: nil, github_message: nil)
    end
  end
end
