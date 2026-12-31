module Filters
  module Chips
    module AgentActivity
      class Status < Syrus::Host::Filters::Chips::Base
        filter_name "status"
        label "Status"
        bucket :enum
        operators :is, :is_one_of
        values "running", "succeeded", "failed", "timed_out", "silent_timed_out", "aliveness_failed", "operator_killed", "stopped", "orphaned"

        def apply
          values = Array(value)
          predicates = values.map { |status| predicate_for(status.to_s) }
          return scope.none if predicates.empty?

          scope.where(predicates.reduce { |left, right| "(#{left}) OR (#{right})" })
        end

        private

        def predicate_for(status)
          return ::AgentActivity::SessionsQuery.running_process_exists_sql if status == "running"

          ::AgentActivity::SessionsQuery.latest_process_outcome_sql(status)
        end
      end
    end
  end
end
