require "rails_helper"

# A Step parked on an operator question is neither active nor terminal. When
# it is the Workflow's last non-terminal Step, the reconciler must not report
# the Workflow as running without descendants: the work is waiting on a
# person, not orphaned.
RSpec.describe WorkEngine::Reconciler do
  let(:job) do
    started_at = (described_class::ORPHAN_RUN_GRACE_PERIOD * 2).ago
    Factories.job_with_run(agent_provider: "claude",
      workflow_attrs: { state: "running", started_at: },
      step_attrs: { state: "awaiting_answer", started_at: },
      run_attrs: { state: "awaiting_answer", started_at: })
  end

  it "does not flag a running workflow whose last step awaits an operator answer" do
    workflow = job.latest_workflow
    run = workflow.runs.sole
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)
    AgentQuestion.create!(
      run: run, questions: [ { "question" => "Path?", "options" => nil, "multiple" => false } ],
      asked_at: Time.current
    )

    result = described_class.call(source: "spec", workflow_id: workflow.id)

    expect(result.issues.map(&:kind)).not_to include("running_workflow_without_active_descendants")
  end
end
