require "rails_helper"

RSpec.describe SyrusDev::InvariantAlertProvider do
  it "contributes the invariant banner, linking to the violations page, while violations are open" do
    InvariantViolation.create!(invariant_key: "retry_storms", fingerprint: "retry_storms:Job:1", severity: "critical",
                               subject_type: "Job", subject_id: 1, message_params: {}, details: {},
                               first_detected_at: Time.current, last_detected_at: Time.current)

    alert = described_class.system_alerts.sole
    expect(alert.id).to eq("invariant_violations")
    expect(alert.cta).to eq(text: "Open invariant violations", path: "/admin/invariants")
    expect(alert.action_steps).to eq([ "Open Admin → Invariants to see each violation&#39;s evidence and whether it is happening now or a historical sighting." ])
  end

  it "contributes nothing when no violation is open" do
    expect(described_class.system_alerts).to eq([])
  end
end
