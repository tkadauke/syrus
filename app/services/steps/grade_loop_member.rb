module Steps
  module GradeLoopMember
    extend Base::RecoveryDeclarations
    recovery_family

    def self.recovery_loop_family = :grade

    recovers :grader_failure, with: :repair_with, automatic: false, session: :fresh,
             target: :loop_start, guidance: :required
    recovers :loop_exhausted_after_grader_failure, with: :restart_grade_loop, automatic: false,
             session: :fresh, target: :loop_start, guidance: :required
    recovers :landing_repair_flaky_retry_exhausted, with: :rerun_iteration, automatic: false,
             session: :fresh, target: :iteration, guidance: :none
    recovers_scope :run, retryable: true, with: :rerun_iteration, session: :fresh,
                   target: :iteration, guidance: :none

    def self.included(handler)
      handler.extend(TargetResolution)
    end

    module TargetResolution
      def recovery_loop_role = :member
      def recovery_loop_family = :grade

      def recovery_target_for(step, target:)
        return super unless %i[iteration loop_start].include?(target.to_sym)

        members = Workflows::StepPreloader.sorted(
          step.workflow.steps.where(loop_id: step.loop_id, iteration: step.iteration)
        ).select { |candidate| Step::Kind.handler_for(candidate.kind).recovery_loop_family == :grade }

        # A cancelled collector can request recovery on behalf of an earlier
        # failed generator. Resume verification before entering fanout.
        pending = Generate.pending_generation(step.workflow)
        pending_step = members.find { |candidate| candidate.id == pending.fetch("step_id") } if pending
        pending_step || members.find { |candidate| Step::Kind.handler_for(candidate.kind).recovery_loop_role == :start } ||
          members.first || step
      end
    end
  end
end
