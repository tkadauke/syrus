require "rails_helper"

RSpec.describe WorkEngine::Simulation::Runner, :reset_plugin_registry do
  around do |example|
    Syrus::PluginRegistry.reset!
    example.run
    Syrus::PluginRegistry.reset!
  end

  it "resolves symbolic alternate providers when the agent-provider registry is empty" do
    job = Factories.job_record(state: "failed")
    expect(User.agent_providers).to be_empty

    described_class.call(job_ids: [ job.id ], max_ticks: 1, auto_retry_failed_jobs: false,
      scenario_events: [ { "name" => "refresh alternate", "do" => { "refresh_provider_usage" => "alternate" } } ])

    expect(ProviderAvailabilityEvidence.where(user: job.user, provider: "claude", status: "available")).to exist
    expect(User.agent_providers).to include("claude")
    expect(AgentProviders.for("claude")).to respond_to(:refresh_stale_usage!)
  end

  it "leaves a recommended closure for the operator without retrying or closing the Job" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed")
    workflow.steps.create!(kind: "implement", position: 1, state: "failed", details: { "failure_code" => "no_changes_produced" })
    result = nil
    expect {
      result = described_class.call(job_ids: [ job.id ], max_ticks: 1, auto_retry_failed_jobs: false,
        scenario_events: [ { "name" => "recover", "do" => { "operator_recover" => job.id } } ])
    }.not_to change { job.workflows.count }

    expect(job.reload).to be_failed
    expect(result.events).to include(a_string_including("operator recovery close_no_change", job.slug))
  end

  it "loads the queue schema it writes into a test database that has none" do
    drop_solid_queue_test_tables!
    job = Factories.job_with_run(state: "running")

    described_class.call(job_ids: [ job.id ], max_ticks: 1, outcomes: { "default" => "pending" })

    expect(SolidQueue::Process.where(kind: "worker")).to exist
  end

  it "records runtime state from the transitioned run without reloading it" do
    ensure_solid_queue_test_tables!
    job = Factories.job_with_run(state: "running")
    run = job.runs.sole
    reloads = []
    transitioned = false
    # A reload between the transition and heartbeat adds a read per simulated Run.
    observer = lambda do |*, payload|
      sql = payload[:sql]
      transitioned = true if sql.match?(/UPDATE [`"]runs[`"] SET .*[`"]state[`"]/i)
      reloads << sql if transitioned && payload[:name] == "Run Load" && sql.match?(/WHERE [`"]runs[`"]\.[`"]id[`"] =/i)
    end

    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      described_class.call(job_ids: [ job.id ], max_ticks: 1, outcomes: { "default" => "pending" })
    end

    expect(transitioned).to be(true)
    expect(run.reload).to have_attributes(state: "running", last_heartbeat_at: be_present)
    expect(run.spawned_processes.running).to exist
    expect(reloads).to be_empty
  end
end
