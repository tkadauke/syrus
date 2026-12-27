require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::IncidentAlertProvider, :monitors do
  let(:monitor) { create_monitor_with_version(name: "checkout") }

  it "raises nothing without an open incident" do
    expect(described_class.system_alerts).to eq([])
  end

  it "raises one alarm for the open incidents nobody acknowledged" do
    confirm_failure(monitor)
    confirm_failure(create_monitor_with_version(name: "login"))

    alert = described_class.system_alerts.sole

    expect(alert).to have_attributes(id: "monitors_incidents", severity: :alarm)
    expect(alert.title).to eq("2 monitors have open incidents.")
    expect(alert.message).to include("checkout", "login")
    expect(alert.cta).to eq(text: "Open incidents", path: "/admin/monitors/incidents")
  end

  it "changes its dismissal key when the set of incidents changes" do
    confirm_failure(monitor)
    before = described_class.system_alerts.sole.dismissal_key

    confirm_failure(create_monitor_with_version(name: "login"))

    expect(described_class.system_alerts.sole.dismissal_key).not_to eq(before)
  end

  it "leaves out acknowledged and closed incidents" do
    confirm_failure(monitor)
    Monitors::Incident.sole.update!(acknowledged_at: Time.current, acknowledgement_reason: "on it")
    expect(described_class.system_alerts).to eq([])

    other = create_monitor_with_version(name: "login")
    confirm_failure(other)
    2.times { finish_run(other, "passed") }
    expect(described_class.system_alerts).to eq([])
  end

  it "is what the admin banners include beside other alerts" do
    confirm_failure(monitor)
    admin = Factories.user(admin: true)

    ids = SystemAlerts.active_for(user: admin).map(&:id)

    expect(ids).to include("monitors_incidents")
  end
end
