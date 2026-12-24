require "rails_helper"
require "tmpdir"

RSpec.describe Ios::IdbCapabilityProbe do
  def fake_tool(dir, name, body)
    path = File.join(dir, name)
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
    path
  end

  it "finds the tool on PATH and reports its version as a diagnostic" do
    Dir.mktmpdir do |dir|
      path = fake_tool(dir, "idb", 'echo "idb 1.1.8"')

      probe = described_class.capability_probes(env: { "PATH" => dir }).first

      expect(probe).to include(dimension: "toolchain", token: "idb", command: [ path, "--version" ])
      expect(probe[:diagnostics]).to eq("idb_version" => "1.1.8")
    end
  end

  it "reports the companion under its own token" do
    Dir.mktmpdir do |dir|
      fake_tool(dir, "idb_companion", 'echo "{\"major\":1,\"minor\":1}"; echo "1.2.3-beta"')

      probe = Ios::IdbCompanionCapabilityProbe.capability_probes(env: { "PATH" => dir }).first

      expect(probe).to include(token: "idb_companion", dimension: "toolchain")
    end
  end

  it "keeps a failing probe command when the tool is missing" do
    Dir.mktmpdir do |dir|
      probe = described_class.capability_probes(env: { "PATH" => dir, "HOME" => dir }).first

      expect(probe[:command]).to eq([ RbConfig.ruby, "-e", "exit 127" ])
      expect(probe[:diagnostics]).to eq({})
    end
  end

  it "tolerates a version command that fails" do
    Dir.mktmpdir do |dir|
      fake_tool(dir, "idb", "exit 1")

      expect(described_class.capability_probes(env: { "PATH" => dir }).first[:diagnostics]).to eq({})
    end
  end

  it "parses version output defensively" do
    expect(described_class.parse_version("idb version 1.1.8 (build 3)\n")).to eq("1.1.8")
    expect(described_class.parse_version("\n\ndev build\n")).to eq("dev build")
    expect(described_class.parse_version("")).to be_nil
  end

  it "is advertised through WorkerCapabilities without iOS branches in core" do
    Dir.mktmpdir do |dir|
      fake_tool(dir, "idb", "echo 1.1.8")
      fake_tool(dir, "idb_companion", "echo 1.1.8")
      WorkerCapabilities.reset_detection_cache!
      allow(WorkerCapabilities).to receive(:command_result) do |command, **|
        WorkerCapabilities::CommandResult.new(success: File.executable?(command.first), output: "", status: "available")
      end
      stub_const("ENV", ENV.to_h.merge("PATH" => dir, "SYRUS_WORKER_CAPABILITIES" => ""))

      detected = WorkerCapabilities.current
      expect(detected.fetch(:capabilities)["toolchain"]).to include("idb", "idb_companion")
      expect(detected.fetch(:diagnostics)).to include("idb" => true, "idb_companion" => true)
    ensure
      WorkerCapabilities.reset_detection_cache!
    end
  end
end
