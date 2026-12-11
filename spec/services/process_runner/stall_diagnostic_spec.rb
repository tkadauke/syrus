require "rails_helper"
require "rbconfig"
require "tmpdir"

RSpec.describe ProcessRunner::StallDiagnostic, :ci_only do
  around do |example|
    Dir.mktmpdir("stall-diagnostic") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:ruby) { RbConfig.ruby }

  # Registers like a cooperating language hook: `<pid>.ready` naming its
  # signal, and `<pid>.dump` written when that signal arrives.
  let(:cooperating_child) do
    <<~RUBY
      dir = ENV.fetch("SYRUS_STALL_DIAGNOSTICS_DIR")
      Signal.trap("URG") { File.write(File.join(dir, "\#{Process.pid}.dump"), "spinning in the poll loop at spec_helper.rb:12\\n") }
      File.write(File.join(dir, "\#{Process.pid}.ready"), "URG")
      STDOUT.sync = true
      puts "started"
      sleep 0.01 while true
    RUBY
  end

  def run(command, after:, silent_timeout:, snapshot: ProcessRunner::ProcessTreeSnapshot)
    chunks = []
    diagnostic = described_class.new(after:, snapshot:)
    result = ProcessRunner.new(
      env: {}, command:, mounts: ProcessRunner.mounts(@dir), network: "grader",
      timeout: 60, silent_timeout:, kill_grace_seconds: 0,
      stall_diagnostic: diagnostic,
      on_output_chunk: ->(chunk) { chunks << chunk }
    ).run
    [ result, chunks.join, diagnostic ]
  end

  it "describes a silent command and collects the stack dump of a registered process before the silent timeout" do
    result, output, diagnostic = run([ ruby, "-e", cooperating_child ], after: 0.5, silent_timeout: 4)

    expect(output).to include("started")
    expect(output).to match(/\[syrus\] no output for \d+s; describing the stalled processes\./)
    expect(output).to match(/process tree under \d+/)
    expect(output).to match(/\[syrus\] asked \d+ \(SIGURG\) for a stack dump\./)
    expect(output).to match(/\[syrus\] stack dump from \d+:\nspinning in the poll loop at spec_helper.rb:12\n/)
    expect(result).to be_silent_timed_out
    expect(File.exist?(diagnostic.dir)).to be(false)
  end

  it "does not let its own output postpone the silent timeout" do
    result, = run([ ruby, "-e", cooperating_child ], after: 0.3, silent_timeout: 1.5)

    expect(result).to be_silent_timed_out
    expect(result.duration_s).to be < 5
  end

  it "never signals a registered pid that is not a descendant of the command" do
    snapshot = class_double(ProcessRunner::ProcessTreeSnapshot, capture: "tree\n")
    command = [ ruby, "-e", <<~RUBY ]
      dir = ENV.fetch("SYRUS_STALL_DIAGNOSTICS_DIR")
      # A stale registration from a pid outside this command's tree: the
      # parent of the runner itself.
      File.write(File.join(dir, "#{Process.ppid}.ready"), "URG")
      STDOUT.sync = true
      puts "started"
      sleep 30
    RUBY
    allow(Process).to receive(:kill).and_call_original
    expect(Process).not_to receive(:kill).with("URG", Process.ppid)

    _, output, = run(command, after: 0.3, silent_timeout: 1.5, snapshot:)

    expect(output).to include("[syrus] no process registered a stack-dump handler.")
  end

  it "ignores a registration naming a signal outside its allowlist" do
    snapshot = class_double(ProcessRunner::ProcessTreeSnapshot, capture: "tree\n")
    command = [ ruby, "-e", <<~RUBY ]
      dir = ENV.fetch("SYRUS_STALL_DIAGNOSTICS_DIR")
      File.write(File.join(dir, "\#{Process.pid}.ready"), "KILL")
      STDOUT.sync = true
      puts "started"
      sleep 30
    RUBY

    result, output, = run(command, after: 0.3, silent_timeout: 1.5, snapshot:)

    expect(output).to include("[syrus] no process registered a stack-dump handler.")
    expect(result).to be_silent_timed_out
  end

  it "stays quiet for a command that keeps printing" do
    _, output, diagnostic = run([ ruby, "-e", "STDOUT.sync = true; 15.times { puts '.'; sleep 0.1 }" ], after: 0.5, silent_timeout: 5)

    expect(output).not_to include("[syrus]")
    expect(diagnostic).not_to be_fired
  end
end
