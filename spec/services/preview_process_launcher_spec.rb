require "rails_helper"

RSpec.describe PreviewProcessLauncher do
  def with_launcher
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".syrus.yml"), "preview:\n  start: bin/server\n  health_check: /up\n")
      yield described_class.new(dir)
    end
  end

  def finished_preview
    process = SpawnedProcess.create!(kind: "preview", command: "bin/server", hostname: "worker",
      pid: 99_999, started_at: 1.minute.ago, finished_at: Time.current, outcome: "failed", exit_status: 1)
    allow_any_instance_of(ProcessRunner).to receive(:start).and_return(ProcessRunner::BackgroundHandle.find(process.id))
    allow(TcpPortAvailability).to receive(:available?).and_call_original
    allow(TcpPortAvailability).to receive(:available?).with(3001).and_return(true)
  end

  # Production: a preview health check timed out while the app had written
  # nothing to its startup log yet. File.binread on an empty file returns nil,
  # so building the timeout message raised NoMethodError (encode on nil) and
  # the real "health check timed out" diagnostic was lost.
  describe "startup output tail" do
    it "reads an empty startup log as no output instead of raising" do
      finished_preview
      stub_const("PreviewProcessLauncher::HEALTH_CHECK_TIMEOUT_SECONDS", -1)
      with_launcher do |launcher|
        expect { launcher.launch!(key: "silent", port: 3001, prepared: true) }.to raise_error(described_class::LaunchError) { |error|
          expect(error.cause).to be_a(described_class::HealthCheckTimeout)
          expect(error.message).not_to include("recent startup output:")
        }
      end
    end
  end

  describe "#prepare!" do
    # Regression: the launcher re-raised a failed preparation as a bare
    # LaunchError, dropping the command, exit status and output tail, so a
    # visual review whose seed failed could say only "preview seed failed".
    it "keeps the failed command's evidence on the LaunchError" do
      details = {
        "reason" => "preview_seed_failed",
        "phase" => "seed",
        "command" => "bin/rails db:prepare db:seed",
        "exit_status" => 1,
        "timed_out" => false,
        "output_tail" => "table \"users\" already exists"
      }
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, ".syrus.yml"), "preview:\n  start: bin/server\n  seed: bin/rails db:prepare db:seed\n")
        FileUtils.mkdir_p(File.join(dir, "bin"))
        script = File.join(dir, "bin/rails")
        File.write(script, %Q(#!/bin/sh\necho 'table "users" already exists' >&2\nexit 1\n))
        File.chmod(0o755, script)

        expect { described_class.new(dir).prepare! }.to raise_error(described_class::LaunchError) { |error|
          expect(error.details).to include(details)
          expect(error.message).to eq(error.cause.message)
        }
      end
    end

    it "attributes preparation processes to the supplied Run" do
      run = Factories.job_with_run.runs.sole
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, ".syrus.yml"), "preview:\n  start: bin/server\n  seed: echo prepared\n")

        described_class.new(dir, run: run).prepare!

        expect(SpawnedProcess.where(run: run, kind: "preview").pluck(:command)).to include("echo prepared")
      end
    end
  end

  it "defaults LaunchError details to empty for launch failures that are not commands" do
    expect(described_class::LaunchError.new("no preview command configured").details).to eq({})
  end

  it "reuses a registered preview without preparing or spawning another process" do
    Mcp::Tools::AgentPreviewRegistry.register(key: "existing", pid: 123, port: 3001)
    Dir.mktmpdir do |workspace|
      File.write(File.join(workspace, ".syrus.yml"), "preview:\n  start: exit 1\n  seed: touch prepared\n")
      launcher = described_class.new(workspace)
      result = nil

      expect {
        result = launcher.launch!(key: "existing", port: 3002)
      }.not_to change { SpawnedProcess.where(kind: "preview").count }

      expect(File).not_to exist(File.join(workspace, "prepared"))
      expect(result.to_h).to include(pid: 123, port: 3001, url: "http://localhost:3001", reused: true)
    end
  ensure
    Mcp::Tools::AgentPreviewRegistry.reset!
  end

  it "rejects an occupied port before spawning a child that could be mistaken for the existing app" do
    server = TCPServer.new("127.0.0.1", 0)
    with_launcher do |launcher|
      expect {
        expect { launcher.launch!(key: "occupied", port: server.local_address.ip_port, prepared: true) }
          .to raise_error(described_class::LaunchError)
      }.not_to change(SpawnedProcess, :count)
      expect(Mcp::Tools::AgentPreviewRegistry.get("occupied")).to be_nil
    end
  ensure
    server&.close
  end

  it "rejects readiness from another process when the launched child has exited" do
    finished_preview
    stub_request(:get, "http://127.0.0.1:3001/up").to_return(status: 200)

    with_launcher do |launcher|
      expect { launcher.launch!(key: "exited", port: 3001, prepared: true) }.to raise_error(described_class::LaunchError) { |error|
        expect(error.cause).to be_a(described_class::LaunchError)
      }
      expect(Mcp::Tools::AgentPreviewRegistry.get("exited")).to be_nil
      expect(WebMock).not_to have_requested(:get, "http://127.0.0.1:3001/up")
    end
  end
end
