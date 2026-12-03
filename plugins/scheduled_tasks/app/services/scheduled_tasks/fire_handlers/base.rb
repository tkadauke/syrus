module ScheduledTasks
  module FireHandlers
    class Base
      PR_PILEUP_POLICY = :pr_pileup_policy
      PR_BASED_AUTO_APPROVAL = :pr_based_auto_approval

      attr_reader :task, :occurrence

      def initialize(task, occurrence: nil)
        @task = task
        @occurrence = occurrence
      end

      def occurrence_job_attributes
        occurrence ? { scheduled_task_occurrence_id: occurrence.id } : {}
      end

      def applicable_behaviors = []

      def fire!(now:)
        raise NotImplementedError
      end
    end
  end
end
