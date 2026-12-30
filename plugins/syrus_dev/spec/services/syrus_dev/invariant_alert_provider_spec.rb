require "rails_helper"
require_relative "../../support/invariant_episodes"

RSpec.describe SyrusDev::InvariantAlertProvider do
  include InvariantEpisodes

  it "contributes the invariant banner, linking to the violations page, while violations are open" do
    record_retry_storm

    alert = described_class.system_alerts.sole
    expect(alert.id).to eq("invariant_violations")
    expect(alert.cta).to include(text: I18n.t!("syrus_dev.invariants.alert_cta"), path: "/admin/invariants")
    expect(alert.action_steps).to include(ERB::Util.html_escape(I18n.t!("syrus_dev.invariants.alert_action")))
  end

  it "contributes nothing when no violation is open" do
    expect(described_class.system_alerts).to eq([])
  end
end
