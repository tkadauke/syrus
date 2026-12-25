module Filters
  module Chips
    module Monitors
      # A monitor's state is derived from its runs (Monitors::MonitorStatus),
      # so this resolves the ids in that state and filters on them.
      class State < Syrus::Host::Filters::Chips::Base
        filter_name "state"
        label "State"
        bucket :enum
        operators :is, :is_not, :is_one_of, :is_none_of
        values(*::Monitors::MonitorStatus::STATES)

        def apply
          ids = ::Monitors::MonitorStatus.ids_in_states(requested_states, scope: scope.unscope(:where, :order, :limit))
          case op
          when :is, :is_one_of then scope.where(id: ids)
          when :is_not, :is_none_of then scope.where.not(id: ids)
          else unsupported_op!
          end
        end

        private

        def requested_states = Array(value).map(&:to_s)
      end
    end
  end
end
