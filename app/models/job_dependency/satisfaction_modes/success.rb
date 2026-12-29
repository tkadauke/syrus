class JobDependency
  module SatisfactionModes
    class Success < Base
      def dependency_succeeded?
        return dependency.depends_on_epic.done? if dependency.depends_on_epic_id.present?
        return resolved_dependency_succeeded? if dependency.resolved?

        dependency.referenced_epic&.done? == true
      end

      def execution_dependency_satisfied?
        dependency_succeeded? || dependency_ready_for_execution?
      end

      private

      def resolved_dependency_succeeded?
        dependency.depends_on_job.dependency_succeeded? || same_epic_dependency_approved?
      end

      def same_epic_dependency_approved?
        # Whole-Epic gates have no downstream Job and require strict success.
        return false unless dependency.respond_to?(:job)
        return false if dependency.job&.epic_id.blank?
        return false unless dependency.depends_on_job&.epic_id == dependency.job.epic_id

        dependency.depends_on_job.approved? || dependency.depends_on_job.landing?
      end

      def dependency_ready_for_execution?
        parent = dependency.depends_on_job
        return false unless parent
        return false unless parent.implemented? ||
          ((parent.approved? || parent.landing?) && parent.repository_id == dependency.job.repository_id)

        parent.pr_number.present? && parent.branch_name.present? && parent.head_sha.present?
      end
    end
  end
end
