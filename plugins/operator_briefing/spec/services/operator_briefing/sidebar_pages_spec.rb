require "rails_helper"

RSpec.describe OperatorBriefing::SidebarPages do
  it "registers the top-level briefing sidebar page" do
    page = described_class.sidebar_pages.select { |entry| entry[:id] == "operator_briefing.dashboard" }.sole
    expect(page).to include(
      path: "/briefing",
      paths: [ "/briefing", "/briefing/history", "/briefing/topics/:id" ],
      component: "operator_briefing/Briefing"
    )
  end
end
