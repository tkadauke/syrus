require "rails_helper"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"
require_relative "../../../support/monitor_investigations"

RSpec.describe Monitors::Investigations::Subscribers, :monitors do
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:incident) { incident_for(investigated_monitor) }
  let(:investigation) { incident.investigation }

  before { enable_monitors_plugin }

  def escalations = Notification.where(kind: "monitor_investigation_escalated", user: admin)

  it "subscribes to the Job's state changes and closing" do
    expect(described_class.subscriptions).to eq("job.state_changed" => :on_job_state_changed, "job.closed" => :on_job_closed)
  end

  it "marks an investigation whose Job failed as failed and hands it to the operator once" do
    described_class.on_job_state_changed(job_id: investigation.job_id, state: "failed")
    described_class.on_job_state_changed(job_id: investigation.job_id, state: "failed")

    expect(investigation.reload).to have_attributes(state: "failed", failure_code: "job_failed", escalation_reason: "failed")
    expect(escalations.count).to eq(1)
  end

  it "marks an investigation whose Job closed without a verdict as failed" do
    described_class.on_job_closed(job_id: investigation.job_id, closure_reason: "investigation_reported")

    expect(investigation.reload).to have_attributes(state: "failed", failure_code: "job_closed_without_verdict")
    expect(escalations.count).to eq(1)
  end

  it "ignores other states of the Job" do
    described_class.on_job_state_changed(job_id: investigation.job_id, state: "running")

    expect(investigation.reload).to be_started
    expect(escalations).to be_empty
  end

  it "leaves a reported investigation alone when its Job closes" do
    report(investigation, verdict: "environment")

    described_class.on_job_closed(job_id: investigation.job_id, closure_reason: "investigation_reported")

    expect(investigation.reload).to have_attributes(state: "reported", verdict: "environment")
    expect(escalations).to be_empty
  end

  it "ignores a Job that is no investigation" do
    expect { described_class.on_job_closed(job_id: 0, closure_reason: "obsolete") }.not_to raise_error
    expect(escalations).to be_empty
  end

  it "never retries: a verdict reported after the failure is refused and the investigation stays failed" do
    described_class.on_job_state_changed(job_id: investigation.job_id, state: "failed")

    expect(report(investigation).codes).to eq([ :investigation_not_started ])
    expect(investigation.reload).to be_failed
    expect(Monitors::Investigations::Starter.new.start(incident, started_by: "operator").codes).to eq([ :investigation_already_started ])
    expect(Job.where(investigation: true).count).to eq(1)
  end

  it "records a failing escalation as already escalated, so no second notice goes out" do
    Monitors::Investigations::Escalation.new.call(investigation, "failed")
    Monitors::Investigations::Escalation.new.call(investigation, "failed")

    expect(escalations.count).to eq(1)
    expect { Monitors::Investigations::Escalation.new.call(investigation, "bogus") }.not_to raise_error
  end
end
