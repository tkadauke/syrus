require "rails_helper"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"
require_relative "../../../support/monitor_tools"
require_relative "../../../support/monitor_investigations"

RSpec.describe Monitors::Investigations::Decision, :monitors do
  include ActiveJob::TestHelper

  let(:handling) { "offer_fix" }
  let(:monitor) { investigable_monitor(policy: "alert_only", handling: handling) }
  let(:incident) { open_investigable_incident(monitor) }
  let!(:investigation) { start_investigation(incident) }
  let(:admin) { investigation_admin }
  let(:rules) { Monitors::RuleService.new(credential_lookup: found_credentials) }
  let(:decision) { described_class.new(rules: rules) }

  before { enable_monitors_plugin }

  def stricter_definition
    steps = monitor.definition["steps"].map(&:deep_dup)
    steps.first["assertions"] << { "id" => "extra", "type" => "body_contains", "value" => "ok" }
    definition(*steps)
  end

  def loosened_definition
    steps = monitor.definition["steps"].map(&:deep_dup)
    steps.first["assertions"].reject! { |assertion| assertion["id"] == "fast" }
    definition(*steps)
  end

  describe "a fix Job" do
    before { report_for(investigation) }

    it "is filed on the repository linked to the target when the operator accepts it" do
      result = nil
      expect { result = decision.accept(investigation, actor: admin) }.to change(Job, :count).by(1)

      job = Syrus::Host::Jobs.find(investigation.reload.filed_job_id)
      expect(result).to be_ok
      expect(job).to have_attributes(repository_id: investigation_repository.id, kind: "direct", issue_title: "Fix the health check", issue_body: "The health endpoint answers 500; restore it.", investigation: false)
      expect(investigation).to have_attributes(proposal_state: "accepted", proposal_decided_by_id: admin.id, proposal_decided_at: be_present)
    end

    it "files nothing when the operator rejects it, and records why" do
      expect { decision.reject(investigation, actor: admin, reason: "Not our bug") }.not_to change(Job, :count)

      expect(investigation.reload).to have_attributes(proposal_state: "rejected", proposal_decision_reason: "Not our bug", filed_job_id: nil)
    end

    it "is decided once" do
      decision.accept(investigation, actor: admin)

      expect(decision.accept(investigation, actor: admin).codes).to eq([ :proposal_already_decided ])
      expect(decision.reject(investigation, actor: admin).codes).to eq([ :proposal_already_decided ])
      expect(Job.where(issue_title: "Fix the health check").count).to eq(1)
    end

    it "stays pending when the target's repository link was removed meanwhile" do
      monitor.target.update!(repository_id: nil)

      result = decision.accept(investigation, actor: admin)

      expect(result.codes).to eq([ :target_repository_missing ])
      expect(investigation.reload.proposal_state).to eq("proposed")
    end
  end

  describe "a monitor change" do
    it "is saved through the rule service when accepted, after a dry run" do
      report_for(investigation, verdict: "monitor_defect", proposal: { "kind" => "monitor_change", "definition" => stricter_definition, "settings" => { "interval_minutes" => 7 }, "reason" => "Tighten it." })
      prove_dry_run(monitor.target, stricter_definition)

      result = decision.accept(investigation, actor: admin)

      expect(result).to be_ok
      expect(monitor.reload).to have_attributes(interval_minutes: 7)
      expect(monitor.current_version.number).to eq(2)
      expect(investigation.reload).to have_attributes(proposal_state: "accepted")
    end

    it "is held for approval when it loosens a check" do
      report_for(investigation, verdict: "monitor_defect", proposal: { "kind" => "monitor_change", "definition" => loosened_definition, "reason" => "Too strict." })
      prove_dry_run(monitor.target, loosened_definition)

      result = decision.accept(investigation, actor: admin)

      expect(result.value).to include(held_for_approval: true, version_number: 2)
      expect(monitor.reload.current_version.number).to eq(1)
      expect(monitor.versions.find_by!(number: 2)).to be_pending
      expect(investigation.reload.proposal_state).to eq("accepted")
    end

    it "is refused with the rule service's reason when it has no dry run, and stays pending" do
      report_for(investigation, verdict: "monitor_defect", proposal: { "kind" => "monitor_change", "definition" => stricter_definition, "reason" => "Tighten it." })

      result = decision.accept(investigation, actor: admin)

      expect(result.codes).to eq([ :dry_run_required ])
      expect(investigation.reload.proposal_state).to eq("proposed")
      expect(monitor.reload.current_version.number).to eq(1)
    end

    it "applies settings alone without a dry run" do
      report_for(investigation, verdict: "environment", proposal: { "kind" => "monitor_change", "settings" => { "interval_minutes" => 9 }, "reason" => "Slower is fine." })

      expect(decision.accept(investigation, actor: admin)).to be_ok
      expect(monitor.reload.interval_minutes).to eq(9)
    end
  end

  describe "a rollback" do
    let!(:deploy) { Monitors::DeployEvent.create!(target: monitor.target, old_revision: "a1", new_revision: "b2", source: "detected", occurred_at: 1.hour.ago) }

    before { report_for(investigation, verdict: "product_regression", proposal: { "kind" => "rollback", "deploy_event_id" => deploy.id, "reason" => "It broke after b2." }) }

    it "records the decision and notifies the operator, without rolling anything back" do
      jobs = Job.count

      result = decision.accept(investigation, actor: admin)

      expect(result).to be_ok
      expect(investigation.reload).to have_attributes(proposal_state: "accepted", filed_job_id: nil)
      expect(Job.count).to eq(jobs)
      notification = Notification.where(kind: "monitor_rollback_accepted").sole
      expect(notification.body).to include("b2", "a1")
    end

    it "does nothing when it is rejected" do
      decision.reject(investigation, actor: admin)

      expect(Notification.where(kind: "monitor_rollback_accepted")).to be_empty
      expect(investigation.reload.proposal_state).to eq("rejected")
    end
  end

  describe "without a proposal" do
    it "has nothing to accept or reject" do
      report_for(investigation, verdict: "inconclusive", proposal: nil)

      expect(decision.accept(investigation, actor: admin).codes).to eq([ :proposal_missing ])
      expect(decision.check(investigation).codes).to eq([ :proposal_missing ])
    end
  end

  describe "automatic filing" do
    let(:handling) { "file_automatically" }

    it "files a product_regression fix Job without the accept step" do
      jobs = Job.count

      report_for(investigation)

      expect(Job.count).to eq(jobs + 1)
      expect(investigation.reload).to have_attributes(proposal_state: "filed_automatically", proposal_decided_by_id: nil, filed_job_id: be_present)
      expect(Syrus::Host::Jobs.find(investigation.filed_job_id)).to have_attributes(repository_id: investigation_repository.id, issue_title: "Fix the health check")
    end

    it "still waits for the operator on every other verdict and kind" do
      jobs = Job.count

      report_for(investigation, verdict: "environment")
      expect(investigation.reload.proposal_state).to eq("proposed")
      expect(Job.count).to eq(jobs)
    end

    it "still waits for the operator on a product_regression that proposes something else" do
      deploy = Monitors::DeployEvent.create!(target: monitor.target, old_revision: "a1", new_revision: "b2", source: "detected", occurred_at: 1.hour.ago)

      report_for(investigation, proposal: { "kind" => "rollback", "deploy_event_id" => deploy.id, "reason" => "r" })

      expect(investigation.reload.proposal_state).to eq("proposed")
      expect(Notification.where(kind: "monitor_rollback_accepted")).to be_empty
    end

    it "keeps the proposal pending when the Job cannot be filed" do
      monitor.target.update!(repository_id: nil)

      report_for(investigation)

      expect(investigation.reload).to have_attributes(state: "reported", proposal_state: "proposed", filed_job_id: nil)
    end
  end

  describe "offering the fix by default" do
    it "files nothing for a product_regression when the monitor only offers fixes" do
      jobs = Job.count

      report_for(investigation)

      expect(Job.count).to eq(jobs)
      expect(investigation.reload.proposal_state).to eq("proposed")
    end
  end
end
