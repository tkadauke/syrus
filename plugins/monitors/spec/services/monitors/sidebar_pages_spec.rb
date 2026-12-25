require "rails_helper"

RSpec.describe Monitors::SidebarPages, :monitors do
  let(:member) { Factories.user(admin: false) }
  let(:admin) { Factories.user(admin: true) }

  before do
    PluginRecord.find_or_create_by!(name: "credential_store").update!(enabled: true, disableable: true)
    PluginRecord.find_or_create_by!(name: "monitors").update!(enabled: true, disableable: true)
  end

  it "is empty without a current user" do
    expect(described_class.sidebar_pages).to eq([])
  end

  it "declares the incidents page for any authenticated user" do
    Current.api_user = member

    expect(described_class.sidebar_pages).to contain_exactly(
      include(id: "monitors.incidents", path: "/monitors/incidents", component: "monitors/MonitorIncidentsPage")
    )
  end

  it "declares the incidents page for an admin too" do
    Current.api_user = admin

    expect(described_class.sidebar_pages).to contain_exactly(
      include(id: "monitors.incidents", path: "/monitors/incidents", component: "monitors/MonitorIncidentsPage")
    )
  end

  it "is empty while the plugin is disabled" do
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    Current.api_user = member

    expect(described_class.sidebar_pages).to eq([])
  end
end
