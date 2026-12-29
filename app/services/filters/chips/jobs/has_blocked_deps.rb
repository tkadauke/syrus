module Filters
  module Chips
    module Jobs
      class HasBlockedDeps < Base
        filter_name "has_blocked_deps"
        label "Has blocked deps"
        bucket :boolean
        operators :is_true, :is_false

        def apply
          blocked = App::DashboardDependencyGates.blocked_ids(scope)
          case op
          when :is_true  then scope.where(id: blocked)
          when :is_false then scope.where.not(id: blocked)
          else unsupported_op!
          end
        end
      end
    end
  end
end
