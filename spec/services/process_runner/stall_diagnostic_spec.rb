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
      sleep
    RUBY
  end

  def run(command, streaming: false)
    chunks = []
    # Advance the runner's clock on output events. The diagnostic gets time
    # to collect the dump even if the child takes a while to start on CI.
    runner = Thread.current
    offset = 0
    allow(Process).to receive(:clock_gettime).and_wrap_original do |clock, id, *args|
      time = clock.call(id, *args)
      Thread.current == runner && id == Process::CLOCK_MONOTONIC && args.empty? ? time + offset : time
    end
    diagnostic = described_class.new(after: 25)
    result = ProcessRunner.new(
      env: {}, command:, mounts: ProcessRunner.mounts(@dir), network: "grader",
      timeout: 80, silent_timeout: 60, kill_grace_seconds: 0,
      stall_diagnostic: diagnostic,
      on_output_chunk: lambda do |chunk|
        chunks << chunk
        offset += 5 if streaming && offset < 35
        offset = 30 if chunk.include?("started")
        offset = 61 if chunk.include?("stack dump from") || chunk.include?("no process registered")
      end
    ).run
    [ result, chunks.join, diagnostic ]
  ensure
    offset = 0
  end

  it "describes a silent command and collects the stack dump of a registered process before the silent timeout" do
    result, output, diagnostic = run([ ruby, "-e", cooperating_child ])

    expect(output).to include("started")
    expect(output).to match(/\[syrus\] no output for \d+s; describing the stalled processes\./)
    expect(output).to match(/process tree under \d+/)
    expect(output).to match(/\[syrus\] asked \d+ \(SIGURG\) for a stack dump\./)
    expect(output).to match(/\[syrus\] stack dump from \d+:\nspinning in the poll loop at spec_helper.rb:12\n/)
    expect(result).to be_silent_timed_out
    expect(File.exist?(diagnostic.dir)).to be(false)
  end

  it "does not let its own output postpone the silent timeout" do
    result, output, = run([ ruby, "-e", cooperating_child ])

    expect(output).to include("[syrus] stack dump from")
    expect(result).to be_silent_timed_out
    # Resetting silence at the diagnostic would hit the 80s hard timeout first.
    expect(result.duration_s).to be < 80
  end

  it "never signals a registered pid that is not a descendant of the command" do
    command = [ ruby, "-e", <<~RUBY ]
      dir = ENV.fetch("SYRUS_STALL_DIAGNOSTICS_DIR")
      # A stale registration from a pid outside this command's tree: the
      # parent of the runner itself.
      File.write(File.join(dir, "#{Process.ppid}.ready"), "URG")
      STDOUT.sync = true
      puts "started"
      sleep
    RUBY
    allow(Process).to receive(:kill).and_call_original
    expect(Process).not_to receive(:kill).with("URG", Process.ppid)

    _, output, = run(command)

    expect(output).to include("[syrus] no process registered a stack-dump handler.")
  end

  it "ignores a registration naming a signal outside its allowlist" do
    command = [ ruby, "-e", <<~RUBY ]
      dir = ENV.fetch("SYRUS_STALL_DIAGNOSTICS_DIR")
      File.write(File.join(dir, "\#{Process.pid}.ready"), "KILL")
      STDOUT.sync = true
      puts "started"
      sleep
    RUBY

    result, output, = run(command)

    expect(output).to include("[syrus] no process registered a stack-dump handler.")
    expect(result).to be_silent_timed_out
  end

  it "stays quiet for a command that keeps printing" do
    result, output, diagnostic = run([ ruby, "-e", "STDOUT.write('.' * 1_048_576)" ], streaming: true)

    expect(result.duration_s).to be > diagnostic.after
    expect(output.bytesize).to eq(1_048_576)

    expect(output).not_to include("[syrus]")
    expect(diagnostic).not_to be_fired
  end
end
