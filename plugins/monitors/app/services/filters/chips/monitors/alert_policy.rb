module Filters
  module Chips
    module Monitors
      class AlertPolicy < Syrus::Host::Filters::Chips::EnumColumn
        filter_name "alert_policy"
        label "Alert policy"
        column :alert_policy
        values(*::Monitors::Monitor::ALERT_POLICIES)
      end
    end
  end
end
