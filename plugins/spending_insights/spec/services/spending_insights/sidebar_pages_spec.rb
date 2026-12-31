require "rails_helper"

RSpec.describe SpendingInsights::SidebarPages do
  it "declares the spending sidebar page" do
    page = described_class.sidebar_pages.select { |entry| entry[:id] == "spending.dashboard" }.sole
    expect(page).to include(
      label: "Spending",
      label_key: "spending:nav_spending",
      path: "/insights/spending",
      paths: [ "/insights/spending" ],
      component: "spending_insights/SpendingInsights",
      icon: "spending"
    )
  end
end
