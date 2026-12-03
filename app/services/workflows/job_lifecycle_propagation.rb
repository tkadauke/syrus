module Workflows
  class JobLifecyclePropagation
    def self.start!(workflow) = new(workflow).start!
    def self.succeed!(workflow) = new(workflow).succeed!
    def self.fail!(workflow) = new(workflow).fail!
    def self.cancel!(workflow) = new(workflow).cancel!
    def self.reopen!(workflow) = new(workflow).reopen!

    def initialize(workflow)
      @workflow = workflow
    end

    # Landing-flow workflows own their Job state through landing-specific
    # machinery. Lifecycle-owner definitions do the same through workflow
    # hooks. Ordinary workflows drive their parent Job into :running here.
    # Whether starting `workflow` moves its Job to :running. The reconciler's
    # Job-state repair asks the same question (ReconcileJobStatesJob::Plan), so
    # a Job this leaves where it is -- a lifecycle-owning Workflow's Job, an
    # implemented Job under an implemented-state-compatible follow-up -- is not then
    # forced to :running on the next pass.
    def self.lifts_job_on_start?(workflow, job = workflow.job)
      return false if workflow.landing_workflow?
      return false if workflow.infrastructure_workflow?
      return false if job.implemented? && Workflow::TriggerKind.implemented_state_compatible?(workflow.trigger_kind)

      true
    end

    def start!
      return unless self.class.lifts_job_on_start?(workflow, job)

      StateTransition.with_source("propagate") do
        # A blocked Workflow that sat unanswered long enough had its Job parked
        # at :failed (ReconcileJobStatesJob::Plan, running/blocked). Answering
        # it resumes that same attempt, so the Job comes back with it, as a
        # reopened Workflow's does.
        if job.failed? && resuming_from_block? && job.may_retry_after_failure?
          job.retry_after_failure!
          job.save!
        end
        next unless job.may_start_running?

        job.start_running!
        job.save!
      end
    end

    # Follow-up workflows whose chains do not publish a PR should return the
    # Job to :implemented. PR-producing workflows that reached success without
    # publishing a PR are failed so the reconciler/operator can see the broken
    # publication path.
    def succeed!
      return if workflow.landing_workflow?
      return if workflow.infrastructure_workflow?
      return if job.implemented? || job.approved? || job.landing? || job.closed?

      StateTransition.with_source("propagate") do
        if job.failed? && job.may_retry_after_failure?
          job.retry_after_failure!
          job.save!
        end

        if pr_publication_missing_after_success?
          if job.may_mark_failed?
            job.mark_failed!
            job.save!
          end
          return
        end

        return unless job.may_mark_implemented?

        job.mark_implemented!
        job.save!
      end
      apply_deferred_auto_approval!
    end

    # When a workflow fails, drive ordinary Jobs into :failed. Trigger kinds
    # that own their Job lifecycle (see Workflow::TriggerKind#owns_job_lifecycle?)
    # either own their own hooks or keep landing/ingest state through
    # dedicated services.
    # Narrow on purpose: only a Workflow that never started at all. A Workflow
    # that *did* start while the Job stayed :queued is a different drift (the
    # start propagation was missed), the reconciler's ["queued", "running"]
    # pair already corrects it, and failing the Job from here would cascade a
    # workflow-scoped failure budget onto the Job.
    def never_started_while_job_queued?
      job.queued? && workflow.started_at.blank?
    end

    def fail!
      return if Workflow::TriggerKind.owns_job_lifecycle?(workflow.trigger_kind)
      return if newer_active_workflow?

      # Diagnostic no-diff follow-up on a PR: record evidence and keep the PR,
      # even for Jobs already back in review (implemented/approved), whose
      # state -- and approval -- stay untouched.
      if no_changes_produced_failure? && Workflows::CiFailureNotReproduced.applies?(workflow)
        unless job.landing? || job.closed?
          StateTransition.with_source("propagate") { Workflows::CiFailureNotReproduced.call(workflow) }
        end
        return
      end

      return if job.implemented? || job.approved? || job.landing? || job.closed?

      # "No changes" closes only a Job whose work never produced a PR. On a Job
      # with a PR, a follow-up that gave up without a diff says nothing about
      # the PR's work: closing it would drop an unmerged PR, and the `landed`
      # dependency mode counts a not_needed closure as landed. It fails.
      if no_changes_produced_failure? && !job_has_pull_request?
        return unless job.may_close?

        StateTransition.with_source("propagate") do
          job.close_with_reason!("not_needed")
        end
      else
        StateTransition.with_source("propagate") do
          # A workflow can fail before it ever starts -- its first Run fails
          # while the Workflow is still :queued, so propagate_start_to_job!
          # never ran and the Job never left :queued. `mark_failed` only
          # transitions from :running, and with whiny_transitions off the
          # guard below simply returned, leaving the Workflow :failed and the
          # Job :queued.
          #
          # That combination is invisible: "Just failed" filters on Job state,
          # so the Job reads healthy while nothing is working on it and
          # anything stacked behind it is blocked. the queued-workflow lifecycle regression sat that way for
          # fifteen hours with a three-Job chain waiting on it, and was only
          # found by an operator going looking.
          job.start_running! if never_started_while_job_queued? && job.may_start_running?
          next unless job.may_mark_failed?

          job.mark_failed!
          job.save!
        end
      end
    end

    def cancel!
      return if workflow.landing_workflow?
      return if workflow.coding_handoff_workflow?
      return if workflow.local_mode_handoff_workflow?
      return if workflow.infrastructure_workflow?
      return if workflow.superseded_cancellation?
      # Same rule as fail!: a Workflow that is no longer the Job's current
      # attempt does not decide the Job's state.
      return if newer_active_workflow?

      if cancelled_rebase_without_runs_on_triaging_job?
        StateTransition.with_source("propagate") do
          if job.may_restore_after_cancelled_rebase?
            job.restore_after_cancelled_rebase!
            job.save!
          end
        end
        return
      end

      return unless job.running? && job.may_mark_failed?

      StateTransition.with_source("propagate") do
        job.mark_failed!
        job.save!
      end
    end

    # Reopening a failed workflow for "Retry from failed step" resumes the
    # parent Job into active work without creating a new attempt.
    def reopen!
      return if workflow.landing_workflow?

      StateTransition.with_source("propagate") do
        if job.failed? && job.may_retry_after_failure?
          job.retry_after_failure!
          job.save!
        end

        if job.may_start_running?
          job.start_running!
          job.save!
        end
      end
    end

    def pr_publication_missing_after_success?
      publication_step_kinds = workflow.work_definition.review_publication_step_kinds
      return false if publication_step_kinds.empty?
      return false unless workflow.steps.where(kind: publication_step_kinds).exists?
      return false if workflow.steps.where(kind: publication_step_kinds, state: "succeeded").exists?
      # A Workflow closing its own Job ended early on purpose; nothing is left to publish.
      return false if workflow.own_job_closure_pending?
      return false if job.pr_number.present? || job.external_pr_number.present? || job.fork_review_pr_number.present?
      return false if job.infrastructure_job?
      return false if workflow.trigger_kind == "main_branch_repair" && (workflow.artifact("preflight_passed") || workflow.artifact("preflight_inconclusive"))

      true
    end

    private

    attr_reader :workflow

    def resuming_from_block?
      workflow.aasm.from_state == :blocked
    end

    # Auto-approval declines while a Job has no PR, and the initial Workflow
    # grades before opening one. Re-evaluate the rule from the Workflow's
    # passing grader Step once the Workflow (and so pr_open) has succeeded.
    def apply_deferred_auto_approval!
      return unless job.implemented?
      return unless job.pr_number.present? || job.external_pr_number.present?

      grader_step = workflow.steps.where(state: "succeeded").reorder(position: :desc, id: :desc).detect do |step|
        Step::Kind.fetch(step.kind).triggers_auto_approval
      rescue ArgumentError
        false
      end
      AutoApprovalRule.for(job).apply_after_grader_success!(grader_step) if grader_step
    end

    def job
      workflow.job
    end

    def newer_active_workflow?
      return false unless workflow.persisted?

      cutoff = workflow.created_at || Time.zone.at(0)
      active_workflow_ids = WorkUnits::Ownership.active_workflow_ids([ job.id ]).to_a - [ workflow.id ]
      return false if active_workflow_ids.empty?

      # Only a Workflow that decides the Job's state when it ends can take over
      # from this one. A child that manages its own Job lifecycle (visual_diff)
      # never propagates any end, so deferring to it dropped this outcome.
      job.workflows
        .where(id: active_workflow_ids)
        .where("created_at > ? OR (created_at = ? AND id > ?)", cutoff, cutoff, workflow.id)
        .reject(&:infrastructure_workflow?)
        .any?
    end

    def job_has_pull_request?
      job.pr_number.present? || job.external_pr_number.present? || job.fork_review_pr_number.present?
    end

    def no_changes_produced_failure?
      latest_failed_run = workflow.runs.where(state: "failed").reorder(created_at: :desc, id: :desc).first

      latest_failed_run&.run_diagnostic&.error_class == "Steps::Base::NoChangesProduced"
    end

    def cancelled_rebase_without_runs_on_triaging_job?
      workflow.trigger_kind.in?(%w[rebase stack_rebase]) &&
        workflow.runs.none? &&
        job.triaging?
    end
  end
end
