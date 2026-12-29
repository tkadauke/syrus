require "rails_helper"

RSpec.describe WorkEngine::Simulation::Runner, :reset_plugin_registry do
  around do |example|
    Syrus::PluginRegistry.reset!
    example.run
    Syrus::PluginRegistry.reset!
  end

  it "resolves symbolic alternate providers when the agent-provider registry is empty" do
    runner = described_class.new(job_ids: [], scenario: "empty provider registry")

    expect(User.agent_providers).to be_empty

    provider = runner.send(:resolve_simulated_provider, "alternate")

    expect(provider).to eq("claude")
    expect(User.agent_providers).to include("claude")
    expect(AgentProviders.for(provider)).to respond_to(:refresh_stale_usage!)
  end

  it "leaves a recommended closure for the operator without retrying or closing the Job" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed")
    workflow.steps.create!(kind: "implement", position: 1, state: "failed", details: { "failure_code" => "no_changes_produced" })
    runner = described_class.new(job_ids: [ job.id ])

    expect { runner.send(:operator_recover!, job.id) }.not_to change { job.workflows.count }
    expect(job.reload).to be_failed
    expect(runner.send(:events).last).to include("operator recovery close_no_change")
  end

  it "records runtime state from the transitioned run without reloading it" do
    runner = described_class.new(job_ids: [], scenario: "run transition")
    workflow = double("workflow", may_start?: false)
    step = double("step", may_start?: false)
    run = double("run", workflow: workflow, step: step, may_start?: true)
    outcome = { "status" => "success" }

    expect(run).to receive(:start!).ordered.and_return(true)
    expect(run).to receive(:save!).ordered
    expect(run).not_to receive(:reload)
    expect(runner).to receive(:record_simulated_runtime!).with(run, outcome).ordered

    runner.send(:start_run!, run, outcome)
  end
end
