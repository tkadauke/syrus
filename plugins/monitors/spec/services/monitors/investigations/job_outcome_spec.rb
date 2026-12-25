require "rails_helper"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"
require_relative "../../../support/monitor_tools"
require_relative "../../../support/monitor_investigations"

# A failed investigation, and one that ends without reporting, go to the
# operator as a decision. Nothing starts them again.
RSpec.describe Monitors::Investigations::JobOutcome, :monitors do
  include ActiveJob::TestHelper

  let(:monitor) { investigable_monitor(policy: "alert_only") }
  let(:incident) { open_investigable_incident(monitor) }
  let!(:investigation) { start_investigation(incident) }

  before { enable_monitors_plugin }

  def escalations = Notification.where(kind: "monitor_investigation_escalated")

  it "subscribes to the events that end an investigation's Job" do
    expect(Monitors::Subscribers.subscriptions.keys).to match_array(%w[job.state_changed job.closed job.runaway_stopped])
    expect(Syrus::Events.subscribers_for("job.state_changed").map(&:first)).to include(Monitors::Subscribers)
  end

  { "failed" => "job_failed", "implemented" => "no_verdict", "no_change_needed" => "no_verdict", "closed" => "job_closed" }.each do |state, reason|
    it "fails the investigation with #{reason} and escalates once when its Job ends #{state} without a report" do
      Monitors::Subscribers.on_job_state_changed({ job_id: investigation.job_id, state: state })
      Monitors::Subscribers.on_job_state_changed({ job_id: investigation.job_id, state: state })

      expect(investigation.reload).to have_attributes(state: "failed", failure_reason: reason, escalation_reason: "failed", escalated_at: be_present)
      expect(escalations.count).to eq(1)
    end
  end

  it "fails the investigation of a Job that was closed or stopped as a runaway" do
    Monitors::Subscribers.on_job_runaway_stopped({ job_id: investigation.job_id })

    expect(investigation.reload).to have_attributes(state: "failed", failure_reason: "runaway_stopped")
  end

  it "ignores the other states of the Job" do
    %w[running queued approved].each { |state| Monitors::Subscribers.on_job_state_changed({ job_id: investigation.job_id, state: state }) }

    expect(investigation.reload).to have_attributes(state: "running", escalation_reason: nil)
    expect(escalations).to be_empty
  end

  it "leaves a report alone when its Job later ends" do
    report_for(investigation)

    Monitors::Subscribers.on_job_state_changed({ job_id: investigation.job_id, state: "implemented" })
    Monitors::Subscribers.on_job_closed({ job_id: investigation.job_id })

    expect(investigation.reload).to have_attributes(state: "reported", verdict: "product_regression", failure_reason: nil)
    expect(escalations).to be_empty
  end

  it "ignores the Jobs that are not investigations" do
    other = Factories.job(repository: investigation_repository)

    expect { Monitors::Subscribers.on_job_state_changed({ job_id: other.id, state: "failed" }) }.not_to change(Monitors::Investigation.where(state: "failed"), :count)
  end

  it "is never started again and never reports afterwards" do
    Monitors::Subscribers.on_job_state_changed({ job_id: investigation.job_id, state: "failed" })

    expect(Monitors::Investigations::Starter.new.call(incident, started_by: "operator", actor: investigation_admin).codes).to eq([ :investigation_exists ])
    _, body = report_for(investigation)
    expect(body.dig("error", "code")).to eq("investigation_not_running")
    expect(Job.where(investigation: true).count).to eq(1)
  end

  it "reaches the subscriber when the Job's state changes" do
    job = Syrus::Host::Jobs.find(investigation.job_id)

    perform_enqueued_jobs do
      Syrus::Events.publish("job.state_changed", job_id: job.id, state: "failed")
    end

    expect(investigation.reload.state).to eq("failed")
  end
end
