class JobDependency
  module SatisfactionModes
    class Base
      def initialize(dependency)
        @dependency = dependency
      end

      def dependency_succeeded?
        raise NotImplementedError
      end

      def execution_dependency_satisfied?
        dependency_succeeded?
      end

      def terminal_unsuccessful_for_execution?
        return false if dependency_succeeded?

        if dependency.depends_on_job
          dependency.depends_on_job.closed?
        elsif dependency.depends_on_epic
          dependency.depends_on_epic.archived?
        else
          false
        end
      end

      def validate!
        if dependency.required_deployment_stage_name.present?
          dependency.errors.add(:required_deployment_stage_name, "is only allowed for deployment-stage dependencies")
        end

        true
      end

      private

      attr_reader :dependency

      def upstream_proposal
        proposal = dependency.unresolved_chat_proposal
        proposal if proposal&.proposed? && proposal.direct_job_proposal?
      end
    end
  end
end
