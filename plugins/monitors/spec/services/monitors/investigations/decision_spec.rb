require "rails_helper"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"
require_relative "../../../support/monitor_tools"
require_relative "../../../support/monitor_investigations"

RSpec.describe Monitors::Investigations::Decision, :monitors do
  let!(:admin) { tool_admin }
  let(:monitor) { investigated_monitor }
  let(:incident) { incident_for(monitor) }
  let(:investigation) { incident.investigation }

  before { enable_monitors_plugin }

  def filed_jobs = Job.where(investigation: [ false, nil ]).where.not(id: investigation.job_id)

  describe "a fix Job" do
    before { report(investigation) }

    it "is filed on the repository linked to the target when accepted" do
      result = nil
      expect { result = described_class.new.accept(investigation, actor: admin) }.to change { filed_jobs.count }.by(1)

      expect(result).to be_ok
      expect(investigation.reload).to have_attributes(decision: "accepted", decided_by_id: admin.id)
      expect(investigation.fix_job).to have_attributes(repository_id: investigation_repository.id, user_id: admin.id)
      expect(investigation.fix_job.issue_body).to include("The endpoint returns 500.", "assertion_failed", "confirmed failure of monitor")
    end

    it "is filed on nothing when rejected" do
      expect { described_class.new.reject(investigation, actor: admin) }.not_to change(Job, :count)

      expect(investigation.reload).to have_attributes(decision: "rejected", fix_job_id: nil, decided_by_id: admin.id)
    end

    it "is refused with a typed reason when the target no longer links a repository, and stays pending" do
      monitor.target.update!(repository: nil)

      result = described_class.new.accept(investigation, actor: admin)

      expect(result.codes).to eq([ :target_repository_unlinked ])
      expect(investigation.reload.decision).to eq("pending")
    end

    it "is decided once" do
      described_class.new.accept(investigation, actor: admin)

      expect(described_class.new.accept(investigation, actor: admin).codes).to eq([ :proposal_already_decided ])
      expect(described_class.new.reject(investigation, actor: admin).codes).to eq([ :proposal_already_decided ])
      expect(filed_jobs.count).to eq(1)
    end
  end

  describe "a monitor change" do
    let(:current_steps) { monitor.current_version.definition["steps"].map(&:deep_dup) }
    let(:stricter_definition) { definition(*current_steps.each { |step| step["assertions"] << { "id" => "extra", "type" => "body_contains", "value" => "ok" } }) }
    let(:loosened_definition) { definition(*current_steps.each { |step| step["assertions"].reject! { |assertion| assertion["id"] == "fast" } }) }

    it "is saved through the rule service when accepted, as the new current version" do
      report(investigation, verdict: "monitor_defect", proposal: { "kind" => "monitor_change", "definition" => stricter_definition })
      prove_dry_run(monitor.target, stricter_definition)

      result = described_class.new.accept(investigation, actor: admin)

      expect(result).to be_ok
      expect(monitor.reload.current_version.number).to eq(2)
      expect(investigation.reload.decision).to eq("accepted")
    end

    it "still holds a change that loosens a check for approval" do
      report(investigation, verdict: "monitor_defect", proposal: { "kind" => "monitor_change", "definition" => loosened_definition })
      prove_dry_run(monitor.target, loosened_definition)

      described_class.new.accept(investigation, actor: admin)

      expect(monitor.reload.current_version.number).to eq(1)
      expect(monitor.versions.find_by!(number: 2)).to be_pending
    end

    it "applies settings of the proposal" do
      report(investigation, verdict: "monitor_defect", proposal: { "kind" => "monitor_change", "settings" => { "interval_minutes" => 15 } })

      described_class.new.accept(investigation, actor: admin)

      expect(monitor.reload.interval_minutes).to eq(15)
    end

    it "leaves the proposal pending when the rule service refuses it, for the missing dry run" do
      report(investigation, verdict: "monitor_defect", proposal: { "kind" => "monitor_change", "definition" => stricter_definition })

      result = described_class.new.accept(investigation, actor: admin)

      expect(result.codes).to eq([ :dry_run_required ])
      expect(investigation.reload.decision).to eq("pending")
      expect(monitor.reload.current_version.number).to eq(1)
    end

    it "changes nothing when rejected" do
      report(investigation, verdict: "monitor_defect", proposal: { "kind" => "monitor_change", "settings" => { "interval_minutes" => 15 } })

      described_class.new.reject(investigation, actor: admin)

      expect(monitor.reload.interval_minutes).not_to eq(15)
    end
  end

  describe "a rollback" do
    let!(:deploy) { Monitors::DeployEvent.create!(target: monitor.target, old_revision: "rev-1", new_revision: "rev-2", source: "detected", occurred_at: 1.hour.ago) }

    before { report(investigation, proposal: { "kind" => "rollback", "deploy_event_id" => deploy.id }) }

    it "records the decision and tells the operator, and rolls nothing back" do
      result = described_class.new.accept(investigation, actor: admin)

      expect(result).to be_ok
      expect(investigation.reload).to have_attributes(decision: "accepted", decided_by_id: admin.id, fix_job_id: nil)
      notification = Notification.where(kind: "monitor_investigation_escalated", user: admin).sole
      expect(notification.body).to include("rev-2", monitor.name)
      expect(Monitors::DeployEvent.count).to eq(1)
    end

    it "tells nobody when rejected" do
      described_class.new.reject(investigation, actor: admin)

      expect(Notification.where(kind: "monitor_investigation_escalated", user: admin)).to be_empty
    end
  end

  it "has nothing to decide before a verdict, after a failure or for an inconclusive verdict" do
    expect(described_class.new.accept(investigation, actor: admin).codes).to eq([ :investigation_not_reported ])

    Monitors::Investigations::Submission.new.call(job_id: investigation.job_id, verdict: "inconclusive")

    expect(described_class.new.accept(investigation.reload, actor: admin).codes).to eq([ :proposal_missing ])
  end
end
