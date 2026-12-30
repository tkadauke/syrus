module Incidents
  class WorkspaceTabs
    include Syrus::Host::WorkspaceTab

    def self.available_for?(chat)
      user = Syrus::Host::Current.interactive_user
      user && chat && ChatLink.context(user, chat.id).exists?
    end

    # Only advertise the tab. Fetch its contents with the viewer's session.
    def self.workspace_tabs
      [ { id: "incidents.linked", label: I18n.t("incidents.title"), label_key: "incidents:title",
          component: "incidents/LinkedIncidents", order: 25 } ]
    end
  end
end
