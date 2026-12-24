module Filters
  module Chips
    module Monitors
      class Name < Syrus::Host::Filters::Chips::StringColumn
        filter_name "name"
        label "Name"
        column :name
      end
    end
  end
end
