module DataInvariants
  class AdminPages
    include Syrus::Host::AdminPage

    def self.admin_pages
      [ {
        id: "data_invariants.admin", label: "Data Invariants", label_key: "data_invariants:title",
        path: "/admin/data_invariants", paths: [ "/admin/data_invariants" ],
        component: "data_invariants/AdminRules", group_id: "operations", order: 75
      } ]
    end
  end
end
