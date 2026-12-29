module Filters
  module Chips
    module Epics
      class HasEpicDependency < BooleanExists
        filter_name "has_epic_dependency"
        label "Has epic dependency"

        include App::DependencyStatusSql

        def apply
          apply_exists(epic_dependency_blocking_exists_sql("epics"))
        end
      end
    end
  end
end
