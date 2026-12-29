class StackRebasePlan
  STACK_ARTIFACT = "stack_rebase_jobs".freeze
  RESULTS_ARTIFACT = "stack_rebase_results".freeze
  AGENT_PENDING_ARTIFACT = "stack_rebase_agent_pending".freeze
  AGENT_PRE_SHAS_ARTIFACT = "stack_rebase_agent_pre_shas".freeze
  AGENT_PUSHES_ARTIFACT = "stack_rebase_agent_pushes".freeze

  def self.descendants_for(job)
    new(job).descendants
  end

  def self.ordered_jobs_for(job)
    new(job).ordered_jobs
  end

  def self.related_job_ids_for(job)
    root = job
    while root.parent_job.present? && traversable_parent_boundary?(root, root.parent_job)
      root = root.parent_job
    end
    new(root).ordered_jobs.map(&:id)
  end

  def self.lock_jobs_for(job)
    jobs = ordered_jobs_for(job)
    parent = job.parent_job
    if parent.present? && traversable_parent_boundary?(job, parent) && parent.epic_id != job.epic_id
      jobs << parent
    end
    jobs.uniq
  end

  def self.rebaseable_child?(child, parent, epic_edges: nil)
    child.open? &&
      child.branch_name.present? &&
      (child.pr_number.present? || child.external_pr_number.present?) &&
      traversable_parent_boundary?(child, parent, epic_edges:)
  end

  def self.traversable_parent_boundary?(job, parent, epic_edges: nil)
    return true if parent.epic_id == job.epic_id

    Feature.early_epic_dependency_execution_enabled? &&
      parent.repository_id == job.repository_id &&
      parent.epic.present? &&
      job.epic.present? &&
      !parent.epic.done? &&
      parent.epic.resolved_epic_dependency_policy == "linear" &&
      job.epic.resolved_epic_dependency_policy == "linear" &&
      (epic_edges ? epic_edges.include?([ job.epic_id, parent.epic_id ]) :
        EpicDependency.exists?(epic_id: job.epic_id, depends_on_epic_id: parent.epic_id))
  end

  # A landed parent's branch is deleted when its PR merges, so a child
  # rebased onto it fetched a ref that no longer exists and the whole stack
  # rebase failed right after the parent's merge train landed. A closed
  # parent hands the child to effective_base_branch, which resolves the
  # landing branch the parent merged into.
  def self.base_branch_for(job, base_overrides)
    parent = job.parent_job
    base_overrides[job.id].presence ||
      (parent&.branch_name.presence unless parent&.closed?) ||
      job.effective_base_branch
  end

  def self.artifacts_for(job:, artifacts: nil, pr: nil, base_branch: nil)
    jobs = ordered_jobs_for(job)
    base_overrides = {}
    first_base = base_branch.presence || pr&.base&.ref.to_s.presence
    base_overrides[job.id] = first_base if first_base.present?

    merged = RebaseTarget.artifacts(artifacts: artifacts, pr: pr, base_branch: base_branch, branch_name: job.branch_name) || {}
    merged[STACK_ARTIFACT] = jobs.map do |stack_job|
      {
        "job_id" => stack_job.id,
        "pr_number" => stack_job.pr_number || stack_job.external_pr_number,
        "branch_name" => stack_job.branch_name,
        "base_branch" => base_branch_for(stack_job, base_overrides),
        "parent_job_id" => stack_job.parent_job_id,
        "head_sha" => stack_job.head_sha
      }
    end
    merged
  end

  def initialize(job)
    @job = job
  end

  def descendants
    @descendants ||= walk_children(@job)
  end

  def ordered_jobs
    [ @job, *descendants ]
  end

  private

  def walk_children(parent)
    parent.stack_children.order(:id).flat_map do |child|
      next [] unless self.class.rebaseable_child?(child, parent)

      [ child, *walk_children(child) ]
    end
  end
end
