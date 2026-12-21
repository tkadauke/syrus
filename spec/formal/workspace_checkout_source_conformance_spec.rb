require "rails_helper"

RSpec.describe "Workflow workspace checkout-source model conformance" do
  cases = FormalConformance.cases("workspace_checkout_source")

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }

  def ruby_source(input)
    job = Factories.job(repository: repository, issue_number: SecureRandom.random_number(100_000) + 1)
    job.update!(branch_name: "syrus/formal-source", pr_number: 42) if input.fetch("published_required")
    workflow = Workflow.create!(job: job, trigger_kind: input.fetch("requirement") == "fresh" ? "initial" : "pr_comment")
    workflow.set_artifact!(WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT, "syrus/integration") if input.fetch("required_declared")
    workflow.set_artifact!("checkpoint_ref", "refs/syrus/checkpoints/formal") if input.fetch("checkpoint_present")
    workspace = WorkflowWorkspace.new(workflow)

    # Exercise the real predicates and precedence-bearing values. The mirror
    # pins the surrounding setup/checkout methods whose Git effects these
    # values drive; availability is deliberately the fixture abstraction.
    return "prior_workspace" if input.fetch("workspace_present")
    required = workspace.instance_variable_get(:@required_branch).present?
    if required
      return "required_branch" if input.fetch("required_available")
      return "checkpoint" if workspace.send(:checkpoint_ref).present?
      return "unavailable"
    end
    return "checkpoint" if workspace.send(:checkpoint_ref).present?
    if workspace.send(:published_job_branch_required?)
      return "published_branch" if input.fetch("published_available")
      return input.fetch("durable_available") ? "durable_progress" : "unavailable" if input.fetch("prior_mutation")
      return "unavailable"
    end
    return input.fetch("durable_available") ? "durable_progress" : "unavailable" if input.fetch("prior_mutation")

    expect(workspace.send(:clone_checkout_branch)).to eq(repository.default_branch)
    "base"
  end

  it "covers every modeled precedence and unavailable case" do
    expect(cases.size).to eq(10)
  end

  cases.each_with_index do |example, index|
    it "matches case #{index}: #{example.fetch('requirement')}" do
      expect(ruby_source(example)).to eq(example.fetch("source"))
    end
  end
end
