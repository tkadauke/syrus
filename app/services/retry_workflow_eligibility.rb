class RetryWorkflowEligibility
  CLOSED_JOB_STATES = %w[closed].freeze
  APPROVAL_JOB_STATES = %w[approved landing].freeze
  INELIGIBLE_JOB_STATES = (CLOSED_JOB_STATES + APPROVAL_JOB_STATES).freeze
  CANDIDATE_JOB_STATES = (Job.aasm.states.map { |state| state.name.to_s } - INELIGIBLE_JOB_STATES).freeze

  Result = Data.define(:eligible, :code, :message) do
    def eligible? = eligible
  end

  def self.call(...) = new(...).call

  # An idle Job has neither active Runs nor WorkUnits, so there is no
  # competing retry. Read the first opening attempt for all candidates at once.
  def self.eligible_idle_ids(jobs)
    openings = Workflow.where(job_id: jobs.map(&:id), trigger_kind: OPENING_TRIGGER_KINDS)
      .reorder(:created_at, :id).select(:id, :job_id, :started_at, :finished_at, :state)
      .each_with_object({}) { |workflow, rows| rows[workflow.job_id] ||= workflow }
    pending = openings.values.reject { |workflow| started?(workflow) }
    runs = Run.joins(:step).where(steps: { workflow_id: pending.map(&:id) })
    started = runs.where.not(started_at: nil).or(runs.terminal).pluck("steps.workflow_id").to_set
    jobs.filter_map do |job|
      opening = openings[job.id]
      job.id if opening && (started?(opening) || started.include?(opening.id)) && new(job:).job_refusal.nil?
    end.to_set
  end

  def self.started?(workflow)
    workflow.started_at.present? || workflow.finished_at.present? || workflow.running? || workflow.terminal?
  end

  # failed_landing_recovery: the caller rebuilds from the Job's published
  # checkpoint (a base refresh), which keeps the implemented work. A Job that
  # failed after its landing failed -- runaway protection, say -- cannot be
  # reapproved (that needs an implemented Job), so refusing this retry too
  # left it with no recovery action at all.
  def initialize(job:, workflow: nil, failed_landing_recovery: false)
    @job = job
    @workflow = workflow
    @failed_landing_recovery = failed_landing_recovery
  end

  def job_refusal
    return failure("closed", closed_job_message) if CLOSED_JOB_STATES.include?(job.state)
    return failure("approved", "Job is already approved for landing - unapprove it before retrying.") if APPROVAL_JOB_STATES.include?(job.state)
    if job.landing_failure_reason.present? && !(@failed_landing_recovery && job.failed?)
      return failure("landing_failed", "Landing failed - reapprove the Job or retry the failed landing workflow instead of retrying implementation.")
    end
    return failure("pr_ready", "PR is already current and checks are passing.") if pr_ready?
    nil
  end

  def call
    refusal = job_refusal
    return refusal if refusal

    return failure("active_run", "A Run is already in progress - wait for it to finish.") if other_active_run?
    return failure("duplicate_retry", "A retry workflow is already queued or running for this Job.") if duplicate_active_retry_workflow?
    return failure("superseded", "Retry workflow was superseded by a newer successful workflow.") if workflow_superseded?
    return failure("initial_not_run", "The initial workflow has not run yet - start or wait for it before retrying.") unless initial_workflow_ran?

    Result.new(eligible: true, code: nil, message: nil)
  end

  private

  attr_reader :job, :workflow

  def failure(code, message)
    Result.new(eligible: false, code: code, message: message)
  end

  def closed_job_message
    if job.infrastructure?
      "Thread is closed - use Start over to begin a new one."
    else
      "Thread is closed - reopen it to continue."
    end
  end

  def other_active_run?
    scope = job.runs.active
    scope = scope.where.not(step_id: workflow.steps.select(:id)) if workflow
    scope.exists?
  end

  def duplicate_active_retry_workflow?
    active_workflows = job.active_runtime_workflows
    unit_kinds_by_workflow_id = work_unit_kinds_by_workflow_id(active_workflows)

    active_workflows.any? do |active_workflow|
      # A blocked Workflow is waiting for an operator, not queued or running;
      # retrying is how it gets answered. RetryWorkflowEnqueuer releases it.
      next false if active_workflow.blocked?

      retry_workflow_attempt?(
        active_workflow,
        work_unit_kind: unit_kinds_by_workflow_id[active_workflow.id]
      ) && active_workflow.id != workflow&.id
    end
  end

  def workflow_superseded?
    retry_workflow_attempt?(workflow, work_unit_kind: work_unit_kind_for(workflow)) &&
      workflow.superseded_by_newer_successful_publication?
  end

  def retry_workflow_attempt?(candidate, work_unit_kind: nil)
    return false unless candidate

    WorkDefinitions.for(work_unit_kind || candidate.trigger_kind).retry_workflow_attempt?
  rescue WorkDefinitions::UnknownKind
    false
  end

  def work_unit_kinds_by_workflow_id(workflows)
    workflow_ids = workflows.map(&:id).compact
    return {} if workflow_ids.empty?

    WorkUnit.where(workflow_id: workflow_ids).pluck(:workflow_id, :kind).to_h
  end

  def work_unit_kind_for(candidate)
    return nil unless candidate

    WorkUnit.where(workflow_id: candidate.id).pick(:kind)
  end

  def pr_ready?
    job.pr_number.present? &&
      job.branch_name.present? &&
      job.commits_behind_base.to_i.zero? &&
      job.pr_checks_state == "passing"
  end

  # The workflow a Job opened with. Most Jobs open with `initial`, but a
  # main-branch repair Job opens with its own `main_branch_repair` workflow and
  # never has an `initial` one, so every automatic retry of a failed repair was
  # refused as "initial_not_run" and rescheduled an hour later, forever -- and
  # since no new repair is spawned for a main SHA a failed repair already
  # covers, one failed repair left main broken until main moved.
  OPENING_TRIGGER_KINDS = %w[ initial main_branch_repair external_pr_ingest ].freeze

  def initial_workflow_ran?
    initial = job.workflows.where(trigger_kind: OPENING_TRIGGER_KINDS).order(:created_at, :id).first
    return false unless initial
    return true if self.class.started?(initial)

    initial.runs.where.not(started_at: nil).exists? || initial.runs.terminal.exists?
  end
end
