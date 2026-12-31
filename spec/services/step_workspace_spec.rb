require "rails_helper"

RSpec.describe StepWorkspace, :ci_only do
  let_it_be(:repository) { Factories.repository(distributed_workflow_dag_enabled: true) }

  def step_for(**attrs)
    job = Factories.job_with_run(repository: repository, state: "running",
      workflow_attrs: { state: "running" }, step_attrs: attrs)
    job.latest_workflow.first_step
  end

  it "uses the legacy workflow workspace while the distributed gate is off" do
    step = step_for(kind: "grader")

    expect(described_class.for(step)).to be_a(WorkflowWorkspace)
  end

  it "uses immutable source checkouts for immutable Steps when both gates are enabled" do
    Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
    step = step_for(
      kind: "grader",
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT
    )

    expect(described_class.for(step)).to be_a(ImmutableSourceCheckout)
  end

  it "keeps pinned Steps on the legacy mutable workflow workspace" do
    Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
    step = step_for(
      kind: "implement",
      placement_policy: Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE
    )

    expect(described_class.for(step)).to be_a(WorkflowWorkspace)
  end
end
