module DataInvariants
  class SidebarPages
    include Syrus::Host::SidebarPage

    def self.sidebar_pages
      access = AppAccess.new(Syrus::Host::Current.user)
      return [] unless access.available?

      [ {
        id: "data_invariants.index", label: "Data Invariants", label_key: "data_invariants:title",
        path: "/data_invariants", paths: PATHS, component: "data_invariants/Rules",
        icon: "database", order: 37, authorize_path: access.method(:accessible?)
      } ]
    end
  end
end
