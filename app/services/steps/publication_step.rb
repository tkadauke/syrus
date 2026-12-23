module Steps
  module PublicationStep
    extend Base::RecoveryDeclarations
    recovery_family

    recovery_uses :git, :github_api

    Problem::Kind.entries.select { |problem| %i[git github_api].include?(problem.origin) }.each do |problem|
      recovers problem.code, with: problem.default_remediation, automatic: problem.retryable,
               session: :fresh, target: :self, guidance: :none
    end

    recovers :pr_publication_missing_after_success, with: :retry_step, automatic: true,
             session: :fresh, target: :self, guidance: :none
    recovers :landing_base_moved_regrade, with: :branch, automatic: true,
             session: :fresh, target: :self, guidance: :none
    recovers :awaiting_stable_base, with: :defer, automatic: true,
             session: :fresh, target: :self, guidance: :none

    # Declared at the raise sites in the publication and rebase steps.
    %i[handoff_fix_missing rebase_no_progress base_moved].each do |code|
      problem = Problem::Kind.resolve(code)
      recovers code, with: problem.default_remediation, automatic: problem.retryable,
               session: :fresh, target: :self, guidance: :none
    end

    def self.included(handler)
      handler.extend(TargetResolution)
    end

    module TargetResolution
      def recovery_publication_role = :member

      def recovery_target_for(step, target:)
        return super unless target.to_sym == :branch_head

        candidates = Workflows::StepPreloader.sorted(
          step.workflow.steps.where("position <= ?", step.position), descending: true
        )
        candidates.find do |candidate|
          Step::Kind.handler_for(candidate.kind).recovery_publication_role == :branch_head
        end || step
      end
    end
  end
end
