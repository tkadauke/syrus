module RetryJobs
  module Modes
    class FailedStep < Mode
      def initialize(retry_context: nil, recovery_action: nil, **arguments)
        super(**arguments)
        @retry_context = retry_context.to_s.strip.presence
        @recovery_action = recovery_action.to_s.presence
      end

      def preflight
        workflow = source_workflow
        return failure("No failed workflow is available to retry.") unless workflow
        return failure("Active mutation work must finish before retrying this Job.") if WorkUnits::Ownership.active_for_job?(job)

        eligibility = RetryWorkflowEligibility.call(job: job, workflow: workflow)
        return failure(eligibility.message) unless eligibility.eligible?
        step = RetryFailedStepEnqueuer.failed_step_for(workflow)
        refusal = workspace_refusal(workflow, step)
        return failure(refusal) if refusal
        return failure("No failed step or grader loop is available to retry.") unless step

        decision = RecoveryDecision.for(job: job, workflow: workflow)
        if self.class.guidance_required?(decision, workflow:) && @retry_context.blank?
          return failure("Guidance is required to repair a grader loop that stopped for no measurable progress.")
        end
        return failure("The requested recovery action is no longer recommended.") if @recovery_action && @recovery_action != decision.recommended_action

        success("source_workflow_id" => workflow.id, "failed_step_id" => step.id,
          "failed_step_kind" => step.kind, "source_snapshot_id" => WorkflowSourceSnapshots.current_for(workflow)&.id,
          "recovery_decision" => decision.as_json)
      end

      def execute(plan: nil)
        workflow = source_workflow
        return refused("No failed workflow is available to retry.") unless workflow

        plan ||= Recovery::Plan.for(workflow)
        decision = RecoveryDecision.new(plan).decision
        return refused("Guidance is required to repair a grader loop that stopped for no measurable progress.") if self.class.guidance_required?(decision, workflow:) && @retry_context.blank?

        OperatorRetryContext.with_context(workflow, @retry_context) do
          arguments = {
            workflow:,
            failed_step: plan.step,
            disable_session_resume: plan.disable_session_resume?,
            restart_grade_loop: plan.restart_grade_loop?,
            availability_operation: availability_operation
          }
          arguments[:agent_provider] = alternate_provider(plan) if alternate_provider_recovery?(plan)
          RetryFailedStepEnqueuer.call(**arguments)
        end
      end

      def recovery_action
        action = RecoveryDecision.for(job: job, workflow: source_workflow).recommended_action
        action == "operator_only" ? "repair" : action
      end

      def self.guidance_required?(decision, workflow:)
        decision.guidance == "required" && !decision.recommended_action.in?(%w[operator_only wait])
      end

      private

      def availability_operation = :retry_step

      def workspace_refusal(workflow, step)
        return "The failed workflow workspace is no longer available." unless workflow.retry_available?

        return unless step

        RetryFailedStepEnqueuer.resume_eligibility(workflow:, failed_step: step).message
      end

      def refused(message)
        RetryFailedStepEnqueuer::Result.new(run: nil, workflow: nil, step: nil, error: message)
      end

      def alternate_provider_recovery?(plan)
        plan.problem_code == ProviderContentRefusal::CLASSIFICATION
      end

      def alternate_provider(plan)
        refused = plan.run&.agent_provider.presence || plan.workflow.agent_provider
        ProviderRouting::Resolver.call(job:, task_key: "retry").each do |candidate|
          provider = candidate.provider.to_s
          next if provider.blank? || provider == refused.to_s
          next if App::ProviderAvailability.for_user(job.user, provider)&.dig(:open) == true

          return provider
        end
        nil
      end
    end
  end
end
