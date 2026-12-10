require "rails_helper"

RSpec.describe PreviewProcessLauncher do
  # Production: a preview health check timed out while the app had written
  # nothing to its startup log yet. File.binread on an empty file returns nil,
  # so building the timeout message raised NoMethodError (encode on nil) and
  # the real "health check timed out" diagnostic was lost.
  describe "startup output tail" do
    it "reads an empty startup log as no output instead of raising" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "startup.log")
        File.write(path, "")

        expect(described_class.new(dir).send(:tail_startup_output, path)).to be_blank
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
      preparation = instance_double(PreviewPreparation)
      allow(PreviewPreparation).to receive(:new).and_return(preparation)
      allow(preparation).to receive(:call).and_raise(
        PreviewPreparation::Error.new("preview seed failed (exit 1): bin/rails db:prepare db:seed", details: details)
      )

      expect { described_class.new("/tmp/workspace").prepare! }
        .to raise_error(described_class::LaunchError, "preview seed failed (exit 1): bin/rails db:prepare db:seed") { |error|
          expect(error.details).to eq(details)
        }
    end

    it "passes the Run it was given to the preparation, so its processes are attributed to it" do
      run = instance_double(Run, workflow: nil)
      preparation = instance_double(PreviewPreparation, call: {})
      allow(PreviewPreparation).to receive(:new).and_return(preparation)

      described_class.new("/tmp/workspace", run: run).prepare!

      expect(PreviewPreparation).to have_received(:new).with("/tmp/workspace", hash_including(run: run))
    end
  end

  it "defaults LaunchError details to empty for launch failures that are not commands" do
    expect(described_class::LaunchError.new("no preview command configured").details).to eq({})
  end

  it "reuses a registered preview without preparing or spawning another process" do
    Mcp::Tools::AgentPreviewRegistry.register(key: "existing", pid: 123, port: 3001)
    launcher = described_class.new("/tmp/workspace")
    expect(launcher).not_to receive(:prepare!)
    expect(launcher).not_to receive(:spawn_app)

    result = launcher.launch!(key: "existing", port: 3002)

    expect(result.to_h).to include(pid: 123, port: 3001, url: "http://localhost:3001", reused: true)
  ensure
    Mcp::Tools::AgentPreviewRegistry.reset!
  end

  it "rejects an occupied port before spawning a child that could be mistaken for the existing app" do
    server = TCPServer.new("127.0.0.1", 0)
    launcher = described_class.new("/tmp/workspace")
    allow(launcher).to receive(:source).and_return(double)
    expect(launcher).not_to receive(:spawn_app)

    expect { launcher.launch!(key: "occupied", port: server.local_address.ip_port, prepared: true) }
      .to raise_error(described_class::LaunchError, /already in use/)
  ensure
    server&.close
  end

  it "rejects readiness from another process when the launched child has exited" do
    launcher = described_class.new("/tmp/workspace")
    handle = instance_double(ProcessRunner::BackgroundHandle, alive?: false)
    allow(ProcessRunner::BackgroundHandle).to receive(:find).with(42).and_return(handle)
    allow(launcher).to receive(:health_check_timeout_seconds).and_return(60)
    allow(launcher).to receive(:http_ok?).and_return(true)

    expect { launcher.send(:await_health_check!, "http://127.0.0.1:3001/up", spawned_process_id: 42) }
      .to raise_error(described_class::LaunchError, /exited before readiness/)
  end
end
