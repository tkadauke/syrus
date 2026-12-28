require "rails_helper"

RSpec.describe "Legal Job and Workflow pairs" do
  triggers = { "ordinary" => "initial", "nonApprovalBlocking" => "rebase", "landingKind" => "auto_merge", "infrastructure" => "promotion" }
  FormalConformance.cases("legal_job_workflow_pairs").each do |row|
    it "starts #{row.fetch('kind')} from #{row.fetch('state')} and checks runtime drift" do
      job = Factories.job_record(state: row.fetch("state"))
      workflow = Workflow.create!(job:, trigger_kind: triggers.fetch(row.fetch("kind")), state: "running", agent_provider: job.agent_provider)
      unit = attach_work_unit(workflow)
      Workflows::JobLifecyclePropagation.start!(workflow)
      expect(job.reload.state).to eq(row.fetch("after_start"))

      reconciler = WorkEngine::Reconciler.new(source: "spec", job_id: job.id)
      allow(reconciler).to receive(:jobs).and_return([ job ])
      allow(reconciler).to receive(:work_units).and_return([ unit ])
      expect(reconciler.send(:active_runtime_workflows_for_job, job)).to eq([ workflow ])
      expect(reconciler.send(:classify_job_workflow_drift).any?).to eq(row.fetch("drift"))
    end
  end
end
