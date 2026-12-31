require "rails_helper"

RSpec.describe Monitors::AdminPages, :monitors do
  let_it_be(:seed_user) { Factories.user(admin: true) }
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:member) { Factories.user(admin: false) }

  before do
    PluginRecord.find_or_create_by!(name: "credential_store").update!(enabled: true, disableable: true)
    PluginRecord.find_or_create_by!(name: "monitors").update!(enabled: true, disableable: true)
  end

  it "is empty without a current user and for a non-admin" do
    expect(described_class.admin_pages).to eq([])

    Current.api_user = member
    expect(described_class.admin_pages).to eq([])
  end

  it "declares the monitors page and the run inspector path for an admin" do
    Current.api_user = admin

    expect(described_class.admin_pages).to include(
      include(
        id: "monitors.index", path: "/admin/monitors", component: "monitors/MonitorsPage",
        paths: a_collection_including("/admin/monitors", "/admin/monitors/runs/:id", "/admin/monitors/new", "/admin/monitors/targets", "/admin/monitors/modules", "/admin/monitors/templates", "/admin/monitors/:id/edit", "/admin/monitors/:id"), group_id: "operations"
      )
    )
  end

  it "is empty while the plugin is disabled" do
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    Current.api_user = admin

    expect(described_class.admin_pages).to eq([])
  end
end
