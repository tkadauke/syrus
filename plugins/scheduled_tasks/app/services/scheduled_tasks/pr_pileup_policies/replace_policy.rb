module ScheduledTasks
  module PrPileupPolicies
    class ReplacePolicy < Base
      def check_pileup
        fire_service.close_prior_open_prs(before_occurrence: occurrence)
        nil
      end
    end
  end
end
