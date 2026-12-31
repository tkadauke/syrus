require "rails_helper"
require "tmpdir"

RSpec.describe PreviewPreparation do
  let(:workspace_path) { @workspace_path.to_s }
  let(:workflow) { Factories.job_with_run.workflows.sole }
  let(:setup) { %w[bin/deps bin/assets] }
  let(:seed) { "bin/seed" }

  def configure_preview(commands: setup)
    config = { "preview" => { "start" => "bin/server", "setup" => commands, "seed" => seed } }
    @workspace_path.join(".syrus.yml").write(config.to_yaml)
  end

  def script(command, body)
    file = @workspace_path.join(command)
    file.write("#!/bin/sh\n#{body}\n")
    file.chmod(0o755)
  end

  def executed
    @workspace_path.join("executed").read.lines(chomp: true)
  end

  before do
    @workspace_path = Pathname.new(Dir.mktmpdir("preview-workspace"))
    @workspace_path.join("bin").mkpath
    configure_preview
    workflow.set_artifact!("prepared_workspace", { "commands" => setup })
    (setup + [ seed, "bin/setup-preview" ]).each { |command| script(command, "echo #{command} >> executed") }
  end

  after { FileUtils.rm_rf(@workspace_path) }

  it "runs setup commands when only the workflow artifact claims they were prepared" do
    preparation = described_class.new(workspace_path, project_id: "web", workflow: workflow).call

    expect(executed).to eq(setup + [ seed ])
    expect(preparation["commands"]).to eq(executed)
  end

  it "does not repeat setup commands recorded in this workspace" do
    PreparedWorkspaceState.new(workspace_path).record!(setup)

    preparation = described_class.new(workspace_path, project_id: "web", workflow: workflow).call

    expect(executed).to eq([ seed ])
    expect(preparation["commands"]).to eq(executed)
    expect(SpawnedProcess.where(workflow: workflow, kind: "preview").pluck(:command)).to include(seed)
  end

  it "still runs preview setup commands that do not overlap workflow prepare" do
    PreparedWorkspaceState.new(workspace_path).record!(setup)
    configure_preview(commands: [ "bin/setup-preview" ])

    described_class.new(workspace_path, project_id: "web", workflow: workflow).call

    expect(executed).to eq([ "bin/setup-preview", seed ])
  end

  it "returns structured failure evidence for a timed-out seed" do
    PreparedWorkspaceState.new(workspace_path).record!(setup)
    stub_const("PreviewPreparation::TIMEOUT_SECONDS", 1)
    script(seed, "exec sleep 120")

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
    PreparedWorkspaceState.new(workspace_path).record!(setup)
    script(seed, %q(echo 'SQLite3::SQLException: table "users" already exists' >&2; exit 1))

    expect {
      described_class.new(workspace_path, project_id: "web", workflow: workflow).call
    }.to raise_error(described_class::Error) { |error|
      expect(error.message).to include("exit 1", seed)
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
    script(seed, "echo connection refused: postgresql://preview:secret-value@postgres/app >&2; exit 1")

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
    source = PreviewCommandSource.new(workspace_path, project_id: "web")
    allow(source).to receive(:resolve).and_return(postgres_source)
    allow(PreviewCommandSource).to receive(:new).and_call_original
    allow(PreviewCommandSource).to receive(:new).with(workspace_path, project_id: "web").and_return(source)
    script("bin/rails", <<~SH)
      echo "$* $DATABASE_URL" >> executed
      test "$1" = db:drop
    SH

    expect {
      described_class.new(workspace_path, project_id: "web", workflow: workflow, preview_key: "review-1").call
    }.to raise_error(described_class::Error) { |error| expect(error.details["reason"]).to eq("preview_seed_failed") }
    database = "postgresql://preview:secret@postgres/syrus_preview_review-1"
    expect(executed).to eq([ "db:create db:migrate db:seed #{database}", "db:drop #{database}" ])
  end
end
