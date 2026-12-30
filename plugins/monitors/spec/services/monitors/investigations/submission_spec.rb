require "rails_helper"
require_relative "../../../support/monitor_deploys"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"
require_relative "../../../support/monitor_investigations"

RSpec.describe Monitors::Investigations::Submission, :monitors do
  include MonitorDeploys
  let!(:admin) { Factories.user(admin: true) }
  let(:monitor) { investigated_monitor }
  let(:incident) { incident_for(monitor) }
  let(:investigation) { incident.investigation }

  before { enable_monitors_plugin }

  def notifications = Notification.where(kind: "monitor_investigation_escalated", user: admin)

  describe "each verdict" do
    %w[product_regression environment provider_outage monitor_defect].each do |verdict|
      it "records #{verdict} with its evidence and its one proposal, pending the operator" do
        result = report(investigation, verdict: verdict, evidence: [ step_result_ref(incident) ])

        expect(result).to be_ok
        expect(investigation.reload).to have_attributes(
          state: "reported", verdict: verdict, decision: "pending", summary: "Why", evidence: [ step_result_ref(incident) ]
        )
        expect(investigation.proposal).to include("kind" => "fix_job", "title" => "Fix the health endpoint")
        expect(investigation.escalated_at).to be_nil
        expect(notifications).to be_empty
      end
    end

    it "records inconclusive without a proposal and hands it to the operator once" do
      result = described_class.new.call(job_id: investigation.job_id, verdict: "inconclusive", summary: "Cannot tell")

      expect(result).to be_ok
      expect(investigation.reload).to have_attributes(state: "reported", verdict: "inconclusive", decision: nil, proposal: nil, escalation_reason: "inconclusive")
      expect(investigation.escalated_at).to be_present
      expect(notifications.count).to eq(1)
    end

    it "refuses a verdict that is not one of the five" do
      result = report(investigation, verdict: "bug")

      expect(result.codes).to eq([ :verdict_invalid ])
      expect(investigation.reload).to be_started
    end
  end

  describe "the proposal" do
    it "needs exactly one proposed fix for every verdict but inconclusive" do
      result = described_class.new.call(job_id: investigation.job_id, verdict: "environment")

      expect(result.codes).to eq([ :proposal_required ])
    end

    it "accepts a monitor change that validates against the target" do
      change = { "kind" => "monitor_change", "definition" => definition(health_step("id" => "health")) }

      expect(report(investigation, verdict: "monitor_defect", proposal: change)).to be_ok
      expect(investigation.reload.proposal_kind).to eq("monitor_change")
    end

    it "refuses a monitor change whose definition is invalid, with the rule service's typed reasons" do
      change = { "kind" => "monitor_change", "definition" => { "steps" => [] } }

      expect(report(investigation, verdict: "monitor_defect", proposal: change).codes).to eq([ :steps_empty ])
    end

    it "refuses monitor settings the rule service does not know" do
      change = { "kind" => "monitor_change", "settings" => { "enabled" => true } }

      expect(report(investigation, verdict: "monitor_defect", proposal: change).codes).to eq([ :proposal_settings_invalid ])
    end

    it "names a rollback by a deploy of the target and records its revision" do
      deploy = record_deploy(monitor.target, from: "a", to: "b", source: "announced")

      expect(report(investigation, proposal: { "kind" => "rollback", "deploy_event_id" => deploy.id })).to be_ok
      expect(investigation.reload.proposal).to eq("kind" => "rollback", "deploy_event_id" => deploy.id, "revision" => "b")
    end

    it "refuses a rollback of a deploy of another target" do
      other = record_deploy(linked_target, from: "a", to: "b", source: "announced")

      expect(report(investigation, proposal: { "kind" => "rollback", "deploy_event_id" => other.id }).codes).to eq([ :proposal_deploy_unknown ])
    end

    it "refuses an unknown kind, a missing title and a missing description with typed reasons" do
      expect(report(investigation, proposal: { "kind" => "restart" }).codes).to eq([ :proposal_kind_invalid ])
      expect(report(investigation, proposal: { "kind" => "fix_job" }).codes).to eq(%i[proposal_field_missing proposal_field_missing])
      expect(investigation.reload).to be_started
    end
  end

  describe "the evidence" do
    it "refuses a reference to a step result or artifact of another monitor" do
      foreign = incident_for(investigated_monitor(alert_policy: "alert_only"))
      result = report(investigation, evidence: [ step_result_ref(foreign), { "kind" => "artifact", "id" => 0 }, { "kind" => "log", "id" => 1 } ])

      expect(result.codes).to eq(%i[evidence_reference_unknown evidence_reference_unknown evidence_reference_invalid])
    end

    it "accepts a reference to an artifact of the failing run" do
      artifact = Monitors::Artifact.create!(step_result: incident.last_run.step_results.first, kind: "console_log", content: "boom", byte_size: 4)

      expect(report(investigation, evidence: [ { "kind" => "artifact", "id" => artifact.id } ])).to be_ok
    end
  end

  describe "the verdict is reported once" do
    it "refuses a second report and keeps the first" do
      report(investigation, verdict: "environment")

      result = report(investigation, verdict: "monitor_defect")

      expect(result.codes).to eq([ :investigation_not_started ])
      expect(investigation.reload.verdict).to eq("environment")
    end

    it "refuses a report for a Job that is no investigation" do
      expect(described_class.new.call(job_id: 0, verdict: "environment").codes).to eq([ :investigation_unknown ])
    end

    it "refuses to report on an investigation that has failed" do
      investigation.update!(state: "failed", failure_code: "job_failed")

      expect(report(investigation).codes).to eq([ :investigation_not_started ])
    end
  end

  describe "automatic filing" do
    let(:monitor) { investigated_monitor(product_regression_handling: "file_automatically") }

    it "files a product_regression fix Job without the accept step" do
      expect { report(investigation) }.to change { Job.where(investigation: [ false, nil ]).count }.by(1)

      investigation.reload
      expect(investigation).to have_attributes(decision: "filed_automatically", state: "reported")
      expect(investigation.fix_job).to have_attributes(repository_id: investigation_repository.id, issue_title: "Fix the health endpoint")
      expect(investigation.fix_job.issue_body).to include("The endpoint returns 500.")
      expect(investigation.fix_job).not_to be_investigation
    end

    it "does not file other verdicts, and does not file a monitor change" do
      investigation
      expect { report(investigation, verdict: "environment") }.not_to change(Job, :count)
      expect(investigation.reload.decision).to eq("pending")
    end

    it "leaves a proposal that cannot be filed pending for the operator" do
      investigation
      # The host can refuse a direct Job even after the proposal was validated.
      allow(Syrus::Host::DirectJobCreator).to receive(:new).and_wrap_original do |original, **options|
        original.call(**options).tap do |creator|
          allow(creator).to receive(:call).and_return(DirectJobs::Creator::Result.new(error: "no"))
        end
      end

      report(investigation)

      expect(investigation.reload).to have_attributes(state: "reported", decision: "pending", fix_job_id: nil)
    end

    it "files nothing when the policy only offers the fix" do
      monitor.update!(product_regression_handling: "offer_fix")
      investigation

      expect { report(investigation) }.not_to change { Job.where(investigation: [ false, nil ]).count }
      expect(investigation.reload.decision).to eq("pending")
    end
  end
end
