module DataInvariants
  extend Syrus::Host::PluginApi

  syrus_plugin "data_invariants" do
    requires_syrus nil
    experimental true
    display_name "Data Invariants"
    description "Versioned SQL rules for detecting inconsistent data in Syrus and external databases."
    long_description "Data Invariants stores database targets and SQL rules. Each returned row represents a violation. Administrators can inspect rule settings and targets without exposing SQL or credentials. This plugin currently stores definitions only and does not run queries or file Jobs."
    homepage "https://github.com/tkadauke/syrus"
    author "Thomas Kadauke"
    category "observability"
    default_enabled false
    disableable true
    depends_on [ "credential_store" ]

    toolkit permissions: "DataInvariants::PermissionProvider"
    route :get, "/api/v1/admin/data_invariants/targets", to: "api/v1/admin/data_invariants#targets"
    route :get, "/api/v1/admin/data_invariants/rules", to: "api/v1/admin/data_invariants#rules"
  end
end
