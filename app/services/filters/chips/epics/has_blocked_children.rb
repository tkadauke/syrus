module Filters
  module Chips
    module Epics
      class HasBlockedChildren < BooleanExists
        filter_name "has_blocked_children"
        label "Has blocked children"

        def apply
          children = Job.where(epic_id: scope.reselect(:id).reorder(nil))
          children = Job.visible_to(user, scope: children) if user
          blocked = Job.where(id: App::DashboardDependencyGates.blocked_ids(children)).select(:epic_id)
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
