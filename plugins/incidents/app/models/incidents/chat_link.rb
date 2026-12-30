module Incidents
  class ChatLink < Syrus::Host::Record
    self.table_name = "incident_chat_links"
    belongs_to :incident

    def self.context(user, group_id)
      groups = Syrus::Host::ChatSessions.groups_for(user).where(id: group_id)
      Policy.new(user).scope.where(id: where(group_id: groups.select(:id)).select(:incident_id))
    end
  end
end
