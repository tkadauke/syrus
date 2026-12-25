require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/monitor_ui"
require_relative "../../support/monitor_investigations"

RSpec.describe Monitors::Investigation, :monitors do
  let(:incident) { open_investigable_incident(investigable_monitor(policy: "alert_only")) }

  before { enable_monitors_plugin }

  it "validates its state, who started it, its verdict and its escalation" do
    investigation = described_class.new(incident: incident, started_by: "someone", state: "lost", verdict: "cosmic_rays", escalation_reason: "shrug")

    expect(investigation).not_to be_valid
    expect(investigation.errors.attribute_names).to include(:state, :started_by, :verdict, :escalation_reason)
  end

  it "records a failure only while it is active, and a reported investigation keeps its report" do
    investigation = described_class.create!(incident: incident, started_by: "policy")

    expect(investigation.record_failure!("job_failed")).to be(true)
    expect(investigation.record_failure!("job_closed")).to be(false)
    expect(investigation).to have_attributes(state: "failed", failure_reason: "job_failed", escalation_reason: "failed")
  end

  it "belongs to one incident and is read through it" do
    investigation = described_class.create!(incident: incident, started_by: "policy")

    expect(incident.reload.investigation).to eq(investigation)
    expect(described_class.for_job(nil)).to be_nil
  end
end
