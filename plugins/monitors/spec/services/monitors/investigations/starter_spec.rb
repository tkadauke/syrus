require "rails_helper"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"
require_relative "../../../support/monitor_tools"
require_relative "../../../support/monitor_investigations"

RSpec.describe Monitors::Investigations::Starter, :monitors do
  include ActiveJob::TestHelper

  let!(:admin) { investigation_admin }

  before { enable_monitors_plugin }

  def start_jobs = enqueued_jobs.select { |job| job["job_class"] == "Monitors::StartInvestigationJob" }

  describe "when an incident opens" do
    it "starts one investigation-only Job when the alert policy says investigate" do
      monitor = investigable_monitor
      incident = open_investigable_incident(monitor)

      expect(start_jobs.size).to eq(1)
      expect { perform_enqueued_jobs(only: Monitors::StartInvestigationJob) }.to change(Job, :count).by(1)

      investigation = incident.reload.investigation
      job = Syrus::Host::Jobs.find(investigation.job_id)
      expect(investigation).to have_attributes(state: "running", started_by: "policy", incident_id: incident.id)
      expect(job).to have_attributes(kind: "direct", investigation: true, repository_id: investigation_repository.id)
      expect(job.workflows.last.trigger_kind).to eq("investigation")
    end

    it "does not start one when the alert policy only alerts, but lets the operator start one" do
      monitor = investigable_monitor(policy: "alert_only")
      incident = open_investigable_incident(monitor)

      expect(start_jobs).to be_empty
      expect(incident.reload.investigation).to be_nil
      expect(Monitors::Investigations::View.can_start?(incident)).to be(true)

      investigation = start_investigation(incident)

      expect(investigation).to have_attributes(state: "running", started_by: "operator", started_by_user_id: admin.id)
    end

    it "creates no Job, Workflow, Step or Run for the monitor runs themselves, only for the investigation" do
      monitor = investigable_monitor(policy: "alert_only")
      before_counts = [ Job.count, Workflow.count ]

      incident = open_investigable_incident(monitor)

      expect([ Job.count, Workflow.count ]).to eq(before_counts)
      start_investigation(incident)
      expect(Job.count).to eq(before_counts.first + 1)
    end
  end

  describe "one investigation per incident" do
    it "refuses a second start from the operator after the policy started one" do
      incident = open_investigable_incident(investigable_monitor)
      perform_enqueued_jobs(only: Monitors::StartInvestigationJob)
      first = incident.reload.investigation

      result = described_class.new.call(incident, started_by: "operator", actor: admin)

      expect(result.codes).to eq([ :investigation_exists ])
      expect(result.refusals.first.fields).to eq(investigation_id: first.id)
      expect(Monitors::Investigation.where(incident_id: incident.id).count).to eq(1)
    end

    it "never starts a failed investigation again" do
      incident = open_investigable_incident(investigable_monitor(policy: "alert_only"))
      investigation = start_investigation(incident)
      investigation.record_failure!("job_failed")

      expect(described_class.new.call(incident, started_by: "operator", actor: admin).codes).to eq([ :investigation_exists ])
      expect(described_class.new.check(incident).codes).to eq([ :investigation_exists ])
    end

    it "lets the database refuse a second record for one incident" do
      incident = open_investigable_incident(investigable_monitor(policy: "alert_only"))
      start_investigation(incident)

      expect { Monitors::Investigation.create!(incident: incident, started_by: "operator") }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it "does the same when the policy job runs twice" do
      incident = open_investigable_incident(investigable_monitor)

      expect { 2.times { Monitors::StartInvestigationJob.perform_now(incident.id) } }.to change(Job, :count).by(1)
    end
  end

  describe "refusals" do
    it "refuses a closed incident and an unlinked target, creating nothing" do
      incident = open_investigable_incident(investigable_monitor(policy: "alert_only"))
      unlinked = open_investigable_incident(investigable_monitor(policy: "alert_only", linked: false))
      incident.update!(state: "closed", closed_at: Time.current)

      expect(described_class.new.call(incident, started_by: "operator").codes).to eq([ :incident_not_open ])
      expect(described_class.new.call(unlinked, started_by: "operator").codes).to eq([ :target_repository_missing ])
      expect(Monitors::Investigation.count).to eq(0)
      expect(Job.count).to eq(0)
    end

    it "records a failed, escalated investigation when its Job cannot be created" do
      incident = open_investigable_incident(investigable_monitor(policy: "alert_only"))
      broken = Class.new { def self.call(**) = InvestigationJobs::Creator::Result.new(job: nil, error: "broken") }

      investigation = described_class.new(agent_jobs: broken).call(incident, started_by: "operator", actor: admin).value

      expect(investigation).to have_attributes(state: "failed", failure_reason: "job_not_created", escalation_reason: "failed", job_id: nil)
      expect(Notification.where(kind: "monitor_investigation_escalated").count).to eq(1)
      expect(described_class.new.check(incident).codes).to eq([ :investigation_exists ])
    end
  end
end
