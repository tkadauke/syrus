class ReconcileJobStatesJob < ApplicationJob
  queue_as :control_plane

  # States the reconciler will TRY to fix. Referenced by WorkEngine::Reconciler.
  RECONCILABLE_STATES = %w[ queued running implemented failed ].freeze
  # How long a Job may read :running while its latest Workflow sits blocked
  # (an agent cannot-proceed report or an unanswered question) before the
  # reconciler moves it to :failed with needs-attention. Matches the
  # zombie_workflows invariant's blocked_threshold.
  BLOCKED_WORKFLOW_PARK_THRESHOLD = ENV.fetch("SYRUS_BLOCKED_WORKFLOW_PARK_HOURS", "72").to_f.hours
  BLOCKED_WORKFLOW_ATTENTION_REASON = "agent_cannot_proceed".freeze

  def perform
    WorkEngine::Reconciler.request(source: self.class.name)
    Rails.logger.info("[ReconcileJobStatesJob] delegated to unified work-engine reconciler")
  end

  # Called by WorkEngine::Reconciler#classify_completed_infrastructure_jobs.
  def terminal_workflow?(workflow)
    workflow && %w[ succeeded failed cancelled blocked ].include?(workflow.state)
  end

  # Detection + transition plan for one Job. Returns nil when the
  # Job is already consistent with its latest workflow.
  # Used by WorkEngine::Reconciler, WorkEngine::RepairExecutor, and Admin::StuckJobExplainer.
  class Plan
    attr_reader :job, :target_state, :from_state, :reason

    def self.for(job)
      latest_wf = job.latest_workflow
      return nil unless latest_wf
      return nil if job.runaway_protection.present? && !failed_landing_start_blocker_with_ready_pr?(job, latest_wf)
      return nil if lifecycle_owned_child_workflow?(latest_wf)

      case [ job.state, latest_wf.state ]
      when [ "failed", "succeeded" ]
        return nil if latest_workflow_missing_pr_publication?(job, latest_wf)

        # Workflow recovered (e.g. via Retry-from-failed-step or
        # follow-up workflow), but Job.state was left at :failed
        # because propagate_succeed_to_job was called when the Job
        # was not :running and the old code returned early.
        new(job, target_state: "implemented",
                  reason: "latest workflow :succeeded but Job stuck at :failed",
                  steps: %i[ retry_after_failure! mark_implemented! ])

      when [ "failed", "running" ]
        # Operator reopened the workflow (or a polling-instantiated
        # follow-up workflow started) but propagate_reopen / propagate_start
        # couldn't lift the Job from :failed. Keep it queued to match
        # retry-from-failed-step's operator-visible state.
        new(job, target_state: "queued",
                  reason: "latest workflow :running but Job stuck at :failed",
                  steps: %i[ retry_after_failure! ])

      when [ "failed", "queued" ]
        # A newer retry/follow-up workflow was created after an older
        # repair workflow failed, but the older terminal callback left
        # the Job at :failed. Return it to :queued so the visible Job
        # state matches the actionable workflow waiting to run.
        new(job, target_state: "queued",
                  reason: "latest workflow :queued but Job stuck at :failed",
                  steps: %i[ retry_after_failure! ])

      when [ "failed", "cancelled" ]
        # A deliberate stop (operator cancel, stale-work repair, closure)
        # leaves the Job failed on purpose -- JobLifecyclePropagation.cancel!
        # marks it so -- and nothing relaunches it, so :queued would read
        # "waiting to run" with no work behind it (decision NY6).
        return nil if deliberately_cancelled?(latest_wf)

        # A cascade or conflict cancellation that will be relaunched:
        # lifting to :queued matches the work about to start.
        new(job, target_state: "queued",
                  reason: "latest workflow :cancelled but Job stuck at :failed",
                  steps: %i[ retry_after_failure! ])

      when [ "failed", "failed" ]
        if failed_landing_start_blocker_with_ready_pr?(job, latest_wf)
          return new(job, target_state: "approved",
                    reason: "latest workflow :failed only because landing start was blocked, but approved ready PR publication remains valid",
                    steps: %i[ restore_approved_after_landing_start_blocker! ],
                    revalidate: lambda { |locked_job|
                      failed_landing_start_blocker_with_ready_pr?(locked_job, locked_job.latest_workflow)
                    })
        end

        # A branch-diverged pr_open failure can be repaired by adopting or
        # discarding in favor of the current PR branch. If that recovery is
        # already recorded on the latest failed workflow, the PR is the source
        # of truth and the Job should be actionable for approval again.
        return nil unless recovered_branch_divergence_ready_pr?(job, latest_wf)
        return nil if active_runtime_work?(job)

        new(job, target_state: "implemented",
                  reason: "latest workflow :failed but recovered branch divergence shows Job has a ready PR",
                  steps: %i[ retry_after_failure! mark_implemented! ])

      when [ "implemented", "running" ]
        # Workflow restarted (reopened) after a successful run, but
        # Job didn't follow into :running. This happens when
        # workflow.reopen fires on a :succeeded → :failed → :running
        # cycle and Job had already advanced to :implemented from
        # the original success.
        #
        # Not drift when starting this Workflow would not have lifted the
        # Job, or when the Workflow already published its PR: Steps::PrOpen
        # marks the Job implemented while the rest of the chain (reviews,
        # graders) still runs, so :implemented is the lifecycle's own answer.
        return nil unless Workflows::JobLifecyclePropagation.lifts_job_on_start?(latest_wf, job)
        return nil if workflow_published_review_pr?(latest_wf)

        new(job, target_state: "running",
                  reason: "latest workflow :running but Job stuck at :implemented",
                  steps: %i[ start_running! ])

      when [ "running", "succeeded" ]
        if latest_workflow_missing_pr_publication?(job, latest_wf)
          return new(job, target_state: "failed",
                    reason: "latest workflow :succeeded without publishing a tracked PR",
                    steps: %i[ mark_failed! ])
        end

        # Workflow finished but propagate_succeed_to_job didn't lift
        # the Job to :implemented (e.g. the catch-all's
        # may_mark_implemented? guard raced with another transition).
        # Only act if the Job genuinely has no active work — don't
        # interfere with a brand-new workflow that just started.
        return nil if active_runtime_work?(job)

        new(job, target_state: "implemented",
                  reason: "latest workflow :succeeded but Job stuck at :running",
                  steps: %i[ mark_implemented! ])

      when [ "running", "failed" ]
        # Workflow failed but propagate_fail_to_job didn't fire (e.g.
        # the after-callback was skipped because the workflow row
        # was written through update_columns or a raw SQL update).
        # Only act if the Job has no other active work.
        return nil if active_runtime_work?(job)

        new(job, target_state: "failed",
                  reason: "latest workflow :failed but Job stuck at :running",
                  steps: %i[ mark_failed! ])

      when [ "running", "blocked" ]
        # The Workflow stopped for a person -- an agent cannot-proceed report
        # or an unanswered question -- and nobody has come. Its WorkUnit keeps
        # the Job lock on purpose (the hold), but the Job reading :running for
        # weeks claims work that is not happening. Past the threshold, with
        # nothing else runnable on the Job, surface it as :failed with
        # needs-attention, the state operator surfaces list as waiting on a
        # person. The blocked Workflow stays as it is: answering it resumes it
        # (JobLifecyclePropagation lifts the Job back), Retry retires it.
        return nil unless parkable_blocked_workflow?(job, latest_wf)

        new(job, target_state: "failed",
                  reason: "latest workflow :blocked #{blocked_hours(latest_wf)}h (#{blocked_reason_for(latest_wf)}) but Job still :running",
                  steps: %i[ mark_failed! ],
                  after_apply: ->(parked) { parked.set_needs_attention!(reason: BLOCKED_WORKFLOW_ATTENTION_REASON) unless parked.needs_attention? })

      when [ "running", "cancelled" ]
        # Workflow was cancelled (operator stop, deploy interruption,
        # or workflow cascade), but the Job missed the terminal
        # propagation and still looks active. With no active work left,
        # surface it as failed so the normal Retry / Start-over actions
        # are available instead of leaving it in the dashboard's running
        # set forever.
        return nil if active_runtime_work?(job)

        new(job, target_state: "failed",
                  reason: "latest workflow :cancelled but Job stuck at :running",
                  steps: %i[ mark_failed! ])

      when [ "queued", "succeeded" ]
        return nil if latest_workflow_missing_pr_publication?(job, latest_wf)

        # Should rarely happen — implies an old workflow finished
        # but the Job got bounced back to :queued without a new
        # workflow being instantiated. Treat the workflow's success
        # as the source of truth.
        return nil if active_runtime_work?(job)

        new(job, target_state: "implemented",
                  reason: "latest workflow :succeeded but Job stuck at :queued",
                  steps: %i[ start_running! mark_implemented! ])

      when [ "queued", "failed" ]
        # The pair every other queued/* case had except this one, and the one
        # that matters most for visibility: a Workflow whose first Run fails
        # before the Workflow starts leaves the Job at :queued, because
        # `mark_failed` only transitions from :running and the propagation
        # guard silently no-ops. The Job then reads healthy in every operator
        # surface -- "Just failed" filters on Job state -- while nothing works
        # on it and anything stacked behind it stays blocked. the queued-workflow lifecycle regression sat
        # like that for fifteen hours.
        return nil if active_runtime_work?(job)

        new(job, target_state: "failed",
                  reason: "latest workflow :failed but Job stuck at :queued",
                  steps: %i[ start_running! mark_failed! ])

      when [ "queued", "running" ]
        # Workflow#start normally transitions queued Jobs to running.
        # If that callback is interrupted or bypassed, the Job remains
        # invisible as actively progressing even though its latest
        # workflow owns live work. A Workflow whose start deliberately leaves
        # the Job alone (it owns the Job's lifecycle) is not that case.
        return nil unless Workflows::JobLifecyclePropagation.lifts_job_on_start?(latest_wf, job)

        new(job, target_state: "running",
                  reason: "latest workflow :running but Job stuck at :queued",
                  steps: %i[ start_running! ])

      when [ "queued", "cancelled" ]
        # A stale auto-retry can be cancelled after a previous retry
        # already published a current, passing PR. In that shape the
        # latest Workflow is no longer the source of truth; the ready
        # PR plus earlier successful publication is.
        return nil unless ready_pr_with_successful_publication?(job, latest_wf)
        return nil if active_runtime_work?(job)

        new(job, target_state: "implemented",
                  reason: "latest workflow :cancelled but ready PR publication shows Job should be :implemented",
                  steps: %i[ start_running! mark_implemented! ])
      end
    end

    def self.parkable_blocked_workflow?(job, workflow)
      blocked_at = workflow.finished_at || workflow.updated_at
      return false unless blocked_at && blocked_at <= Time.current - BLOCKED_WORKFLOW_PARK_THRESHOLD
      return false if job.any_active_run?
      # The blocked Workflow's own WorkUnit is active (blocked) by design; it
      # is not progress. Anything queued or running on the Job is.
      return false if WorkUnits::Ownership.runnable_job_ids([ job.id ]).include?(job.id)

      !job.workflows.where(state: Workflow::TriggerKind::ACTIVE_STATES).exists?
    end

    def self.blocked_hours(workflow)
      ((Time.current - (workflow.finished_at || workflow.updated_at)) / 1.hour).round
    end

    def self.blocked_reason_for(workflow)
      cannot_proceed = workflow.artifact("cannot_proceed")
      reason = cannot_proceed["reason"] if cannot_proceed.is_a?(Hash)
      reason ||= workflow.work_unit&.blocked_reason
      reason.to_s.squish.truncate(160).presence || "no reason recorded"
    end

    def self.active_runtime_work?(job)
      return false unless job

      WorkUnits::TerminalWorkflowSync.for_job(job)
      job.reload.active_runtime_work?
    end

    # The same list the cancelled-workflow relaunch repair treats as "do not
    # relaunch", so the two agree on which stops are final.
    def self.deliberately_cancelled?(workflow)
      reason = workflow.artifact("start_cancelled_reason").presence || workflow.artifact("cancelled_reason")
      reason.to_s.in?(WorkEngine::Reconciler::DELIBERATE_CANCELLED_WORKFLOW_REASONS)
    end

    def self.lifecycle_owned_child_workflow?(workflow)
      definition = workflow.work_definition
      definition.child? && definition.manages_own_job_lifecycle?
    rescue WorkDefinitions::UnknownKind
      false
    end

    def self.ready_pr_with_successful_publication?(job, latest_wf)
      return false unless job.pr_number.present?
      return false unless job.branch_name.present?
      return false unless job.commits_behind_base.to_i.zero?
      return false unless job.github_mergeable_state == "clean"
      return true if workflow_published_ready_pr?(job, latest_wf)
      return false unless job.pr_checks_state == "passing"

      successful_publication_for_branch?(job, latest_wf)
    end

    def self.latest_workflow_missing_pr_publication?(job, latest_wf)
      return false unless latest_wf
      return false unless latest_wf.steps.where(kind: "pr_open").exists?
      return false if latest_wf.steps.where(kind: "pr_open", state: "succeeded").exists?
      return false if job.pr_number.present? || job.external_pr_number.present? || job.fork_review_pr_number.present?
      return false if job.infrastructure_job?
      return false if latest_wf.trigger_kind == "main_branch_repair" && (latest_wf.artifact("preflight_passed") || latest_wf.artifact("preflight_inconclusive"))

      true
    end

    def self.failed_landing_start_blocker_with_ready_pr?(job, latest_wf)
      return false unless latest_wf&.failed?
      return false unless latest_wf.landing_workflow?
      return false unless LandingQueueReentry.landing_start_blocker?(latest_wf.failure_reason.presence || latest_wf.artifact("failure_reason") || WorkUnits::StartBlock.for(latest_wf).reason)
      return false unless job.landing_failure_kind&.landing_start_blocker?
      return false unless job.approved_at.present?
      return false unless job.pr_number.present?
      return false unless job.branch_name.present?
      return false unless job.commits_behind_base.to_i.zero?
      return false unless job.github_mergeable_state == "clean"
      successful_publication_for_branch?(job, latest_wf)
    end

    def self.workflow_published_review_pr?(workflow)
      kinds = workflow.work_definition.review_publication_step_kinds.presence || %w[pr_open]
      workflow.steps.where(kind: kinds, state: "succeeded").exists?
    rescue WorkDefinitions::UnknownKind
      workflow.steps.where(kind: "pr_open", state: "succeeded").exists?
    end

    def self.workflow_published_ready_pr?(job, workflow)
      return false unless workflow

      publication_branch = workflow.artifact("publication_branch").presence
      return true if publication_branch == job.branch_name

      workflow.steps.where(kind: "pr_open", state: "succeeded").exists?
    end

    def self.successful_publication_for_branch?(job, latest_wf)
      branch_name = job.branch_name.presence
      return false unless branch_name
      current_head = job.mergeability_head_sha.presence || job.pr_checks_sha.presence
      return false unless current_head

      job.workflows
         .where(state: "succeeded")
         .where("id < ?", latest_wf.id)
         .any? do |workflow|
           next false unless workflow.artifact("publication_branch").presence == branch_name
           next false unless Workflows::ImmutableReviewHeadBarrier.reviewed_head_sha(workflow) == current_head

           Workflows::ImmutableReviewHeadBarrier.required_reviews_satisfied?(workflow)
         end
    end

    def self.recovered_branch_divergence_ready_pr?(job, latest_wf)
      return false unless job.pr_number.present?
      return false unless job.branch_name.present?
      return false unless latest_wf&.failed?
      return false unless latest_wf.artifact("branch_divergence_recovery").is_a?(Hash)
      return false unless latest_wf.artifact("branch_divergence_recovery")["action"].in?(%w[
        superseded_by_current_pr_branch
        adopted_current_pr_head
      ])

      divergence = latest_wf.artifact("branch_divergence")
      return false unless divergence.is_a?(Hash)

      remote_sha = divergence["remote_sha"].presence
      return false if remote_sha.blank?

      current_head = job.mergeability_head_sha.presence || job.pr_checks_sha.presence
      current_head == remote_sha
    end

    def initialize(job, target_state:, reason:, steps:, after_apply: nil, revalidate: nil)
      @job = job
      @from_state = job.state
      @target_state = target_state
      @reason = reason
      @steps = steps
      @after_apply = after_apply
      @revalidate = revalidate
    end

    def apply!
      # Epic before Job (NY40): moving the Job refreshes its Epic. Then
      # reloaded as with_lock would.
      Job.transaction do
        Lineage.lock!(job)
        job.reload(lock: true)
        # Re-check: the world may have moved between detection and
        # the lock. If the Job is no longer in the from_state we
        # observed, the plan is stale.
        return if job.state != @from_state
        # Some repairs depend on evidence outside the Job row. Re-evaluate it
        # after taking the Job lock so a poll that moved the PR HEAD between
        # detection and application cannot make a stale plan authoritative.
        return if @revalidate && !@revalidate.call(job)

        StateTransition.with_source(
          "reconciler",
          reason: "reconcile_job_state",
          metadata: {
            "repair_action" => "reconcile_job_state",
            "repair_reason" => reason,
            "target_state" => target_state,
            "from_state" => from_state
          }
        ) do
          @steps.each do |event|
            guard = "may_#{event.to_s.chomp('!')}?"
            break unless job.public_send(guard)

            job.visual_diff_transition_source_workflow_id = latest_workflow_id_for_visual_diff if event == :mark_implemented!
            job.public_send(event)
            job.save!
          end
          @after_apply&.call(job) if job.state == target_state
        end
      end
    ensure
      job.visual_diff_transition_source_workflow_id = nil
    end

    def latest_workflow_id_for_visual_diff
      job.latest_workflow&.id
    end
  end
end
