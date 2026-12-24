module Filters
  module Chips
    module Monitors
      # A monitor's state is derived from its runs, so it has no column: the
      # chip asks MonitorSummaries which monitors are in the wanted states.
      class State < Syrus::Host::Filters::Chips::Base
        filter_name "state"
        label "State"
        bucket :enum
        operators :is, :is_not, :is_one_of, :is_none_of
        values(*::Monitors::MonitorSummaries::STATES)

        def apply
          matching = ::Monitors::MonitorSummaries.ids_in_states(scope, Array(value))
          case op
          when :is, :is_one_of then scope.where(id: matching)
          when :is_not, :is_none_of then scope.where.not(id: matching)
          else unsupported_op!
          end
        end
      end
    end
  end
end
