require "rails_helper"

RSpec.describe Monitors::SidebarPages, :monitors do
  let!(:seed_user) { Factories.user(admin: true) }

  before do
    PluginRecord.find_or_create_by!(name: "credential_store").update!(enabled: true, disableable: true)
    PluginRecord.find_or_create_by!(name: "monitors").update!(enabled: true, disableable: true)
  end

  it "declares a top-level primary navigation entry for any user, outside /admin" do
    Current.api_user = Factories.user(admin: false)

    expect(described_class.sidebar_pages).to contain_exactly(
      include(
        id: "monitors.index", path: "/monitors", component: "monitors/MonitorsPage", section: "primary",
          paths: [ "/monitors", "/monitors/runs/:id", "/monitors/new", "/monitors/incidents", "/monitors/targets", "/monitors/modules", "/monitors/:id/edit", "/monitors/:id" ]
      )
    )
    expect(described_class.sidebar_pages.flat_map { |page| page[:paths] }).to all(satisfy { |path| !path.start_with?("/admin") })
  end

  it "is empty while the plugin is disabled" do
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)

    expect(described_class.sidebar_pages).to eq([])
  end
end
