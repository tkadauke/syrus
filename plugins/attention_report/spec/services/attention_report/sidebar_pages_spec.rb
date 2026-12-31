require "rails_helper"

RSpec.describe AttentionReport::SidebarPages do
  it "registers the attention report sidebar page" do
    page = described_class.sidebar_pages.select { |entry| entry[:id] == "attention_report.dashboard" }.sole
    expect(page).to include(
      path: "/insights/attention",
      paths: [ "/insights/attention" ],
      component: "attention_report/AttentionReport"
    )
  end
end
