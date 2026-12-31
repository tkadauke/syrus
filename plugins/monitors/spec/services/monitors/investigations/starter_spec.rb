require "rails_helper"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"
require_relative "../../../support/monitor_investigations"

RSpec.describe Monitors::Investigations::Starter, :monitors do
  include ActiveJob::TestHelper

  let_it_be(:admin) { Factories.user(admin: true) }

  before { enable_monitors_plugin }

  def investigations = Monitors::Investigation.where(incident_id: Monitors::Incident.select(:id))

  describe "the alert policy" do
    it "starts one investigation-only Job, recorded as the incident's investigation, when the policy says investigate" do
      monitor = investigated_monitor
      incident = incident_for(monitor)

      investigation = incident.investigation

      expect(investigation).to have_attributes(state: "started", started_by: "alert_policy", incident_id: incident.id)
      expect(investigation.job).to have_attributes(investigation: true, kind: "direct", repository_id: investigation_repository.id)
      prompt = investigation.job.issue_body
      expect(prompt).to include("submit_monitor_investigation", "Each failed run is evidence")
      overview = JSON.parse(prompt[/\{.*\}/m])
      expect(overview).to include("failure_id" => incident.id)
      expect(overview).not_to have_key("incident")
    end

    it "starts nothing when the policy only alerts" do
      incident = incident_for(investigated_monitor(alert_policy: "alert_only"))

      expect(incident.investigation).to be_nil
      expect(Job.where(investigation: true).count).to eq(0)
    end

    it "does not start a second investigation when further confirmed failures extend the incident" do
      monitor = investigated_monitor
      incident = incident_for(monitor)
      confirm_failure(monitor)

      expect(incident.reload.failure_count).to eq(2)
      expect(investigations.count).to eq(1)
      expect(Job.where(investigation: true).count).to eq(1)
    end

    it "starts a new investigation for a new incident of the same monitor, once the first has closed" do
      monitor = investigated_monitor
      first = incident_for(monitor)
      2.times { finish_run(monitor, "passed") }
      second = incident_for(monitor)

      expect(first.reload).to be_closed
      expect(second.investigation).to be_present
      expect(second.investigation.id).not_to eq(first.investigation.id)
    end
  end

  describe "a start by hand" do
    let(:monitor) { investigated_monitor(alert_policy: "alert_only") }
    let(:incident) { incident_for(monitor) }

    it "starts the one investigation, recorded as started by an operator" do
      result = described_class.new.start(incident, started_by: "operator")

      expect(result).to be_ok
      expect(result.value).to have_attributes(started_by: "operator", state: "started")
      expect(result.value.job).to be_investigation
    end

    it "is refused once the incident has an investigation, whoever started it" do
      described_class.new.start(incident, started_by: "operator")

      result = described_class.new.start(incident, started_by: "operator")

      expect(result.codes).to eq([ :investigation_already_started ])
      expect(investigations.count).to eq(1)
      expect(Job.where(investigation: true).count).to eq(1)
    end

    it "is refused for an incident that is not open" do
      incident.update!(state: "closed", closed_at: Time.current)

      expect(described_class.new.start(incident, started_by: "operator").codes).to eq([ :incident_not_open ])
    end

    it "is refused with a typed reason when the target links no repository, and starts nothing" do
      unlinked = incident_for(investigated_monitor(target: linked_target(repository: nil), alert_policy: "alert_only"))

      result = described_class.new.start(unlinked, started_by: "operator")

      expect(result.codes).to eq([ :target_repository_unlinked ])
      expect(unlinked.reload.investigation).to be_nil
    end

    it "refuses with a typed reason when the Job cannot be created, and records nothing" do
      allow(Syrus::Host::InvestigationJobCreator).to receive(:call).and_return(InvestigationJobs::Creator::Result.new(job: nil, error: "no"))

      result = described_class.new.start(incident, started_by: "operator")

      expect(result.codes).to eq([ :investigation_job_not_created ])
      expect(incident.reload.investigation).to be_nil
    end
  end

  describe "an investigation that cannot start under the policy" do
    it "is recorded as failed and handed to the operator once, never retried, when the target links no repository" do
      incident = incident_for(investigated_monitor(target: linked_target(repository: nil)))

      investigation = incident.investigation

      expect(investigation).to have_attributes(state: "failed", failure_code: "repository_unlinked", escalation_reason: "failed")
      expect(investigation.escalated_at).to be_present
      expect(Notification.where(kind: "monitor_investigation_escalated", user: admin).count).to eq(1)
      expect(described_class.new.start(incident, started_by: "alert_policy").codes).to eq([ :investigation_already_started ])
      expect(Monitors::Investigation.where(incident_id: incident.id).count).to eq(1)
    end

    it "is recorded as failed and escalated when the Job cannot be created" do
      allow(Syrus::Host::InvestigationJobCreator).to receive(:call).and_return(InvestigationJobs::Creator::Result.new(job: nil, error: "no"))

      incident = incident_for(investigated_monitor)

      expect(incident.investigation).to have_attributes(state: "failed", failure_code: "job_not_created", escalation_reason: "failed")
      expect(Job.where(investigation: true).count).to eq(0)
    end
  end

  it "never creates a Job, Workflow, Step or Run for a monitor run itself, only for the investigation" do
    monitor = investigated_monitor(alert_policy: "alert_only")
    before = [ Job.count, Workflow.count, Step.count, Run.count ]

    incident_for(monitor)

    expect([ Job.count, Workflow.count, Step.count, Run.count ]).to eq(before)
  end
end
