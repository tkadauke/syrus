module Steps
  module PreflightLoopMember
    extend Base::RecoveryDeclarations
    recovery_family

    def self.recovery_loop_family = :preflight

    recovers_scope :run, retryable: true, with: :rerun_iteration, session: :fresh,
                   target: :loop_start, guidance: :none
    %i[git_transport_transient worker_environment_missing].each do |code|
      recovers code, with: :rerun_iteration, automatic: true, session: :fresh,
               target: :loop_start, guidance: :none
    end

    def self.included(handler)
      handler.extend(TargetResolution)
    end

    module TargetResolution
      def recovery_loop_role = :member
      def recovery_loop_family = :preflight

      def recovery_target_for(step, target:)
        return super unless %i[iteration loop_start].include?(target.to_sym)

        candidates = Workflows::StepPreloader.sorted(
          step.workflow.steps.where(iteration: step.iteration)
        ).select { |candidate| Step::Kind.handler_for(candidate.kind).recovery_loop_family == :preflight }

        candidates.find { |candidate| Step::Kind.handler_for(candidate.kind).recovery_loop_role == :start } ||
          candidates.first || step
      end
    end
  end
end
