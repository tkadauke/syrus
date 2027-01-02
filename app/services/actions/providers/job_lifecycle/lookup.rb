module Actions
  module Providers
    class JobLifecycle
      # Candidates are already scoped to visible, authorized Jobs. Review and
      # execution check the live policy and full preflight again.
      class Lookup
        def initialize(jobs, user)
          @jobs = jobs
          @ids = jobs.map(&:id)
          @user = user
        end

        def predicate(key)
          return method(:approve?) if key == "approve"
          return method(:repair?) if key == "repair"
          return method(:retry_implementation?) if key == "retry_implementation"
          return ->(job) { retryable.include?(job.id) } if key == "run_again"
          return ->(job) { !busy.include?(job.id) && !job.has_pull_request? } if key == "move_to_backlog"
          return ->(job) { !busy.include?(job.id) } if %w[start release_from_backlog].include?(key)
          return ->(job) { !job.infrastructure? && job.may_reopen? } if key == "reopen"
          return ->(_job) { true } if key == "dismiss_workflow"

          ->(job) { JobLifecycle.new(job, @user).public_send(key) == true }
        end

        private

        def busy
          @busy ||= WorkUnits::Ownership.active_job_ids(@ids) | Run.active.where(job_id: @ids).pluck(:job_id)
        end

        def retryable
          @retryable ||= RetryWorkflowEligibility.eligible_idle_ids(@jobs.reject { |job| busy.include?(job.id) })
        end

        def approve?(job)
          !job.investigation? && job.can_add_job_approval?(@user) && job.auto_merge_enabled?
        end

        def repair?(job)
          # Abandon alone makes the picker useful. Only resolve hold and
          # stale-lock alternatives when delivery evidence prevents abandon.
          @deployed ||= JobDeploymentStageStatus.where(job_id: @ids).pluck(:job_id).to_set
          return true if job.may_close? && job.landed_sha.blank? && !job.emergency_landed_at && !@deployed.include?(job.id)

          JobLifecycle.new(job, @user).repair
        end

        def retry_implementation?(job)
          return false if job.no_change_needed?

          workflow = latest[job.id]
          return false unless workflow
          # Operator waits can retire their own active work. Publication
          # history and resumable failures also require the full preflight.
          if workflow.running? || workflow.blocked? || job.has_pull_request? || complex_failures.include?(workflow.id)
            return JobLifecycle.new(job, @user).retry_implementation
          end

          retryable.include?(job.id) && (job.failed? || workflow.failed? || workflow.cancelled?) &&
            !workflow.infrastructure_workflow? && !workflow.landing_workflow?
        end

        def latest
          @latest ||= begin
            refs = Job.latest_workflow_refs_for(@ids)
            Workflow.where(id: refs.values.map(&:first)).index_by(&:job_id)
          end
        end

        def complex_failures
          @complex_failures ||= Step.where(workflow_id: latest.values.map(&:id))
            .where.not(kind: RetryJobs::Modes::Implementation::IMPLEMENTATION_FAILURE_STEP_KINDS)
            .distinct.pluck(:workflow_id).to_set
        end
      end
    end
  end
end
