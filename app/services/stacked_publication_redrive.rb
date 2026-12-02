# Re-drives a stacked Job whose finished work never reached a PR.
#
# pr_open proves a stacked Job's work descends from its parent's live head
# before publishing (StackBaseFreshness). When that barrier fails the Job has
# no PR, so nothing that reacts to PRs will touch it again: the PR pollers
# need one, and StackRebaseCoordinator's rebase cascade needs one. Two ways
# the barrier fails leave such a Job stranded:
#
# * The combined tree failed post-rebase validation. That was reported as
#   awaiting_stable_base, so the retry ladder replayed the same clean rebase
#   onto the same parent head and failed the same grader until its budget ran
#   out. It is now StackBaseValidationFailed, which pr_open's repair branch
#   handles; a Workflow that failed the old way (or whose persisted template
#   predates the branch) gets the branch and its pr_open again, once.
# * The parent would not hold still (awaiting_stable_base). Waiting is right,
#   but the wait ends when the parent moves or lands -- and those events only
#   re-drove children that already had a PR.
#
# * The trailing pr_open of the repair branch replayed older work onto the
#   parent instead of publishing the head the branch had produced, and
#   conflicted (see .repaired_head_unpublished?).
#
# Both StackRebaseCoordinator (on the parent's events) and the reconciler
# (stranded_stacked_publication, for events it missed) come through here.
class StackedPublicationRedrive
  AWAITING_CLASSIFICATION = "awaiting_stable_base".freeze
  # The error class a failed validation was reported under before it had its
  # own failure; new failures never produce it for a validation failure.
  LEGACY_VALIDATION_ERROR_CLASS = "Steps::PrOpen::AwaitingStableBase".freeze
  LEGACY_VALIDATION_REASON = "validation_failed".freeze
  ARTIFACT = "stacked_publication_redrive".freeze
  SUPERSEDED_RETRY_REASON = "superseded by stacked publication redrive".freeze

  REASONS = %i[validation_failure_unrepaired repaired_head_unpublished stack_base_changed].freeze
  REPAIRED_HEAD_UNPUBLISHED = "repaired_head_unpublished".freeze

  Candidate = Data.define(:job, :workflow, :step, :run, :reason)
  Result = Data.define(:status, :message, :run) do
    def started? = status == :started
  end

  # The stranded publication of `job`, or nil. `parent_event: true` is a
  # parent moving or landing right now, which is itself the change an
  # awaiting_stable_base failure waits for.
  def self.candidate(job, parent_event: false)
    return nil unless job&.open?
    return nil if job.pr_number.present? || job.fork_review_pr_number.present? || job.external_pr_number.present?

    workflow = job.latest_workflow
    return nil unless workflow&.failed? && workflow.retry_available?

    # This classifier needs the failure source, not the declaration's retry
    # target. A branch recovery may target an earlier successful rebase step,
    # but the stranded-publication evidence still lives on the failed pr_open.
    step = Workflows::StepPreloader.sorted(
      workflow.steps.where(kind: "pr_open", state: "failed"), descending: true
    ).first
    return nil unless step&.kind == "pr_open" && step.failed?

    run = step.latest_run
    return nil unless run&.failed?

    reason =
      if unrepaired_validation_failure?(workflow, step, run)
        :validation_failure_unrepaired
      elsif repaired_head_unpublished?(workflow, step)
        :repaired_head_unpublished
      elsif awaiting_stable_base?(run) && (parent_event || stack_base_changed_since?(job, workflow, run))
        :stack_base_changed
      end
    return nil unless reason
    # A merge train landing the stack is about to move (or land) the parent;
    # its parent_merged event, or the next reconcile after it, re-drives.
    return nil if RebaseWorkflowSelector.active_merge_train_for_stack?(job)

    Candidate.new(job: job, workflow: workflow, step: step, run: run, reason: reason)
  end

  # A pr_open that did not get the repair branch for a failed validation:
  # one that failed the old way, or a new-style failure whose persisted
  # template had no branch to expand. The trailing pr_open inside a repair
  # branch is plain by design (its failure is final), so it never qualifies.
  def self.unrepaired_validation_failure?(workflow, step, run)
    details = step.details.to_h
    return false if details[StepDispatcher::BRANCH_PLAIN_STEP]
    return false if details["try_branch_expanded"]

    return true if details["failure_code"] == Steps::PrOpen::StackBaseValidationFailed::FAILURE_CODE

    awaiting = workflow.artifact(StackBaseFreshness::AWAITING_ARTIFACT)
    run.run_diagnostic&.error_class == LEGACY_VALIDATION_ERROR_CLASS &&
      awaiting.is_a?(Hash) && awaiting["reason"] == LEGACY_VALIDATION_REASON
  end

  # The trailing pr_open of a repair branch did not publish the head the
  # branch produced: placed on a worker without it, it rebuilt the branch
  # from an earlier implement checkpoint, replayed that onto the parent
  # again, and conflicted. pr_open now restores the repaired head before
  # replaying anything, so a Workflow that failed this way gets that pr_open
  # once more. Once per Workflow: if it fails again, that failure is final.
  def self.repaired_head_unpublished?(workflow, step)
    details = step.details.to_h
    return false unless details[StepDispatcher::BRANCH_PLAIN_STEP]
    return false unless details["failure_code"] == Steps::PrOpen::StackBaseRebaseConflict::FAILURE_CODE
    return false if workflow.artifact(ARTIFACT).to_h["reason"] == REPAIRED_HEAD_UNPUBLISHED

    workflow.steps.where(kind: "stack_base_agent_rebase", state: "succeeded").where("position < ?", step.position)
      .any? { |replay| replay.latest_run&.succeeded? && replay.latest_run.head_sha.present? }
  end

  def self.awaiting_stable_base?(run)
    run.run_failure_classification&.classification == AWAITING_CLASSIFICATION ||
      run.run_diagnostic&.problem_code == AWAITING_CLASSIFICATION
  end

  # Whether the stack base pr_open was waiting for has changed since this
  # failure: the parent landed or closed (the Job's base is no longer the
  # parent's branch), or the parent finished new work and holds still now.
  def self.stack_base_changed_since?(job, workflow, run)
    failed_at = run.finished_at || run.updated_at
    awaiting = workflow.artifact(StackBaseFreshness::AWAITING_ARTIFACT)
    parent_ref = awaiting["parent_ref"] if awaiting.is_a?(Hash)
    parent = job.parent_job

    if parent.nil? || !parent.open?
      return parent_ref.present? ? job.effective_base_branch.to_s != parent_ref.to_s : parent.present?
    end
    return false if WorkUnits::Ownership.active_for_job?(parent)

    parent.workflows.where(state: "succeeded").where("finished_at > ?", failed_at).exists?
  end

  def self.call(candidate)
    new(candidate).call
  end

  def initialize(candidate)
    @candidate = candidate
  end

  def call
    job = @candidate.job
    return result(:skipped, "#{job.slug} has active work") if WorkUnits::Ownership.active_for_job?(job)

    pending = job.auto_retry_attempts.pending.to_a
    blocking, superseded = pending.partition { |attempt| attempt.failure_classification != AWAITING_CLASSIFICATION }
    return result(:skipped, "#{job.slug} has a pending auto-retry") if blocking.any?

    ensure_repair_branch!
    @candidate.step.update!(details: @candidate.step.details.to_h.merge("remediation" => "resume_step"))
    superseded.each { |attempt| attempt.skip_stale_pending!(SUPERSEDED_RETRY_REASON) }
    retried = RetryFailedStepEnqueuer.call(workflow: workflow, failed_step: @candidate.step, restart_grade_loop: false)
    return result(:skipped, retried.error) unless retried.success?

    workflow.set_artifact!(ARTIFACT, {
      "reason" => @candidate.reason.to_s, "failed_run_id" => @candidate.run.id,
      "run_id" => retried.run.id, "at" => Time.current.iso8601
    })
    Rails.logger.info("[StackedPublicationRedrive] re-drove #{job.slug} pr_open (#{@candidate.reason})")
    result(:started, "re-drove #{job.slug} pr_open (#{@candidate.reason})", run: retried.run)
  end

  private

  def workflow = @candidate.workflow

  # A Workflow persisted its chain template when it was created, so one made
  # before pr_open could hand over a failed validation has a pr_open Try with
  # no branch for it. Without the branch the retried pr_open would fail
  # finally instead of repairing.
  def ensure_repair_branch!
    code = Steps::PrOpen::StackBaseValidationFailed::FAILURE_CODE
    try_id = @candidate.step.details.to_h["try_id"]
    matches = ->(node) { node.is_a?(Hash) && node["type"] == "try" && node["step"] == "pr_open" && (try_id.blank? || node["id"] == try_id) }
    template = Array(workflow.chain_template)
    return unless template.any? { |node| matches.call(node) && node.dig("on_failure", code).blank? }

    branch = Workflows::Base.stack_base_recovery_branch_template(code)
    workflow.extend_chain! do |nodes|
      nodes.each do |node|
        next unless matches.call(node) && node.dig("on_failure", code).blank?

        node["on_failure"] = node["on_failure"].to_h.merge(code => branch)
      end
    end
  end

  def result(status, message, run: nil)
    Result.new(status: status, message: message, run: run)
  end
end
