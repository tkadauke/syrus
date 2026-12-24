require "rails_helper"
require "tmpdir"

RSpec.describe Ios::Simulator::CommandRunner do
  subject(:runner) { described_class.new }

  def script(dir, body)
    path = File.join(dir, "tool")
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
    path
  end

  it "captures stdout, stderr and the exit status" do
    Dir.mktmpdir do |dir|
      result = runner.call([ script(dir, 'echo out; echo err >&2; exit 3') ])

      expect(result.stdout).to eq("out\n")
      expect(result.stderr).to eq("err\n")
      expect(result.exit_status).to eq(3)
      expect(result).not_to be_success
    end
  end

  it "raises ToolMissing for an executable that does not exist" do
    expect { runner.call([ "/nonexistent/idb" ]) }.to raise_error(Ios::Simulator::ToolMissing) { |e| expect(e.code).to eq("tool_missing") }
  end

  it "kills a command that exceeds its timeout" do
    Dir.mktmpdir do |dir|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect { runner.call([ script(dir, "sleep 30") ], timeout: 0.3) }.to raise_error(Ios::Simulator::CommandTimeout)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 10
    end
  end

  it "bounds output: raises by default and truncates on request" do
    Dir.mktmpdir do |dir|
      tool = script(dir, "yes x | head -c 200000")

      expect { runner.call([ tool ], max_output: 1000) }.to raise_error(Ios::Simulator::OutputTooLarge)
      result = runner.call([ tool ], max_output: 1000, overflow: :truncate)
      expect(result.truncated).to be(true)
      expect(result.stdout.bytesize).to eq(1000)
    end
  end

  it "streams stdout chunks and raises CommandFailed with stderr on a non-zero exit" do
    Dir.mktmpdir do |dir|
      chunks = []
      expect { runner.stream([ script(dir, "printf abc; echo boom >&2; exit 2") ]) { |c| chunks << c } }
        .to raise_error(Ios::Simulator::CommandFailed) { |e| expect(e.details[:stderr]).to include("boom") }
      expect(chunks.join).to eq("abc")
    end
  end

  it "runs a stream from the requested workdir" do
    Dir.mktmpdir do |dir|
      chunks = []
      runner.stream([ script(dir, "pwd") ], workdir: File.realpath(dir)) { |c| chunks << c }
      expect(chunks.join.strip).to eq(File.realpath(dir))
    end
  end

  it "stops a stream when the consumer breaks out, and times out an idle one" do
    Dir.mktmpdir do |dir|
      endless = script(dir, "while true; do echo x; sleep 0.05; done")
      seen = 0
      runner.stream([ endless ]) { |_| seen += 1; break if seen >= 2 }
      expect(seen).to eq(2)

      silent = script(dir, "sleep 30")
      expect { runner.stream([ silent ], idle_timeout: 0.3) { |_| } }.to raise_error(Ios::Simulator::CommandTimeout)
    end
  end

  it "enforces the timeout when the child closes stdout/stderr and keeps running" do
    Dir.mktmpdir do |dir|
      tool = script(dir, "exec >/dev/null 2>&1; exec sleep 30")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect { runner.call([ tool ], timeout: 0.5) }.to raise_error(Ios::Simulator::CommandTimeout)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 10

      expect { runner.stream([ tool ], idle_timeout: 0.5, timeout: 0.5) { |_| } }.to raise_error(Ios::Simulator::CommandTimeout)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 15
    end
  end
end
