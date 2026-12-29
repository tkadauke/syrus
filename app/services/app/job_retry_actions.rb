module App
  class JobRetryActions
    RECOVERY_ACTION_LABELS = {
      "rerun_unchanged" => "Rerun check",
      "retry_fresh_session" => "Retry in a fresh session",
      "resume" => "Resume execution",
      "repair_with_guidance" => "Repair with guidance",
      "restart_grade_loop" => "Restart grade loop",
      "answer_question" => "Answer question",
      "run_branch" => "Run recovery branch",
      "rebuild_unit" => "Rebuild work unit",
      "fresh_implementation" => "Restart implementation",
      "wait" => "Wait",
      "operator_only" => "Operator decision needed"
    }.freeze

    def self.for(job, can_release_lock: false)
      new(job, can_release_lock:).as_json
    end

    def initialize(job, can_release_lock: false)
      @job = job
      @can_release_lock = can_release_lock
    end

    def as_json
      {
        recovery_decision: RecoveryContract.for_job(job, workflow: latest_workflow)[:decision],
        recovery_timeline: recovery_timeline,
        recovery: recovery_action,
        failed_step: failed_step_action,
        agent_retries: repair_availability.offered_choices.map do |choice|
          choice.presentation.merge("path" => "/api/v1/app/jobs/#{job.id}/workflows/#{latest_workflow.id}/retry_step?mode=agent_retry&choice=#{choice.identity}")
        end,
        rerun_graders: grader_action,
        retry_from_source: source_action,
        failed_step_blocker: failed_step_blocker&.as_json,
        implementation: implementation_action,
        availability: repair_availability.entries.transform_values(&:as_json),
        releasable_work_unit_id: repair_availability.releasable_unit&.id
      }
    end

    private

    attr_reader :job

    def recovery_decision
      @recovery_decision ||= RecoveryDecision.for(job: job, workflow: latest_workflow)
    end

    def latest_workflow
      @latest_workflow ||= Recovery::WorkflowSelection.for(job)
    end

    def recovery_timeline
      job.recovery_interventions.map do |intervention|
        {
          id: intervention.id, action: intervention.action,
          actor: intervention.actor_display.presence || intervention.actor_type,
          actor_type: intervention.actor_type, origin: intervention.origin,
          reason: intervention.reason, guidance: intervention.guidance,
          source_revision: intervention.source_revision, resulting_revision: intervention.resulting_revision,
          performed_at: intervention.performed_at&.iso8601
        }.compact
      end
    end

    def failed_step
      @failed_step ||= RetryFailedStepEnqueuer.failed_step_for(latest_workflow) if latest_workflow&.failed?
    end

    def failed_step_action
      return unless repair_availability.retry_step.available?

      {
        key: "retry_failed_step",
        label: failed_step_label,
        workflow_id: latest_workflow.id,
        step_id: failed_step.id,
        step_kind: failed_step.kind,
        step_label: Step::Kind.label_for(failed_step.kind),
        path: "/api/v1/app/jobs/#{job.id}/workflows/#{latest_workflow.id}/retry_step"
      }
    end

    def grader_action
      return unless repair_availability.rerun_graders.available?

      {
        key: "rerun_graders", label: I18n.t("repairs.rerun_graders"),
        workflow_id: latest_workflow.id,
        path: "/api/v1/app/jobs/#{job.id}/workflows/#{latest_workflow.id}/retry_step?mode=rerun_graders"
      }
    end

    def source_action
      return unless repair_availability.retry_from_source.available?

      {
        guidance_required: RetryJobs::Modes::RetryFromSource.guidance_required?(recovery_decision, workflow: latest_workflow),
        key: "retry_from_source", label: I18n.t("repairs.retry_from_source"),
        workflow_id: latest_workflow.id, step_id: failed_step.id, step_kind: failed_step.kind,
        step_label: Step::Kind.label_for(failed_step.kind),
        path: "/api/v1/app/jobs/#{job.id}/workflows/#{latest_workflow.id}/retry_step?mode=retry_from_source"
      }
    end

    def recovery_action
      action = recovery_decision.recommended_action
      return if action.in?(%w[operator_only wait close_no_change abandon])

      if action == "fresh_implementation"
        return implementation_action&.merge(label: recovery_action_label)
      end

      source_run_id = recovery_decision.evidence[:source_run_id]
      if action.in?(%w[resume answer_question])
        if action == "answer_question"
          question = AgentQuestion.active.joins(:run).find_by(runs: { job_id: job.id })
          return unless question
          return { key: action, label: recovery_action_label, path: "/api/v1/app/agent_questions/#{question.id}/answer", body: { answer_question: true } }
        end

        return unless source_run_id && repair_availability.resume_session.available?

        return {
          key: action, label: recovery_action_label, path: "/api/v1/app/jobs/#{job.id}/resume",
          body: { source_run_id: source_run_id, recovery_action: action }
        }
      end

      base = failed_step_action
      base&.merge(key: action, label: recovery_action_label, body: { recovery_action: action })
    end

    def repair_availability
      @repair_availability ||= Repairs::Availability.new(job, can_release_lock: @can_release_lock)
    end

    def failed_step_blocker
      @failed_step_blocker ||= RetryFailedStepEnqueuer.preflight(workflow: latest_workflow) if failed_step
    end

    def implementation_action
      return unless implementation_preflight.eligible?

      {
        key: "retry_implementation",
        label: implementation_action_label,
        path: "/api/v1/app/jobs/#{job.id}/retry_implementation"
      }
    end

    # The operator already settled this workflow's failed publication through
    # branch divergence recovery (replaced, adopted, or discarded). Retrying the
    # step would publish the same choice again, and offering it kept "Retry
    # failed step" as the Job's headline action, ahead of approving the Job
    # the recovery had just made approvable.
    def branch_divergence_resolved?
      latest_workflow&.failed? && latest_workflow.artifact("branch_divergence_recovery").present?
    end

    def implementation_preflight
      @implementation_preflight ||= RetryJobs::Modes::Implementation.new(job: job).preflight
    end

    def failed_step_label
      return recovery_action_label if recovery_decision.recommended_action == "retry_fresh_session"
      return recovery_action_label if failed_step&.kind == "grader_fanout" && failed_step.loop_id.present?
      return "Retry merge train now" if latest_workflow&.trigger_kind == "merge_train"

      Workflow::TriggerKind.retry_label_for(latest_workflow.trigger_kind, step_kind: failed_step&.kind)
    end

    def implementation_action_label
      if job.failed? && recovery_decision.recommended_action == "fresh_implementation"
        return recovery_action_label
      end

      "Retry implementation"
    end

    def recovery_action_label
      RECOVERY_ACTION_LABELS.fetch(recovery_decision.recommended_action, "Retry")
    end

    def merge_train_dispatch_blocked?
      return false unless latest_workflow&.trigger_kind == "merge_train"

      merge_train_dispatcher_blocker_reason.present?
    end

    def merge_train_dispatcher_blocker_reason
      train = merge_train_for_latest_workflow
      return unless train

      if train.bundle_backed?
        JobBundleDispatcher.blocker_reason(train.repository, bypass_cooldown: true)
      else
        MergeTrainDispatcher.blocker_reason(train.epic, bypass_cooldown: true)
      end
    end

    def merge_train_for_latest_workflow
      train_id = latest_workflow&.artifact("merge_train_id")
      return if train_id.blank?

      MergeTrain.find_by(id: train_id)
    end
  end
end
