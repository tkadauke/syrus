require "rails_helper"
require "tmpdir"

RSpec.describe PreviewPreparation do
  let(:workspace_path) { @workspace_path.to_s }
  let(:workflow) { instance_double(Workflow) }
  let(:source) do
    PreviewCommandSource::Config.new(
      start_command_for: ->(port:) { "bin/server --port #{port}" },
      setup_commands: [ "bundle install", "npm ci" ],
      seed_command: "bin/seed",
      health_check_path: "/up",
      log_paths: [],
      env: { "RAILS_ENV" => "development" },
      unset_env: []
    )
  end

  def result(exit_status: 0, timed_out: false)
    ProcessRunner::Result.new(
      exit_status: exit_status,
      timed_out: timed_out,
      stopped: false,
      silent_timed_out: false,
      operator_killed: false,
      aliveness_failed: false,
      duration_s: 0.1,
      spawned_process_id: nil
    )
  end

  before do
    @workspace_path = Pathname.new(Dir.mktmpdir("preview-workspace"))
    allow(PreviewCommandSource).to receive(:new).with(workspace_path, project_id: "web").and_return(double(resolve: source))
    allow(workflow).to receive(:artifact).with("prepared_workspace").and_return({
      "commands" => [ "bundle install", "npm ci" ]
    })
  end

  after { FileUtils.rm_rf(@workspace_path) }

  it "runs setup commands when only the workflow artifact claims they were prepared" do
    expect(ProcessRunner).to receive(:new).ordered.with(hash_including(
      command: [ "bash", "-c", "bundle install" ]
    )).and_return(double(run: result))
    expect(ProcessRunner).to receive(:new).ordered.with(hash_including(
      command: [ "bash", "-c", "npm ci" ]
    )).and_return(double(run: result))
    expect(ProcessRunner).to receive(:new).ordered.with(hash_including(
      command: [ "bash", "-c", "bin/seed" ]
    )).and_return(double(run: result))

    preparation = described_class.new(workspace_path, project_id: "web", workflow: workflow).call

    expect(preparation["commands"]).to eq([ "bundle install", "npm ci", "bin/seed" ])
  end

  it "does not repeat setup commands recorded in this workspace" do
    PreparedWorkspaceState.new(workspace_path).record!([ "bundle install", "npm ci" ])
    expect(ProcessRunner).to receive(:new).once.with(hash_including(
      command: [ "bash", "-c", "bin/seed" ],
      kind: "preview",
      workflow: workflow
    )).and_return(double(run: result))

    preparation = described_class.new(workspace_path, project_id: "web", workflow: workflow).call

    expect(preparation["commands"]).to eq([ "bin/seed" ])
  end

  it "still runs preview setup commands that do not overlap workflow prepare" do
    allow(workflow).to receive(:artifact).with("prepared_workspace").and_return({ "commands" => [ "bundle install" ] })
    non_overlapping_source = source.with(setup_commands: [ "bin/setup-preview" ])
    allow(PreviewCommandSource).to receive(:new).with(workspace_path, project_id: "web").and_return(double(resolve: non_overlapping_source))

    expect(ProcessRunner).to receive(:new).ordered.with(hash_including(command: [ "bash", "-c", "bin/setup-preview" ])).and_return(double(run: result))
    expect(ProcessRunner).to receive(:new).ordered.with(hash_including(command: [ "bash", "-c", "bin/seed" ])).and_return(double(run: result))

    described_class.new(workspace_path, project_id: "web", workflow: workflow).call
  end

  it "returns structured failure evidence for a timed-out seed" do
    PreparedWorkspaceState.new(workspace_path).record!([ "bundle install", "npm ci" ])
    allow(ProcessRunner).to receive(:new).and_return(double(run: result(exit_status: nil, timed_out: true)))

    expect {
      described_class.new(workspace_path, project_id: "web", workflow: workflow).call
    }.to raise_error(described_class::Error) { |error|
      expect(error.details).to include(
        "reason" => "preview_seed_failed",
        "phase" => "seed",
        "timed_out" => true,
        "output_tail" => ""
      )
    }
  end

  # Regression: a seed that exited 1 read only "preview seed failed: <command>",
  # the same words as one the worker killed, so nobody could tell a broken
  # migration from a dead worker.
  it "says how the command ended and keeps its exit status and output tail" do
    PreparedWorkspaceState.new(workspace_path).record!([ "bundle install", "npm ci" ])
    runner = double("ProcessRunner")
    allow(ProcessRunner).to receive(:new) do |options|
      options.fetch(:on_output_chunk).call("SQLite3::SQLException: table \"users\" already exists\n")
      runner
    end
    allow(runner).to receive(:run).and_return(result(exit_status: 1))

    expect {
      described_class.new(workspace_path, project_id: "web", workflow: workflow).call
    }.to raise_error(described_class::Error, "preview seed failed (exit 1): bin/seed") { |error|
      expect(error.details).to include(
        "phase" => "seed",
        "command" => "bin/seed",
        "exit_status" => 1,
        "timed_out" => false,
        "output_tail" => include("table \"users\" already exists")
      )
    }
  end

  it "redacts database credentials from preparation logs and failure evidence" do
    messages = []
    runner = double("ProcessRunner")
    allow(ProcessRunner).to receive(:new) do |options|
      options.fetch(:on_output_chunk).call("connection refused: postgresql://preview:secret-value@postgres/app")
      runner
    end
    allow(runner).to receive(:run).and_return(result(exit_status: 1))

    expect {
      described_class.new(workspace_path, project_id: "web", workflow: workflow, log: ->(message, **) { messages << message }).call
    }.to raise_error(described_class::Error) { |error|
      expect(error.details.fetch("output_tail")).to include("postgresql://preview:[REDACTED]@postgres/app")
      expect(error.details.fetch("output_tail")).not_to include("secret-value")
    }
    expect(messages.join).not_to include("secret-value")
  end

  it "runs provider cleanup when database creation or migration fails" do
    postgres_source = PreviewCommandSource::Config.new(
      start_command_for: ->(port:) { "bin/server --port #{port}" },
      setup_commands: [],
      seed_command: "bin/rails db:create db:migrate db:seed",
      health_check_path: "/up",
      log_paths: [],
      env: {},
      unset_env: [],
      env_for: ->(key:) { { "DATABASE_URL" => "postgresql://preview:secret@postgres/syrus_preview_#{key}" } },
      cleanup_command: "bin/rails db:drop"
    )
    allow(PreviewCommandSource).to receive(:new).with(workspace_path, project_id: "web").and_return(double(resolve: postgres_source))
    failed = double(run: result(exit_status: 1))
    cleaned = double(run: result)
    expect(ProcessRunner).to receive(:new).with(hash_including(command: [ "bash", "-c", postgres_source.seed_command ])).and_return(failed)
    expect(ProcessRunner).to receive(:new).with(hash_including(
      command: [ "bash", "-c", postgres_source.cleanup_command ],
      env: hash_including("DATABASE_URL" => "postgresql://preview:secret@postgres/syrus_preview_review-1")
    )).and_return(cleaned)

    expect {
      described_class.new(workspace_path, project_id: "web", workflow: workflow, preview_key: "review-1").call
    }.to raise_error(described_class::Error, /preview seed failed/)
  end
end
