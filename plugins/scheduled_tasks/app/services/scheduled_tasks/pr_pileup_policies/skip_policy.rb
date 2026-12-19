module ScheduledTasks
  module PrPileupPolicies
    class SkipPolicy < Base
      def check_pileup
        return unless task.has_open_pr?(before_occurrence: occurrence)

        task.record_fire!(at: fire_service.now)
        ScheduledTasks::Fire::Result.new(job: nil, skipped: true, reason: "prior_pr_open")
      end
    end
  end
end
