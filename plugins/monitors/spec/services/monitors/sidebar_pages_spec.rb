require "rails_helper"

RSpec.describe Monitors::SidebarPages, :monitors do
  let_it_be(:seed_user) { Factories.user(admin: true) }
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:member) { Factories.user(admin: false) }

  before do
    PluginRecord.find_or_create_by!(name: "credential_store").update!(enabled: true, disableable: true)
    PluginRecord.find_or_create_by!(name: "monitors").update!(enabled: true, disableable: true)
  end

  it "is empty without a current user and visible to a signed-in member" do
    expect(described_class.sidebar_pages).to eq([])

    Current.api_user = member
    expect(described_class.sidebar_pages).to include(include(id: "monitors.index", path: "/monitors"))
  end

  it "routes monitor, target and module bookmarks alongside the existing pages" do
    Current.api_user = admin

    expect(described_class.sidebar_pages).to include(
      include(
        id: "monitors.index", path: "/monitors", component: "monitors/MonitorsPage",
        paths: a_collection_including(
          "/monitors", "/monitors/runs/:id", "/monitors/new", "/monitors/failures", "/monitors/incidents",
          "/admin/monitors/incidents", "/admin/monitors/runs/:id", "/monitors/targets", "/monitors/targets/:id",
          "/monitors/modules", "/monitors/modules/:id", "/monitors/:id/edit", "/monitors/:id"
        ),
        icon: "activity"
      )
    )
  end

  it "is empty while the plugin is disabled" do
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    Current.api_user = admin

    expect(described_class.sidebar_pages).to eq([])
  end
end
