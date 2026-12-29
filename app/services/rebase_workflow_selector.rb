class RebaseWorkflowSelector
  TRIGGER_KINDS = %w[ rebase stack_rebase ].freeze

  def self.instantiate(job:, artifacts: nil, agent_provider: nil, pr: nil, base_branch: nil, requested_by: "system")
    RebaseRequestOrigin.for(requested_by)
    artifacts = (artifacts || {}).merge("requested_by" => requested_by.to_s)
    WorkUnits::Launcher.instantiate(
      kind: definition_for(job), job:, artifacts:, agent_provider:, pr:, base_branch:
    )
  end

  def self.definition_for(job, epic_edges: nil)
    stack_rebase?(job, epic_edges:) ? "stack_rebase" : "rebase"
  end

  # A descendant can only be reached through a rebaseable direct child.
  # Load those edges once for the listing, including cross-Epic evidence.
  def self.group_by_definition(jobs)
    return {} if jobs.empty?

    ActiveRecord::Associations::Preloader.new(records: jobs, associations: [ :parent_job, :stack_children ]).call
    epic_edges = Set.new
    if Feature.early_epic_dependency_execution_enabled?
      records = jobs + jobs.flat_map(&:stack_children)
      ActiveRecord::Associations::Preloader.new(records:, associations: { epic: :repository }).call
      epic_edges = EpicDependency.where(epic_id: records.filter_map(&:epic_id), depends_on_epic_id: jobs.filter_map(&:epic_id))
        .pluck(:epic_id, :depends_on_epic_id).to_set
    end
    jobs.group_by { |job| definition_for(job, epic_edges:) }
  end

  def self.stack_rebase?(job, epic_edges: nil)
    children = epic_edges ? job.stack_children : job.stack_children.reorder(:id)
    children.any? { |child| StackRebasePlan.rebaseable_child?(child, job, epic_edges:) } || stack_member_with_parent?(job)
  end

  def self.stack_member_with_parent?(job)
    job.parent_job.present? && job.parent_job.open? && job.parent_job.branch_name.present?
  end
  private_class_method :stack_member_with_parent?

  def self.active_for_stack?(job)
    active_for_jobs?([ job ])
  end

  def self.active_for_jobs?(jobs)
    job_ids = related_job_ids_for(jobs)
    return false if job_ids.empty?

    WorkUnits::Ownership.active_unit_members_for_job_ids(job_ids, kinds: TRIGGER_KINDS).exists?
  end

  def self.active_for_jobs(jobs)
    job_ids = related_job_ids_for(jobs)
    return Workflow.none if job_ids.empty?

    active_workflows_for_job_ids(job_ids)
  end

  def self.related_jobs_for(job)
    ids = related_job_ids_for([ job ])
    return [] if ids.empty?

    Job.where(id: ids).order(:id).to_a
  end

  def self.active_merge_train_for_stack?(job)
    active_merge_trains_for_jobs([ job ]).exists?
  end

  def self.active_merge_trains_for_jobs(jobs)
    job_ids = related_job_ids_for(jobs)
    return MergeTrain.none if job_ids.empty?

    MergeTrain.active.joins(:members).where(merge_train_members: { job_id: job_ids }).distinct
  end

  # The rebases occupying the repository's concurrency slots. Only runnable
  # units count: a blocked unit (an operator's manual pause, a missing
  # capable worker) is not rebasing anything. Three manually paused rebases
  # once held all CONCURRENT_REBASES_PER_REPO slots for days, and no PR in
  # the repository -- approved work included -- could be rebased to land.
  def self.active_in_repository(repository)
    unit_ids = WorkUnit
      .where(state: WorkUnits::Ownership::RUNNABLE_STATES, kind: TRIGGER_KINDS, repository_id: repository.id)
      .where.not(workflow_id: nil)
      .pluck(:workflow_id)

    Workflow.where(id: unit_ids.uniq)
  end

  # The subset of active_for_jobs whose WorkUnit an operator paused. Such a
  # rebase still blocks a merge train or bundle for its stack -- it can resume
  # and force-push the member branches the train is integrating -- but it will
  # not finish on its own, so callers name it instead of reporting a rebase
  # that "must finish".
  def self.paused_for_jobs(jobs)
    job_ids = related_job_ids_for(jobs)
    return Workflow.none if job_ids.empty?

    workflow_ids = WorkUnits::Ownership
      .active_unit_members_for_job_ids(job_ids, kinds: TRIGGER_KINDS)
      .joins(:work_unit)
      .where(work_units: { state: "blocked", blocked_reason: WorkUnits::Gates::ManualPause::REASON })
      .where.not(work_units: { workflow_id: nil })
      .distinct
      .pluck("work_units.workflow_id")

    Workflow.where(id: workflow_ids.uniq)
  end

  PAUSED_REBASE_REASON_PREFIX = "paused rebase workflow".freeze

  def self.paused_rebase_reason(workflow, landing_label)
    job = workflow.job
    "#{PAUSED_REBASE_REASON_PREFIX} #{workflow.slug} (#{job&.slug}) is paused and needs an operator: " \
      "resume or cancel it before the #{landing_label} starts"
  end

  def self.active_workflows_for_job_ids(job_ids)
    unit_ids = WorkUnits::Ownership
      .active_unit_members_for_job_ids(job_ids, kinds: TRIGGER_KINDS)
      .joins(:work_unit)
      .where.not(work_units: { workflow_id: nil })
      .distinct
      .pluck("work_units.workflow_id")

    Workflow.where(id: unit_ids.uniq)
  end
  private_class_method :active_workflows_for_job_ids

  def self.related_job_ids_for(jobs)
    Array(jobs).compact.flat_map { |job| StackRebasePlan.related_job_ids_for(job) }.uniq
  end
  private_class_method :related_job_ids_for
end
