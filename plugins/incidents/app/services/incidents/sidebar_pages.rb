module Incidents
  class SidebarPages
    include Syrus::Host::SidebarPage

    def self.sidebar_pages
      [ {
        id: "incidents.index", label: I18n.t("incidents.title"), path: "/incidents",
        paths: [ "/incidents", "/incidents/:id" ], component: "incidents/Incidents",
        smart_folder_api_path: "/api/v1/app/incidents", smart_folder_subject: SmartFolders::SUBJECT,
        smart_folder_all_link: false,
        backlinks_api_path: "/api/v1/app/incident_backlinks", backlink_types: %w[job epic doc failure run workflow repository],
        notification_settings: Syrus::Host::Current.interactive_user && %w[title levels repositories channels].to_h do |key|
          [ "incident-#{key}", "incidents:alerts.#{key}" ]
        end,
        icon: "document", order: 39
      } ]
    end
  end
end
