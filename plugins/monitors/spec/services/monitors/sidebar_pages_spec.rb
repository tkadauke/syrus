require "rails_helper"

RSpec.describe Monitors::SidebarPages do
  before { PluginRecord.find_or_create_by!(name: "monitors").update!(enabled: true, disableable: true) }

  it "offers the Monitors page, with the run inspector route, to a signed-in user" do
    Current.api_user = Factories.user

    page = described_class.sidebar_pages.sole

    expect(page).to include(path: "/monitors", component: "monitors/Monitors", label_key: "monitors:nav_monitors")
    expect(page.fetch(:paths)).to eq([ "/monitors", "/monitors/runs/:id" ])
  ensure
    Current.reset
  end

  it "offers nothing without a user or while disabled" do
    expect(described_class.sidebar_pages).to eq([])

    Current.api_user = Factories.user
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    expect(described_class.sidebar_pages).to eq([])
  ensure
    Current.reset
  end
end
