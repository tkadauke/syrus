module Incidents
  class ReminderReceipt < Syrus::Host::Record
    self.table_name = "incident_reminder_receipts"
  end
end
