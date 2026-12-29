module Incidents
  class SidebarPages
    include Syrus::Host::SidebarPage

    def self.sidebar_pages
      [ {
        id: "incidents.index", label: I18n.t("incidents.title"), path: "/incidents",
        paths: [ "/incidents", "/incidents/:id" ], component: "incidents/Incidents",
        icon: "document", order: 39
      } ]
    end
  end
end
