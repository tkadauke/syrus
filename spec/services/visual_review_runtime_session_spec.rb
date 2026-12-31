require "rails_helper"

RSpec.describe VisualReviewRuntimeSession do
  let_it_be(:job) { Factories.job }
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
  let(:provider) { stub_runtime_provider_class.new }

  before do
    register_stub_runtime_provider!
    allow(provider).to receive(:start_session).and_return(process_id: 123)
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

  # The session is Job-owned, so RuntimeSessions::JobCleanup stops it when the
  # Job turns terminal. A cleanup that ran while the provider was starting
  # used to be overwritten: start! wrote `running` and its stale metadata
  # over the cleanup's record, and the resource it had just started kept
  # running. formal/SyrusModel/RuntimeJobCleanup.lean.
  it "stops the resource and keeps the cleanup's record when the Job turns terminal during startup" do
    lifecycle = described_class.new(run: run, target: target)
    running = false
    allow(provider).to receive(:stop_session) do |id|
      expect(id).to eq(RuntimeSession.find_by!(run: run).id)
      running = false
      true
    end
    allow(provider).to receive(:start_session) do |_path, options|
      session = options.fetch(:runtime_session)
      job.update_columns(state: "closed")
      RuntimeSessions::JobCleanup.new(job.reload, trigger: "closed").call
      expect(session.reload.state).to eq("stopped")
      running = true
      { process_id: 123 }
    end

    expect { lifecycle.start! }.to raise_error(RuntimeSessionProviders::ConfigurationError)
    expect(running).to be(false)

    session = RuntimeSession.find_by!(run: run)
    expect(session.state).not_to eq("running")
    expect(session.metadata["job_cleanup_attempts"]).to be_present
    expect(session.metadata["runtime_operation"]).to include("kind" => "job_cleanup")
  end

  it "marks the session failed when startup fails" do
    failure = IOError.new("terminal unavailable")
    allow(provider).to receive(:start_session).and_raise(failure)
    lifecycle = described_class.new(run: run, target: target)

    expect { lifecycle.start! }.to raise_error(IOError) { |error| expect(error).to equal(failure) }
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
