require "rails_helper"

RSpec.describe VisualReviewRuntimeSession do
  let(:job) { Factories.job }
  let(:run) { job.runs.last }
  let(:target) do
    App::VisualReviewRuntimeTargets::Target.new(
      name: "CLI dashboard",
      provider: "stub",
      workspace_path: "/tmp/workspace",
      launch: { "command" => "bin/dashboard" },
      build: { "command" => "bin/build" },
      dimensions: { "columns" => 100, "rows" => 32 },
      review_notes: "Open the jobs screen",
      when_files_changed: [ "cli/**" ],
      captures: [ "jobs loaded" ],
      legacy_browser: false,
      environment: nil
    )
  end
  let(:provider) do
    instance_double(
      stub_runtime_provider_class,
      start_session: { process_id: 123 },
      build_or_reload: { reloaded: true },
      launch: { launched: true },
      stop_session: true
    )
  end

  before do
    register_stub_runtime_provider!
    allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
  end

  after { Syrus::PluginRegistry.reset! }

  it "owns the provider lifecycle from the visual-review Run workspace" do
    lifecycle = described_class.new(run: run, target: target)

    expect(provider).to receive(:start_session).with(
      "/tmp/workspace",
      hash_including(run: run, workflow: run.workflow, runtime_session: an_instance_of(RuntimeSession), columns: 100, rows: 32)
    ).ordered.and_return(process_id: 123)
    expect(provider).to receive(:build_or_reload).with(kind_of(Integer), target.build).ordered
    expect(provider).to receive(:launch).with(kind_of(Integer), target.launch).ordered

    session = lifecycle.start!

    expect(session).to have_attributes(
      run: run,
      workflow: run.workflow,
      job: job,
      provider_key: "stub",
      workspace_ref: "/tmp/workspace",
      state: "running"
    )
    expect(session.metadata).to include("process_id" => 123, "visual_review_target" => include("captures" => [ "jobs loaded" ]))

    lease = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input")
    expect(provider).to receive(:stop_session).with(session.id)
    lifecycle.stop!
    expect(session.reload.state).to eq("stopped")
    expect(lease.reload).to have_attributes(state: "cancelled", cancel_reason: "runtime session stopped")
  end

  it "keeps control leases active when provider teardown fails" do
    lifecycle = described_class.new(run: run, target: target)
    session = lifecycle.start!
    lease = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input")
    allow(provider).to receive(:stop_session).with(session.id).and_raise("terminal unavailable")

    lifecycle.stop!

    expect(session.reload).to have_attributes(state: "failed", last_error: include("terminal unavailable"))
    expect(lease.reload.state).to eq("active")
  end

  it "marks the session failed when startup fails" do
    allow(provider).to receive(:start_session).and_raise("terminal unavailable")
    lifecycle = described_class.new(run: run, target: target)

    expect { lifecycle.start! }.to raise_error("terminal unavailable")
    expect(lifecycle.runtime_session.reload).to have_attributes(state: "failed", last_error: include("terminal unavailable"))
  end

  # Regression: the browser provider reports `error: true` with the reason in
  # MCP-style content, and every launch failure read "runtime launch failed: true".
  it "names the provider's reason when a launch reports an error in its content" do
    allow(provider).to receive(:launch).and_return(
      error: true, content: [ { type: "text", text: "navigation to http://127.0.0.1:3000/ timed out" } ]
    )
    lifecycle = described_class.new(run: run, target: target)

    expect { lifecycle.start! }.to raise_error("runtime launch failed: navigation to http://127.0.0.1:3000/ timed out")
  end

  it "still explains a bare error flag" do
    allow(provider).to receive(:launch).and_return(error: true)
    lifecycle = described_class.new(run: run, target: target)

    expect { lifecycle.start! }.to raise_error("runtime launch failed: the provider reported an error without details")
  end

  it "rejects a cli_tui provider missing visual-review capabilities before creating a session" do
    allow(stub_runtime_provider_class).to receive(:provider_key).and_return("cli_tui")
    allow(stub_runtime_provider_class).to receive(:capabilities).and_return(
      input: %w[keyboard stdin], inspect: [], artifacts: []
    )
    lifecycle = described_class.new(run: run, target: target.with(provider: "cli_tui"))

    expect { lifecycle.start! }
      .to raise_error(RuntimeSessionProviders::ConfigurationError, /inspect:screen.*artifacts:screenshots.*semantic screen inspection/)
    expect(lifecycle.runtime_session).to be_nil
  end
end
