class StackRebaseCoordinator
  SUPERSEDABLE_RETRY_CLASSIFICATION = "awaiting_stable_base".freeze

  def self.parent_amended(parent)
    new(parent).parent_amended
  end

  def self.parent_merged(parent)
    new(parent).parent_merged
  end

  def self.parent_closed(parent)
    new(parent).parent_closed
  end

  def initialize(parent)
    @parent = parent
  end

  def parent_amended
    children = stack_children_for_rebase
    refresh_stack_footers(@parent, *children)
    children.each do |child|
      enqueue_rebase(child)
    end
  end

  def parent_merged
    @parent.stack_children.find_each do |child|
      child.update!(parent_job: nil)
      retarget_child_pull_request(child)
      refresh_stack_footers(@parent, child)
      next if landed_with_parent?(child)

      if child.branch_name.present? && child.pr_number.present?
        enqueue_rebase(child)
      elsif !redrive_unpublished_child(child)
        child.start_pending_workflows_if_dependencies_satisfied!
      end
    end
  end

  def parent_closed
    refresh_stack_footers(@parent, *@parent.stack_children)
  end

  private

  # A merge train lands a whole stack at once: the parent closes as merged a
  # few seconds before the child does. A child merged by the same train as
  # its parent has nothing left to rebase onto.
  def landed_with_parent?(child)
    parent_train_ids = MergeTrainMember.where(job: @parent, state: "merged").select(:merge_train_id)
    MergeTrainMember.where(job: child, state: "merged", merge_train_id: parent_train_ids).exists?
  end

  def stack_children_for_rebase
    @parent.stack_children.order(id: :desc).to_a
  end

  def enqueue_rebase(child)
    return if child.closed?
    return redrive_unpublished_child(child) if child.pr_number.blank?
    return if child.branch_name.blank?
    return if WorkUnits::Ownership.active_for_job?(child)
    return if RebaseWorkflowSelector.active_merge_train_for_stack?(child)
    return if automatic_rebase_deferred_until_epic_materialized?(child)
    return if automatic_rebase_deferred_to_pending_retry?(child)

    workflow = RebaseWorkflowSelector.instantiate(job: child, base_branch: child.effective_base_branch)
    WorkUnits::Launcher.start!(workflow)
  end

  # A child whose pr_open failed on the stack base barrier has no PR, so there
  # is no branch to rebase -- but the parent moving or landing is exactly the
  # change it was waiting for. Replaying its finished work onto the parent
  # again is its pr_open, not a rebase Workflow. Returns whether it re-drove.
  def redrive_unpublished_child(child)
    candidate = StackedPublicationRedrive.candidate(child, parent_event: true)
    return false unless candidate
    return false if automatic_rebase_deferred_until_epic_materialized?(child)

    StackedPublicationRedrive.call(candidate).started?
  end

  # A failed workflow with a pending auto-retry is neither running nor finished,
  # so the ownership guard does not see it. Rebasing under it would force-push
  # the branch out from beneath a workspace the retry is about to replay.
  # `awaiting_stable_base` is the exception: the step is failing *on* the
  # rebase, so retrying cannot help and the rebase supersedes the attempt.
  # Operator-initiated rebases do not pass through this coordinator.
  def automatic_rebase_deferred_to_pending_retry?(child)
    pending = child.auto_retry_attempts.pending.to_a
    return false if pending.empty?

    blocking, superseded = pending.partition { |a| a.failure_classification != SUPERSEDABLE_RETRY_CLASSIFICATION }
    if blocking.any?
      Rails.logger.info("[StackRebaseCoordinator] #{child.slug} has a pending auto-retry; skipping automatic cascade")
      return true
    end

    superseded.each { |a| a.skip_stale_pending!("superseded by stack rebase") }
    false
  end

  def automatic_rebase_deferred_until_epic_materialized?(child)
    epic = child.epic
    return false unless epic
    return false if epic.fully_materialized_for_stack_rebase?

    Rails.logger.info("[StackRebaseCoordinator] #{child.slug} needs stack rebase but #{epic.slug} is not fully materialized; skipping automatic cascade")
    true
  end

  def retarget_child_pull_request(child)
    return if child.pr_number.blank?

    base = child.effective_base_branch
    GithubClient.for(repository: child.repository, user: child.user)
                .update_pull_request_base(child.repository.slug, child.pr_number, base: base)
  rescue StandardError => e
    Rails.logger.info(
      "[StackRebaseCoordinator] failed to retarget PR for #{child.slug} " \
      "to #{base || child.repository.default_branch}: #{e.class}: #{e.message}"
    )
  end

  def refresh_stack_footers(*jobs)
    jobs.compact.uniq.each do |job|
      PrStackFooter.refresh!(job)
    rescue StandardError => e
      Rails.logger.info("[StackRebaseCoordinator] failed to refresh stack footer for #{job.slug}: #{e.class}: #{e.message}")
    end
  end
end
