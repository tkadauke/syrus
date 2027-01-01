module Incidents
  module UiSlots
    def self.ui_slots(slot:, context:)
      return [] unless slot == "settings.notifications" && Syrus::Host::Current.interactive_user

      [ { id: "incidents.notifications", component: "incidents/NotificationOptions", order: 10 } ]
    end
  end
end
