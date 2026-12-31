require "rails_helper"

RSpec.describe AgentActivity::AdminPages do
  let_it_be(:seed_user) { Factories.user(admin: true) }
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:member) { Factories.user(admin: false) }

  it "is empty when there is no current user" do
    expect(described_class.admin_pages).to eq([])
  end

  it "is empty for a non-admin" do
    Current.api_user = member

    expect(described_class.admin_pages).to eq([])
  end

  it "declares the admin-wide page for an admin" do
    Current.api_user = admin

    page = described_class.admin_pages.select { |entry| entry[:id] == "agent_activity.admin" }.sole
    expect(page).to include(
      path: "/admin/agent_activity",
      component: "agent_activity/AdminAgentActivity",
      group_id: "operations"
    )
  end

  it "is empty when the plugin is disabled" do
    PluginRecord.find_by!(name: "agent_activity").update!(enabled: false)
    Current.api_user = admin

    expect(described_class.admin_pages).to eq([])
  ensure
    PluginRecord.find_by!(name: "agent_activity").update!(enabled: true)
  end
end
