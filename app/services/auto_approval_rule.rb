class AutoApprovalRule
  Result = Data.define(:approved, :reason, :mode, :source) do
    def approved? = approved
  end

  GRADER_FILES = [ ".syrus.yml", ".syrus/graders" ].freeze

  class Mode
    def self.for(name, rule:, source:)
      {
        "never" => Never,
        "if_graders_pass" => IfGradersPass,
        "if_graders_pass_and_tagged_safe" => IfGradersPassAndTaggedSafe
      }.fetch(name).new(name: name, rule: rule, source: source)
    end

    def initialize(name:, rule:, source:)
      @name = name
      @rule = rule
      @source = source
    end

    private

    attr_reader :name, :rule, :source

    def reject(reason)
      Result.new(approved: false, reason: reason, mode: name, source: source)
    end
  end

  class Never < Mode
    def apply_after_grader_success!(_grader_step)
      Result.new(approved: false, reason: "no_matching_rule", mode: "never", source: nil)
    end
  end

  class IfGradersPass < Mode
    def apply_after_grader_success!(grader_step)
      return reject("grader_not_repo_committed") unless rule.repo_committed_grader?(grader_step)

      rule.approve_after_grader_success!(mode: name, source: source, grader_step: grader_step)
    end
  end

  class IfGradersPassAndTaggedSafe < IfGradersPass
    def apply_after_grader_success!(grader_step)
      return reject("safe_tag_missing") unless rule.safe_tagged?

      super
    end
  end

  def self.for(job)
    new(job)
  end

  def initialize(job)
    @job = job
  end

  def apply_after_grader_success!(grader_step)
    mode, source = resolved_mode

    Mode.for(mode, rule: self, source: source).apply_after_grader_success!(grader_step)
  end

  def approve_after_grader_success!(mode:, source:, grader_step:)
    # The initial Workflow grades before pr_open. Approving then left a Job
    # approved with no PR whenever pr_open later failed; the Workflow's
    # success (after pr_open) re-evaluates the rule instead.
    unless @job.pr_number.present? || @job.external_pr_number.present?
      return Result.new(approved: false, reason: "pull_request_missing", mode: mode, source: source)
    end
    # Follow-up Workflows grade before they push. Approving then sent the PR
    # to landing before the graded commits reached it, and a failed push left
    # the Job approved on the head the feedback asked to change. The
    # Workflow's success re-evaluates the rule instead.
    if workflow_steps_remaining?(grader_step)
      return Result.new(approved: false, reason: "workflow_steps_remaining", mode: mode, source: source)
    end

    # Epic before Job (NY40): approving refreshes the Epic. Then reloaded as
    # with_lock would.
    Job.transaction do
      Lineage.lock!(@job)
      @job.reload(lock: true)
      @job.mark_implemented! if @job.may_mark_implemented?
      return Result.new(approved: false, reason: "job_not_approvable", mode: mode, source: source) unless @job.may_approve?
      # NY56 (B): a pending evidence warning means a person has to look.
      if WorkflowWarning.holds_automation?(@job)
        return Result.new(approved: false, reason: "evidence_warning_pending", mode: mode, source: source)
      end

      @job.approve!(
        via: "auto_rule",
        evidence: {
          "rule" => mode,
          "source" => source,
          "grader_step_id" => grader_step.id
        }
      )
    end

    # Dispatch the AutoMerge workflow inline instead of relying on
    # the next LandingQueueProcessor tick (or worse, leaving the Job
    # stuck in :landing with no workflow as the previous
    # `@job.land!` did — land! transitioned state but never
    # instantiated the workflow, jamming the queue). try_land! runs
    # the same guards LandingQueueProcessor's loop uses; if a
    # blockage is present (another Job currently landing, etc.) the
    # enqueued LandingQueueProcessorJob from approve!'s state-change
    # callback will pick it up on its tick.
    LandingQueueProcessor.try_land!(@job)

    audit!("auto_approval: approved via #{mode} from #{source} after grader step ##{grader_step.id}")
    Result.new(approved: true, reason: nil, mode: mode, source: source)
  end

  def resolved_mode
    candidates = []
    candidates << [ Job::Origin.auto_approve_mode(@job), "#{@job.origin}##{@job.origin_id}" ] if @job.origin_id.present?
    candidates << [ @job.epic&.auto_approve_mode, "Epic##{@job.epic.number}" ] if @job.epic_id
    candidates << [ @job.repository.auto_approve_mode, "Repository##{@job.repository_id}" ]
    candidates << [ @job.user.auto_approve_mode, "User##{@job.user_id}" ]

    candidates.each do |mode, source|
      next if mode.blank? || mode == "never"
      return [ mode, source ]
    end

    [ "never", nil ]
  end

  def safe_tagged?
    @job.tags.where("LOWER(tags.name) = ?", "safe").exists?
  end

  def repo_committed_grader?(grader_step)
    workflow = grader_step.workflow
    workflow.artifact("grade_plan_source").present? &&
      workflow.artifact("grade_plan_source") != "none" &&
      workflow.artifact("grade_plan_repo_committed") == true
  end

  private

  # Steps of the grader's Workflow that have not finished yet. Once the
  # Workflow has succeeded (the deferred re-evaluation) there are none.
  def workflow_steps_remaining?(grader_step)
    grader_step.workflow.steps.where.not(id: grader_step.id).where(state: %w[queued running blocked]).exists?
  end

  def audit!(message)
    run = @job.current_run
    return unless run

    JobLog.append!(run: run, chunk: message, kind: "system")
  end
end
