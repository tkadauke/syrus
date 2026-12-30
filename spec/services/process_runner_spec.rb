require "rails_helper"
require "fcntl"
require "rbconfig"
require "tmpdir"

RSpec.describe ProcessRunner, :ci_only do
  around do |example|
    Dir.mktmpdir("process-runner") do |dir|
      @dir = dir
      example.run
    end
  end

  it "returns a successful result for exit 0" do
    result = run_command(ruby, "-e", "exit 0")

    expect(result).to be_success
    expect(result.exit_status).to eq(0)
    expect(result).not_to be_timed_out
  end

  it "fails closed before spawning when revocation state for a pinned image cannot be read" do
    # The router consults the policy first to pick a backend; revocation is
    # read later, at registration, atomically with the SpawnedProcess row. A
    # non-fail-closed policy keeps this example on the local runner, whose
    # registration is the boundary under test.
    policy = instance_double(Execution::ChatWorkloadPolicy,
      runtime_image_digest: "sha256:#{'a' * 64}", fail_closed?: false)
    allow(RuntimeImages::Revocation).to receive(:assert_launchable!)
      .and_raise(ActiveRecord::ConnectionNotEstablished)
    expect(Open3).not_to receive(:popen2e)

    expect {
      described_class.new(
        env: {}, command: [ ruby, "-e", "exit 0" ], mounts: described_class.mounts(@dir),
        network: "agent", timeout: 5, kind: "agent", workload_policy: policy
      ).run
    }.to raise_error(ActiveRecord::ConnectionNotEstablished)
  end

  it "fails closed before spawning a process attributed to a pinned image whose revocation state cannot be read" do
    # A container backend's inner runner carries the digest as attribution
    # rather than a workload policy.
    allow(RuntimeImages::Revocation).to receive(:assert_launchable!)
      .with("sha256:#{'a' * 64}").and_raise(ActiveRecord::ConnectionNotEstablished)
    expect(Open3).not_to receive(:popen2e)

    expect {
      described_class.new(
        env: {}, command: [ ruby, "-e", "exit 0" ], mounts: described_class.mounts(@dir),
        network: "agent", timeout: 5, kind: "agent",
        resource_attribution: { "runtime_image_digest" => "sha256:#{'a' * 64}" }
      ).run
    }.to raise_error(ActiveRecord::ConnectionNotEstablished)
  end

  # Regression: in Solid Queue's fork supervisor, which reaps every exited
  # child with waitpid2(-1), a command's child could be reaped before
  # ProcessRunner waited on it. The waiter then has no status and the caller
  # crashed with NoMethodError on nil#exitstatus.
  it "fails a command whose child another waiter already reaped instead of crashing" do
    allow_any_instance_of(Process::Waiter).to receive(:value).and_return(nil)
    allow(Rails.logger).to receive(:warn)

    result = run_command(ruby, "-e", "exit 0")

    expect(result).not_to be_success
    expect(result.exit_status).to eq(1)
    expect(Rails.logger).to have_received(:warn).with(/reaped by another waiter; its exit status is unknown/)
  end

  # A non-blocking read of the output pipe can be interrupted by a signal --
  # in a forking supervisor or a parallel test run, SIGCHLD from some other
  # child -- and Ruby raises that as Errno::EINTR instead of retrying. The
  # stream loop let it escape, so the whole command crashed (a flaky grader
  # spec in the full parallel suite). An interrupted read is retried.
  it "keeps streaming a command's output when a read is interrupted by a signal" do
    interrupted = false
    allow_any_instance_of(IO).to receive(:read_nonblock).and_wrap_original do |original, *args, **kwargs|
      unless interrupted
        interrupted = true
        raise Errno::EINTR
      end
      original.call(*args, **kwargs)
    end
    lines = []

    result = described_class.new(
      env: {}, command: [ ruby, "-e", "sleep 0.2; puts 'hello'" ], mounts: described_class.mounts(@dir),
      network: "grader", timeout: 5, on_output_line: ->(line) { lines << line }
    ).run

    expect(interrupted).to be(true)
    expect(result).to be_success
    expect(lines.join).to include("hello")
  end

  it "terminates an agent process when its chat reaches an authorization checkpoint" do
    user = Factories.user
    chat = ChatSession.create!(user: user)
    request = ChatPendingAction.create!(
      request_kind: "authorization_request", user: user, origin: chat, subject: user,
      runtime_role: "interactive_chat", deduplication_key: "process-runner-authorization",
      purpose: "Exercise checkpoint suspension"
    )
    request.checkpoint_authorization!(payload: { cursor: 1 })

    result = described_class.new(
      env: {}, command: [ ruby, "-e", "sleep 10" ],
      mounts: described_class.mounts(@dir), network: "agent", timeout: 15,
      kind: "agent", chat_session: chat, kill_grace_seconds: 0
    ).run

    expect(result).to be_stopped
    expect(result.duration_s).to be < 5
  end

  it "delegates the full execution request to the configured backend" do
    backend = Class.new(Execution::Backend) do
      attr_reader :request

      def run(request)
        @request = request
        ProcessRunner::Result.new(
          exit_status: 0,
          timed_out: false,
          stopped: false,
          silent_timed_out: false,
          operator_killed: false,
          aliveness_failed: false,
          duration_s: 0.0,
          spawned_process_id: nil
        )
      end
    end.new
    stop_requested = -> { false }
    on_output_chunk = ->(_chunk) { }
    on_output_line = ->(_line) { }
    on_spawned_process = ->(_process) { }
    activity_probe = -> { "active" }
    resource_limits = Execution::ResourceLimits.new(
      memory_max: "268435456",
      cpu_max: "100000 100000",
      io_weight: 100
    )

    result = described_class.new(
      env: { "VISIBLE" => "yes" },
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      resource_limits: resource_limits,
      timeout: 5,
      stdin_data: "input",
      unsetenv_others: false,
      pgroup: false,
      stop_requested: stop_requested,
      on_output_chunk: on_output_chunk,
      on_output_line: on_output_line,
      kill_grace_seconds: 0,
      silent_timeout: 1,
      activity_probe: activity_probe,
      kind: "agent",
      display_command: "ruby -e exit",
      on_spawned_process: on_spawned_process,
      backend: backend
    ).run

    expect(result).to be_success
    expect(backend.request).to have_attributes(
      env: { "VISIBLE" => "yes" },
      command: [ ruby, "-e", "exit 0" ],
      chdir: Pathname.new(@dir).expand_path.to_s,
      network: "grader",
      resource_limits: resource_limits,
      timeout: 5,
      stdin_data: "input",
      unsetenv_others: false,
      pgroup: false,
      stop_requested: stop_requested,
      on_output_chunk: on_output_chunk,
      on_output_line: on_output_line,
      kill_grace_seconds: 0,
      silent_timeout: 1,
      activity_probe: activity_probe,
      kind: "agent",
      display_command: "ruby -e exit",
      on_spawned_process: on_spawned_process
    )
    expect(backend.request.mounts).to be_writable(@dir)
  end

  it "requires execution backends to implement run" do
    request = Execution::Request.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      chdir: @dir,
      mounts: described_class.mounts(@dir),
      network: "grader",
      resource_limits: nil,
      timeout: 5,
      stdin_data: nil,
      unsetenv_others: true,
      pgroup: true,
      stop_requested: -> { false },
      on_output_chunk: nil,
      on_output_line: nil,
      kill_grace_seconds: ProcessRunner::TERM_GRACE_SECONDS,
      silent_timeout: nil,
      activity_probe: nil,
      kind: nil,
      run: nil,
      workflow: nil,
      job: nil,
      chat_session: nil,
      agent: nil,
      display_command: nil,
      on_spawned_process: nil,
      workload_policy: nil,
      local_runner: nil
    )

    expect { Execution::Backend.new.run(request) }.to raise_error(NotImplementedError)
  end

  it "falls back to the local backend when no enabled execution backend applies" do
    backend = Class.new(Execution::Backend) do
      include Syrus::Plugin::ExecutionBackend

      def self.available_for?(_request) = false

      def run(_request)
        raise "should not be called"
      end
    end
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: "declining_execution_backend",
      version: "1.0.0",
      provides: { execution_backend: backend }
    )

    result = run_command(ruby, "-e", "exit 0")

    expect(result).to be_success
  end

  it "returns a failed result for nonzero exit" do
    result = run_command(ruby, "-e", "exit 7")

    expect(result).not_to be_success
    expect(result.exit_status).to eq(7)
  end

  it "streams output to line and chunk callbacks" do
    lines = []
    chunks = +""

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "puts 'one'; print 'two'" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      on_output_line: ->(line) { lines << line },
      on_output_chunk: ->(chunk) { chunks << chunk }
    ).run

    expect(result).to be_success
    expect(lines).to eq([ "one\n", "two" ])
    expect(chunks).to include("one\n")
    expect(chunks).to include("two")
  end

  it "delivers a JSONL record spanning many read chunks to its parser intact" do
    text_bytes = 128.kilobytes
    events = []

    result = described_class.new(
      env: {},
      command: [ ruby, "-rjson", "-e", "puts JSON.generate(type: 'event', text: 'x' * #{text_bytes})" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      on_output_line: ->(line) { events << JSON.parse(line) }
    ).run

    expect(result).to be_success
    expect(events).to eq([ { "type" => "event", "text" => "x" * text_bytes } ])
  end

  it "rejects an oversized newline-free record instead of sending fragments to a line callback" do
    payload_bytes = described_class::MAX_OUTPUT_LINE_BYTES + 17
    lines = []

    expect {
      described_class.new(
        env: {},
        command: [ ruby, "-e", "STDOUT.write('x' * #{payload_bytes})" ],
        mounts: described_class.mounts(@dir),
        network: "grader",
        timeout: 5,
        on_output_line: ->(line) { lines << line }
      ).run
    }.to raise_error(ProcessRunner::OutputLineTooLongError, /exceeds #{described_class::MAX_OUTPUT_LINE_BYTES}/)

    expect(lines).to be_empty
  end

  it "honors a custom line cap and delivers a record above the default intact" do
    payload_bytes = described_class::MAX_OUTPUT_LINE_BYTES + 17
    lines = []

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "puts('x' * #{payload_bytes})" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      max_output_line_bytes: payload_bytes + 1,
      on_output_line: ->(line) { lines << line }
    ).run

    expect(result).to be_success
    expect(lines).to eq([ ("x" * payload_bytes) + "\n" ])
  end

  it "discards an oversized record and resumes at the next newline" do
    discarded_limits = []
    lines = []

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "STDOUT.write(('x' * 33) + \"\\nnext\\n\")" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      max_output_line_bytes: 32,
      on_output_line_too_long: ->(limit) { discarded_limits << limit },
      on_output_line: ->(line) { lines << line }
    ).run

    expect(result).to be_success
    expect(discarded_limits).to eq([ 32 ])
    expect(lines).to eq([ "next\n" ])
  end

  it "lets explicit fragment consumers drain an oversized newline-free record" do
    payload = "x" * (described_class::MAX_OUTPUT_LINE_BYTES * 2 + 17)
    complete_lines = []
    fragments = []

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "STDOUT.write('x' * #{payload.bytesize})" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      on_output_line: ->(line) { complete_lines << line },
      on_output_line_fragment: ->(fragment) { fragments << fragment }
    ).run

    expect(result).to be_success
    expect(fragments.join).to eq(payload)
    expect(complete_lines).to be_empty
    expect(fragments.map(&:bytesize)).to eq([
      described_class::MAX_OUTPUT_LINE_BYTES,
      described_class::MAX_OUTPUT_LINE_BYTES,
      17
    ])
  end

  it "captures bounded, distinct stdout and stderr while writing stdin" do
    capture = described_class.new(
      env: {},
      command: [ ruby, "-e", "input = STDIN.read; STDOUT.write(input * 3); STDERR.write('warning')" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      stdin_data: "abcd"
    ).capture(limit: 10)

    expect(capture).to be_success
    expect(capture.stdout).to eq("abcdabcdab")
    expect(capture.stderr).to eq("warning")
    expect(capture.stdout_truncated).to be(true)
    expect(capture.stderr_truncated).to be(false)
  end

  it "continuously drains large capture output without a file-backed payload" do
    allow(File).to receive(:binread).and_call_original

    capture = described_class.new(
      env: {},
      command: [ ruby, "-e", "STDOUT.write('o' * 2_000_000); STDERR.write('e' * 2_000_000)" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5
    ).capture(limit: 1024)

    expect(capture).to be_success
    expect(capture.stdout).to eq("o" * 1024)
    expect(capture.stderr).to eq("e" * 1024)
    expect(capture.stdout_truncated).to be(true)
    expect(capture.stderr_truncated).to be(true)
    expect(File).not_to have_received(:binread)
  end

  # A FIFO reader only sees EOF once every writer has closed, so anything that
  # inherited the redirected descriptors holds the capture open past the
  # child's own exit. Joining the readers without a deadline then blocks the
  # calling thread for as long as that process lives -- which is how a
  # two-second capability probe left a worker wedged for hours, its own timeout
  # already satisfied and nothing left to enforce.
  it "gives up draining when a grandchild outlives the command holding its pipe" do
    stub_const("#{'ProcessRunner'}::CAPTURE_DRAIN_GRACE_SECONDS", 1)
    runner = described_class.new(
      env: {},
      command: [ ruby, "-e", "spawn(RbConfig.ruby, '-e', 'sleep 30'); STDOUT.write('done'); STDOUT.flush" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 10
    )

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    capture = runner.capture
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(capture).to be_success
    expect(capture.stdout).to include("done")
    # Whatever the grandchild would have gone on to write is genuinely missing,
    # and the capture has to admit that rather than look complete.
    expect(capture.stdout_truncated).to be(true)
    expect(elapsed).to be < 20
  end

  it "records a missing capture executable as a failed spawned process" do
    runner = described_class.new(
      env: {},
      command: [ "process-runner-command-that-does-not-exist" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "grader"
    )

    capture = runner.capture

    expect(capture).not_to be_success
    expect(capture.result.exit_status).to eq(127)
    expect(capture.stderr).to include("process-runner-command-that-does-not-exist")
    expect(SpawnedProcess.find(capture.result.spawned_process_id)).to have_attributes(outcome: "failed", exit_status: 127)
  end

  it "runs pipelines with one tracked child per command" do
    pipeline = described_class.pipeline(
      commands: [
        [ ruby, "-e", "print 'hello'" ],
        [ ruby, "-e", "print STDIN.read.upcase" ]
      ],
      env: {},
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "grader"
    )

    expect(pipeline).to be_success
    expect(pipeline.output).to eq("HELLO")
    expect(pipeline.results.map(&:spawned_process_id)).to all(be_present)
    expect(SpawnedProcess.where(id: pipeline.results.map(&:spawned_process_id)).pluck(:outcome)).to contain_exactly("succeeded", "succeeded")
  end

  it "finalizes every pipeline child after a partial spawn failure" do
    pipeline = described_class.pipeline(
      commands: [
        [ "process-runner-command-that-does-not-exist" ],
        [ ruby, "-e", "print STDIN.read" ]
      ],
      env: {},
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "grader"
    )

    expect(pipeline).not_to be_success
    processes = SpawnedProcess.where(id: pipeline.results.map(&:spawned_process_id))
    expect(processes.count).to eq(2)
    expect(processes).to all(be_finished)
    expect(processes.pluck(:outcome)).to contain_exactly("failed", "succeeded")
  end

  it "returns a durable background handle that can finalize later" do
    handle = described_class.new(
      env: {},
      command: [ ruby, "-e", "sleep 0.1; exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "grader"
    ).start

    expect(handle.spawned_process).to be_running
    expect(handle.pid).to eq(handle.spawned_process.pid)
    expect(handle.pgid).to eq(handle.spawned_process.pgid)
    expect(handle).not_to be_finished
    result = handle.finalize

    expect(result).to be_success
    expect(handle).to be_finished
    expect(described_class::BackgroundHandle.find(handle.spawned_process_id).finalize).to be_success
    expect(handle.spawned_process.reload).to have_attributes(outcome: "succeeded", exit_status: 0)
  end

  it "persists caller attribution before returning a background handle" do
    handle = described_class.new(
      env: {}, command: [ ruby, "-e", "sleep 0.1" ],
      mounts: described_class.mounts(@dir), network: "grader", timeout: 5,
      kind: "preview", resource_attribution: { preview_environment_id: 42, port: 3001 }
    ).start

    expect(handle.spawned_process.resource_attribution).to include(
      "preview_environment_id" => 42, "port" => 3001
    )
    handle.finalize
  end

  it "cancels a managed background process through its durable process row" do
    stub_const("ProcessRunner::KILL_POLL_INTERVAL_SECONDS", 0)
    handle = described_class.new(
      env: {},
      command: [ ruby, "-e", "sleep 10" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kill_grace_seconds: 0,
      kind: "grader"
    ).start

    handle.cancel!
    result = handle.finalize

    expect(result).to be_operator_killed
    expect(handle.spawned_process.reload.outcome).to eq("operator_killed")
  end

  it "safely cancels a live process through a reconstructed durable handle" do
    handle = described_class.new(
      env: {}, command: [ ruby, "-e", "sleep 10" ],
      mounts: described_class.mounts(@dir), network: "grader", timeout: 15,
      kill_grace_seconds: 0, kind: "preview"
    ).start
    durable = described_class::BackgroundHandle.find(handle.spawned_process_id)

    durable.cancel!
    result = handle.finalize

    expect(result).to be_operator_killed
    expect(durable).not_to be_alive
  end

  it "refuses to signal a durable process when its persisted identity does not match" do
    process = SpawnedProcess.create!(
      kind: "preview", command: "bin/server", hostname: Socket.gethostname,
      started_at: Time.current, pid: Process.pid, pgid: Process.getpgid(Process.pid),
      resource_attribution: {
        "process_identity" => { "boot_id" => "not-this-boot", "start_time_ticks" => 1, "pgid" => Process.getpgid(Process.pid) }
      }
    )
    allow(Process).to receive(:kill).and_call_original

    expect(described_class.terminate_durable_process(process)).to be(false)
    expect(Process).not_to have_received(:kill)
  end

  it "requires tracked attribution for managed background processes" do
    runner = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5
    )

    expect { runner.start }.to raise_error(ArgumentError, /require kind/)
  end

  it "times out and terminates the process group" do
    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "sleep 10" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 0.05,
      kill_grace_seconds: 0
    ).run

    expect(result).to be_timed_out
    expect(result.exit_status).to be_nil
    expect(result).not_to be_success
  end

  # mktmpdir cleans up on a normal exit; SIGKILL skips that and leaves the
  # directory with its FIFOs in the working tree. A stray FIFO is not inert --
  # anything walking the tree that opens it blocks forever at zero CPU with no
  # error, which wedged both Tailwind's source detection and `docker build`'s
  # context transfer. git never lists non-regular files, so the debris does not
  # even show up as untracked.
  describe ".sweep_stale_pipe_dirs" do
    it "removes a killed invocation's leftover FIFO directory" do
      stale = File.join(@dir, "process-runner-capture20261026-1234-abcdef")
      FileUtils.mkdir_p(stale)
      File.mkfifo(File.join(stale, "stdout"))
      File.mkfifo(File.join(stale, "stderr"))
      File.utime(Time.now - 3.hours, Time.now - 3.hours, stale)

      described_class.sweep_stale_pipe_dirs(@dir)

      expect(File.exist?(stale)).to be(false)
    end

    it "removes leftover pipeline directories too" do
      stale = File.join(@dir, "process-runner-pipeline20261026-1234-abcdef")
      FileUtils.mkdir_p(stale)
      File.mkfifo(File.join(stale, "pipe-0"))
      File.utime(Time.now - 3.hours, Time.now - 3.hours, stale)

      described_class.sweep_stale_pipe_dirs(@dir)

      expect(File.exist?(stale)).to be(false)
    end

    # The longest capture timeout in this codebase is 30 minutes, so anything
    # younger than the threshold may still have a live writer attached.
    it "leaves a recent directory alone, which may belong to a live invocation" do
      fresh = File.join(@dir, "process-runner-capture20261026-9999-live")
      FileUtils.mkdir_p(fresh)
      File.mkfifo(File.join(fresh, "stdout"))

      described_class.sweep_stale_pipe_dirs(@dir)

      expect(File.exist?(fresh)).to be(true)
    end

    it "ignores unrelated directories" do
      keep = File.join(@dir, "app")
      FileUtils.mkdir_p(keep)
      File.utime(Time.now - 3.hours, Time.now - 3.hours, keep)

      described_class.sweep_stale_pipe_dirs(@dir)

      expect(File.exist?(keep)).to be(true)
    end

    it "never raises, because debris collection must not fail the command it precedes" do
      expect { described_class.sweep_stale_pipe_dirs("/nonexistent/#{SecureRandom.hex(4)}") }.not_to raise_error
      expect { described_class.sweep_stale_pipe_dirs("") }.not_to raise_error
      expect { described_class.sweep_stale_pipe_dirs(nil) }.not_to raise_error
    end
  end

  # A process group that exits while we are signalling it can answer EPERM
  # rather than ESRCH -- the pgid no longer names our group, and on BSD/macOS
  # the kernel says "not permitted" instead of "no such process". Letting it
  # escape replaced a timeout result with `Errno::EPERM`, so a graded command
  # that had plainly timed out was reported as an opaque error instead. It
  # surfaced as a roughly one-in-four flake under parallel load.
  it "still reports a timeout when the dying process group answers EPERM" do
    allow(Process).to receive(:kill).and_raise(Errno::EPERM)

    result = described_class.new(
      env: {},
      # Process.kill is stubbed, so the child exits naturally rather than
      # receiving TERM. Keep that exit short: this example covers preserving
      # the timeout result after EPERM, not the child's sleep duration.
      command: [ ruby, "-e", "sleep 0.2" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 0.05,
      kill_grace_seconds: 0
    ).run

    expect(result).to be_timed_out
    expect(result).not_to be_success
  end

  # mysql2 opens its sockets in a C extension, so they carry no FD_CLOEXEC
  # (production shows flags=02) and survived exec into every graded command:
  # a four-minute-old rspec worker held six live connections to the
  # production database it had no credentials for and could not see.
  it "does not leak a parent file descriptor that lacks FD_CLOEXEC" do
    reader, writer = IO.pipe
    writer.fcntl(Fcntl::F_SETFD, 0)

    begin
      chunks = []
      described_class.new(
        env: {},
        command: [
          ruby, "-e",
          "begin; IO.for_fd(#{writer.fileno}).fileno; print 'INHERITED'; rescue Exception; print 'closed'; end"
        ],
        mounts: described_class.mounts(@dir),
        network: "grader",
        timeout: 5,
        on_output_chunk: ->(chunk) { chunks << chunk }
      ).run

      expect(chunks.join).to include("closed")
      expect(chunks.join).not_to include("INHERITED")
    ensure
      reader.close
      writer.close
    end
  end

  # Killing `-pid` covers our child's process group, which parallel_tests
  # steps outside of for each test worker. A wedged worker therefore survived
  # every grader timeout -- three were found alive on one production node,
  # orphaned to init, the oldest 3h19m after its grader was killed at 60
  # minutes.
  it "reaps a descendant that started its own process group" do
    marker = File.join(@dir, "escaped.pid")
    escapee = <<~RUBY
      pid = Process.spawn(#{ruby.inspect}, "-e", "sleep 120", pgroup: true)
      File.write(#{marker.inspect}, pid.to_s)
      sleep 120
    RUBY

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", escapee ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 1.5,
      kill_grace_seconds: 0
    ).run

    expect(result).to be_timed_out
    escaped_pid = Integer(File.read(marker).strip)
    expect(escaped_pid).to be_positive

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    alive = true
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      begin
        Process.kill(0, escaped_pid)
        sleep 0.1
      rescue Errno::ESRCH
        alive = false
        break
      end
    end

    expect(alive).to be(false), "escaped process #{escaped_pid} outlived its grader"
  end

  it "times out capture commands that remain silent" do
    capture = described_class.new(
      env: {},
      command: [ ruby, "-e", "sleep 10" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 0.05,
      kill_grace_seconds: 0
    ).capture

    expect(capture.result).to be_timed_out
    expect(capture).not_to be_success
  end

  it "stops when the stop callback becomes true" do
    lines = []
    stop_after_first_line = false

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "STDOUT.sync = true; puts 'ready'; sleep 10" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kill_grace_seconds: 0,
      stop_requested: -> { stop_after_first_line },
      on_output_line: ->(line) do
        lines << line
        stop_after_first_line = true
      end
    ).run

    expect(lines.first).to eq("ready\n")
    expect(result).to be_stopped
    expect(result).not_to be_timed_out
    expect(result).not_to be_success
  end

  it "runs with only the env it is given" do
    saved = ENV.to_h
    ENV["SHOULD_NOT_LEAK"] = "secret"
    chunks = +""

    described_class.new(
      env: { "VISIBLE" => "yes", "PATH" => ENV.fetch("PATH") },
      command: [ ruby, "-e", "puts ENV.fetch('VISIBLE'); puts ENV.key?('SHOULD_NOT_LEAK')" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      on_output_chunk: ->(chunk) { chunks << chunk }
    ).run

    expect(chunks.lines.map(&:chomp)).to eq([ "yes", "false" ])
  ensure
    ENV.replace(saved)
  end

  it "builds a mount declaration that preserves the old single-workdir case" do
    mounts = described_class.mounts(@dir)

    expect(mounts.workdir).to eq(Pathname.new(@dir).expand_path.to_s)
    expect(mounts.read_write.map(&:host_path)).to eq([ Pathname.new(@dir).expand_path.to_s ])
    expect(mounts.read_only).to eq([])
    expect(mounts.artifacts).to be_nil
    expect(mounts).to be_writable(File.join(@dir, "generated.txt"))
  end

  it "normalizes serialized mount declarations with string keys" do
    mounts = described_class.normalize_mounts(
      "workdir" => @dir,
      "read_write" => [ { "host_path" => @dir, "mount_path" => "/workspace" } ],
      "read_only" => [],
      "artifacts" => nil
    )

    expect(mounts.workdir).to eq(Pathname.new(@dir).expand_path.to_s)
    expect(mounts.read_write.first).to have_attributes(
      host_path: Pathname.new(@dir).expand_path.to_s,
      mount_path: "/workspace"
    )
  end

  it "parses local filesystem traces into read and write accesses" do
    trace_path = File.join(@dir, "trace.log")
    File.write(trace_path, <<~TRACE)
      123 chdir("nested") = 0
      123 openat(AT_FDCWD, "output.txt", O_WRONLY|O_CREAT|O_TRUNC, 0666) = 3
      123 newfstatat(AT_FDCWD, "../Gemfile", {st_mode=S_IFREG|0644}, 0) = 0
    TRACE

    accesses = described_class::MountTraceParser.new(trace_path, initial_cwd: @dir).accesses

    expect(accesses.map { |access| [ access.path, access.mode ] }).to eq([
      [ File.join(@dir, "nested", "output.txt"), :write ],
      [ File.join(@dir, "Gemfile"), :read ]
    ])
  end

  it "treats destination path arguments as writes in local filesystem traces" do
    trace_path = File.join(@dir, "trace.log")
    File.write(trace_path, <<~TRACE)
      123 rename("tmp.txt", "../outside.txt") = 0
      123 linkat(AT_FDCWD, "source.txt", AT_FDCWD, "../linked.txt", 0) = 0
      123 symlink("target.txt", "../symlinked.txt") = 0
    TRACE

    accesses = described_class::MountTraceParser.new(trace_path, initial_cwd: File.join(@dir, "nested")).accesses

    expect(accesses.map { |access| [ access.path, access.mode ] }).to eq([
      [ File.join(@dir, "nested", "tmp.txt"), :write ],
      [ File.join(@dir, "outside.txt"), :write ],
      [ File.join(@dir, "nested", "source.txt"), :read ],
      [ File.join(@dir, "linked.txt"), :write ],
      [ File.join(@dir, "nested", "target.txt"), :read ],
      [ File.join(@dir, "symlinked.txt"), :write ]
    ])
  end

  it "parses local network traces into connect accesses" do
    trace_path = File.join(@dir, "trace.log")
    File.write(trace_path, <<~TRACE)
      123 connect(3, {sa_family=AF_INET, sin_port=htons(443), sin_addr=inet_addr("93.184.216.34")}, 16) = -1 EINPROGRESS (Operation now in progress)
      124 connect(4, {sa_family=AF_INET6, sin6_port=htons(3000), inet_pton(AF_INET6, "::1", &sin6_addr)}, 28) = 0
    TRACE

    accesses = described_class::NetworkTraceParser.new(trace_path).accesses

    expect(accesses.map { |access| [ access.address, access.port, access.family ] }).to eq([
      [ "93.184.216.34", 443, "AF_INET" ],
      [ "::1", 3000, "AF_INET6" ]
    ])
  end

  it "flags non-local grader egress during local assertion checks" do
    runner = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5
    )
    external = described_class::NetworkAccess.new(address: "93.184.216.34", port: 443, family: "AF_INET")
    loopback = described_class::NetworkAccess.new(address: "127.0.0.1", port: 3000, family: "AF_INET")

    expect(runner.instance_variable_get(:@network).network_access_violation(loopback)).to be_nil
    expect(runner.instance_variable_get(:@network).network_access_violation(external)).to eq("non-local egress to 93.184.216.34:443")
  end

  it "flags writes to read-only declared mounts during local assertion checks" do
    read_only_path = File.join(@dir, "layer")
    FileUtils.mkdir_p(read_only_path)
    runner = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir, read_only: [ read_only_path ]),
      network: "grader",
      timeout: 5
    )
    access = described_class::MountAccess.new(path: File.join(read_only_path, "file.txt"), mode: :write)

    expect(runner.send(:mount_access_violation, access)).to eq("write to read-only mount #{File.join(read_only_path, "file.txt")}")
  end

  it "records a failed spawned process when local mount assertions fail after a zero exit" do
    Feature.create!(
      slug: "execution_request_assertions",
      category: "Operations",
      name: "Execution request assertions",
      enabled: true
    )
    layer_path = File.join(@dir, "layer")
    fake_bin = File.join(@dir, "bin")
    fake_strace = File.join(fake_bin, "strace")
    FileUtils.mkdir_p([ layer_path, fake_bin ])
    File.write(fake_strace, <<~SH)
      #!/bin/sh
      output=""
      while [ "$1" != "--" ]; do
        if [ "$1" = "-o" ]; then
          shift
          output="$1"
        fi
        shift
      done
      shift
      "$@"
      status=$?
      printf '%s\\n' '123 openat(AT_FDCWD, "layer/generated.txt", O_WRONLY|O_CREAT|O_TRUNC, 0666) = 3' > "$output"
      exit "$status"
    SH
    FileUtils.chmod(0o755, fake_strace)
    saved_path = ENV["PATH"]
    ENV["PATH"] = [ fake_bin, saved_path ].compact.join(File::PATH_SEPARATOR)

    expect do
      described_class.new(
        env: {},
        command: [ ruby, "-e", "exit 0" ],
        mounts: described_class.mounts(@dir, read_only: [ layer_path ]),
        network: "grader",
        timeout: 5,
        kind: "agent"
      ).run
    end.to raise_error(ProcessRunner::MountAssertionError, /write to read-only mount/)

    expect(SpawnedProcess.order(:id).last).to have_attributes(outcome: "failed", exit_status: nil)
  ensure
    saved_path ? ENV["PATH"] = saved_path : ENV.delete("PATH")
  end

  it "records a failed spawned process when local network assertions catch grader egress" do
    Feature.create!(
      slug: "execution_request_assertions",
      category: "Operations",
      name: "Execution request assertions",
      enabled: true
    )
    fake_bin = File.join(@dir, "bin")
    fake_strace = File.join(fake_bin, "strace")
    FileUtils.mkdir_p(fake_bin)
    File.write(fake_strace, <<~SH)
      #!/bin/sh
      output=""
      while [ "$1" != "--" ]; do
        if [ "$1" = "-o" ]; then
          shift
          output="$1"
        fi
        shift
      done
      shift
      "$@"
      status=$?
      printf '%s\\n' '123 connect(3, {sa_family=AF_INET, sin_port=htons(443), sin_addr=inet_addr("93.184.216.34")}, 16) = 0' > "$output"
      exit "$status"
    SH
    FileUtils.chmod(0o755, fake_strace)
    saved_path = ENV["PATH"]
    ENV["PATH"] = [ fake_bin, saved_path ].compact.join(File::PATH_SEPARATOR)

    expect do
      described_class.new(
        env: {},
        command: [ ruby, "-e", "exit 0" ],
        mounts: described_class.mounts(@dir),
        network: "grader",
        timeout: 5,
        kind: "grader"
      ).run
    end.to raise_error(ProcessRunner::NetworkAssertionError, /non-local egress to 93\.184\.216\.34:443/)

    expect(SpawnedProcess.order(:id).last).to have_attributes(outcome: "failed", exit_status: nil)
  ensure
    saved_path ? ENV["PATH"] = saved_path : ENV.delete("PATH")
  end

  it "calls back when a spawned process row is registered" do
    spawned_processes = []

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "agent",
      on_spawned_process: ->(process) { spawned_processes << process }
    ).run

    expect(result).to be_success
    expect(spawned_processes.size).to eq(1)
    expect(spawned_processes.first).to have_attributes(kind: "agent", workdir: @dir)
    expect(spawned_processes.first.finished_at).to be_nil
    expect(spawned_processes.first.reload).to be_finished
    expect(spawned_processes.first.resource_attribution).to include("method" => "linux_proc_process_group")
  end

  it "records that per-spawn cgroup enforcement was disabled when the flag is off" do
    Feature.find_or_create_by!(slug: "per_spawn_resource_limits") do |feature|
      feature.category = "Operations"
      feature.name = "Per-spawn resource limits"
      feature.enabled = false
    end
    Feature.find_by!(slug: "per_spawn_resource_limits").update!(enabled: false)
    Feature.clear_enabled_cache!("per_spawn_resource_limits")

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "agent"
    ).run

    cgroup = SpawnedProcess.find(result.spawned_process_id).resource_attribution.fetch("cgroup")
    expect(cgroup).to include(
      "state" => "disabled",
      "reason" => "per_spawn_resource_limits feature flag is disabled"
    )
  end

  it "applies a cgroup v2 memory ceiling and records exit counters" do
    skip "cgroup v2 enforcement is Linux-only" unless Etc.uname[:sysname] == "Linux"
    Feature.find_or_create_by!(slug: "per_spawn_resource_limits") do |feature|
      feature.category = "Operations"
      feature.name = "Per-spawn resource limits"
    end.update!(enabled: true)
    Feature.clear_enabled_cache!("per_spawn_resource_limits")
    cgroup_parent = Dir.mktmpdir("process-runner-cgroup")
    previous_env = ENV.to_h
    ENV["SYRUS_SPAWN_CGROUP_PARENT"] = cgroup_parent
    ENV["SYRUS_SPAWN_MEMORY_MAX_BYTES"] = "268435456"
    ENV["SYRUS_SPAWN_MEMORY_HIGH_BYTES"] = "201326592"
    ENV["SYRUS_SPAWN_MEMORY_SWAP_MAX_BYTES"] = "0"
    File.write(File.join(cgroup_parent, "cgroup.controllers"), "memory cpu io\n")
    allow(SpawnedProcessCgroup).to receive(:sleep)

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "agent"
    ).run

    process = SpawnedProcess.find(result.spawned_process_id)
    cgroup = process.resource_attribution.fetch("cgroup")
    expect(cgroup).to include(
      "state" => "applied",
      "memory_max_bytes" => 268_435_456,
      "memory_high_bytes" => 201_326_592,
      "memory_swap_max_bytes" => 0,
      "memory_oom_group" => true,
      "cleanup" => "removed"
    )
    expect(cgroup.fetch("path")).to match(/\Asyrus-spawned-process-#{process.id}-/)
    expect(Dir.glob(File.join(cgroup_parent, "syrus-spawned-process-*"))).to be_empty
  ensure
    ENV.replace(previous_env) if previous_env
    FileUtils.rm_rf(cgroup_parent) if cgroup_parent
    Feature.find_by(slug: "per_spawn_resource_limits")&.update!(enabled: false)
    Feature.clear_enabled_cache!("per_spawn_resource_limits")
  end

  it "samples cgroup exit counters after the subprocess is reaped even when stdio closes early" do
    skip "cgroup v2 enforcement is Linux-only" unless Etc.uname[:sysname] == "Linux"
    Feature.find_or_create_by!(slug: "per_spawn_resource_limits") do |feature|
      feature.category = "Operations"
      feature.name = "Per-spawn resource limits"
    end.update!(enabled: true)
    Feature.clear_enabled_cache!("per_spawn_resource_limits")
    cgroup_parent = Dir.mktmpdir("process-runner-cgroup")
    previous_env = ENV.to_h
    ENV["SYRUS_SPAWN_CGROUP_PARENT"] = cgroup_parent
    ENV["SYRUS_SPAWN_MEMORY_MAX_BYTES"] = "268435456"
    File.write(File.join(cgroup_parent, "cgroup.controllers"), "memory cpu io\n")

    runner_thread = Thread.new do
      described_class.new(
        env: {},
        command: [ ruby, "-e", "STDOUT.close; STDERR.close; sleep 0.4" ],
        mounts: described_class.mounts(@dir),
        network: "grader",
        timeout: 5,
        kind: "agent"
      ).run
    end

    cgroup_dir = nil
    Timeout.timeout(2) do
      loop do
        cgroup_dir = Dir.glob(File.join(cgroup_parent, "syrus-spawned-process-*")).first
        break if cgroup_dir

        sleep 0.01
      end
    end
    sleep 0.1
    File.write(File.join(cgroup_dir, "memory.events"), "oom_kill 1\n")

    result = runner_thread.value

    cgroup = SpawnedProcess.find(result.spawned_process_id).resource_attribution.fetch("cgroup")
    expect(cgroup.fetch("memory_events")).to include("oom_kill" => 1)
  ensure
    runner_thread&.kill if runner_thread&.alive?
    ENV.replace(previous_env) if previous_env
    FileUtils.rm_rf(cgroup_parent) if cgroup_parent
    Feature.find_by(slug: "per_spawn_resource_limits")&.update!(enabled: false)
    Feature.clear_enabled_cache!("per_spawn_resource_limits")
  end

  it "attributes the spawned process row to a chat session when given one" do
    chat_session = ChatSession.create!(user: Factories.user)
    turn_message = chat_session.messages.create!(role: "system", content: { "text" => "Wake up" })
    chat_session.begin_turn_for!(turn_message)

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "chat_prepare",
      chat_session: chat_session
    ).run

    expect(result).to be_success
    spawned_process = SpawnedProcess.order(:id).last
    expect(spawned_process.chat_session).to eq(chat_session)
    expect(spawned_process.resource_attribution).to include("chat_turn_message_id" => turn_message.id)
  end

  it "reports a chat_startup.process_spawn phase when a chat session is attributed and performance logging is enabled" do
    chat_session = ChatSession.create!(user: Factories.user)
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Feature.clear_enabled_cache!("performance_logging")
    Current.performance_logging_enabled = nil
    allow(PerformanceLogging).to receive(:enabled?).and_return(true)
    allow(PerformanceLogging).to receive(:slow_phase_threshold_ms).and_return(0.0)
    PerformanceLogging::Store.clear!

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "agent",
      chat_session: chat_session
    ).run

    expect(result).to be_success
    event = PerformanceLogging::Store.recent.find { |e| e["phase"] == "chat_startup.process_spawn" }
    expect(event["metadata"]).to include("kind" => "agent", "chat_session_id" => chat_session.id.to_s)
  ensure
    PerformanceLogging::Store.clear!
  end

  it "does not report a chat_startup.process_spawn phase for a spawn with no chat session" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Feature.clear_enabled_cache!("performance_logging")
    Current.performance_logging_enabled = nil
    allow(PerformanceLogging).to receive(:enabled?).and_return(true)
    allow(PerformanceLogging).to receive(:slow_phase_threshold_ms).and_return(0.0)
    PerformanceLogging::Store.clear!

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "grader"
    ).run

    expect(result).to be_success
    expect(PerformanceLogging::Store.recent.map { |e| e["phase"] }).not_to include("chat_startup.process_spawn")
  ensure
    PerformanceLogging::Store.clear!
  end

  it "attributes the spawned process row to an agent when given one" do
    agent = Agent.find_or_create_for!(Factories.run)

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "agent",
      agent: agent
    ).run

    expect(result).to be_success
    spawned_process = SpawnedProcess.order(:id).last
    expect(spawned_process.agent).to eq(agent)
  end

  describe "the workspace lock on a kernel that refuses flock" do
    # Regression: macOS refused the shared workspace lock's unlock with
    # ENOTSUP after the command had succeeded, and the raw Errno failed an
    # implement step that had already committed its work.
    let(:job) { Factories.job_record }
    let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial", state: "running") }

    def run_in_workflow
      described_class.new(
        env: {}, command: [ ruby, "-e", "exit 0" ], mounts: described_class.mounts(@dir),
        network: "grader", timeout: 5, kind: "grader", workflow: workflow
      ).run
    end

    it "returns the command's result when the unlock is refused" do
      lock_file = nil
      allow_any_instance_of(File).to receive(:flock).and_wrap_original do |original, mode|
        if mode == File::LOCK_UN && original.receiver.path.end_with?("#{workflow.id}.lock")
          lock_file = original.receiver
          raise Errno::ENOTSUP
        end

        original.call(mode)
      end

      expect(run_in_workflow).to be_success
      expect(lock_file).to be_closed
    end

    it "retries a refused shared lock and runs the command once it is granted" do
      refusals = 0
      allow_any_instance_of(ProcessRunner).to receive(:sleep)
      allow_any_instance_of(File).to receive(:flock).and_wrap_original do |original, mode|
        if mode == File::LOCK_SH && original.receiver.path.end_with?("#{workflow.id}.lock") && refusals.zero?
          refusals += 1
          raise Errno::ENOTSUP
        end

        original.call(mode)
      end

      expect(run_in_workflow).to be_success
      expect(refusals).to eq(1)
    end
  end

  it "keeps command span attribution distinct from spawned process attribution" do
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    step = Step.create!(workflow: workflow, kind: "grader", position: 0, state: "running")
    run = Run.create!(
      job: job,
      step: step,
      trigger_kind: "initial",
      agent_provider: "claude",
      state: "running",
      started_at: Time.current
    )
    span = nil

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "grader",
      run: run,
      workflow: workflow,
      on_spawned_process: ->(process) do
        span = CommandSpan.create!(
          job: job,
          workflow: workflow,
          step: step,
          run: run,
          spawned_process: process,
          sequence: 1,
          name: "rspec",
          command_excerpt: "bin/rspec",
          hostname: process.hostname,
          started_at: Time.current
        )
      end
    ).run

    process = SpawnedProcess.find(result.spawned_process_id)
    expect(process.resource_attribution).to include("method" => "linux_proc_process_group")
    expect(span.reload.resource_attribution).to include(
      "method" => "spawned_process_owned",
      "sample_count" => 0,
      "unavailable_reason" => "process-group resource attribution is owned by the spawned process"
    )
  end

  it "heartbeats a run while a silent spawned process is still alive" do
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    step = Step.create!(workflow: workflow, kind: "prepare", position: 0, state: "running")
    run = Run.create!(
      job: job,
      step: step,
      trigger_kind: "initial",
      agent_provider: "claude",
      state: "running",
      started_at: Time.current
    )

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "sleep 0.2" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "prepare",
      run: run,
      workflow: workflow
    ).run

    expect(result).to be_success
    expect(run.reload.last_heartbeat_at).to be_within(2.seconds).of(Time.current)
    expect(SpawnedProcess.find(result.spawned_process_id).last_chunk_at).to be_present
  end

  it "uses the shared run heartbeat throttle for process heartbeats" do
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    step = Step.create!(workflow: workflow, kind: "prepare", position: 0, state: "running")
    run = Run.create!(
      job: job,
      step: step,
      trigger_kind: "initial",
      agent_provider: "claude",
      state: "running",
      started_at: Time.zone.parse("2026-08-20T11:59:00Z"),
      last_heartbeat_at: nil
    )
    runner = described_class.new(env: {}, command: [ ruby, "-e", "exit 0" ], mounts: described_class.mounts(@dir), network: "grader", timeout: 5, run: run)

    runner.send(:heartbeat_run!, Time.zone.parse("2026-08-20T12:00:00Z"))
    runner.send(:heartbeat_run!, Time.zone.parse("2026-08-20T12:00:05Z"))

    expect(run.reload.last_heartbeat_at).to eq(Time.zone.parse("2026-08-20T12:00:00Z"))
  end

  it "updates run heartbeats even when spawned process heartbeats are throttled" do
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    step = Step.create!(workflow: workflow, kind: "prepare", position: 0, state: "running")
    run = Run.create!(
      job: job,
      step: step,
      trigger_kind: "initial",
      agent_provider: "claude",
      state: "running",
      started_at: Time.zone.parse("2026-08-20T11:59:00Z"),
      last_heartbeat_at: Time.zone.parse("2026-08-20T11:59:00Z")
    )
    process = SpawnedProcess.create!(
      kind: "agent",
      command: "agent",
      hostname: "worker-a",
      started_at: 2.minutes.ago,
      last_chunk_at: 5.seconds.ago
    )
    # Compare against the persisted value (not the pre-save in-memory Time)
    # so this assertion isn't sensitive to sub-microsecond float rounding
    # across the DB round-trip -- only whether heartbeat! left it untouched.
    process_last_chunk_at = process.reload.last_chunk_at
    runner = described_class.new(env: {}, command: [ ruby, "-e", "exit 0" ], mounts: described_class.mounts(@dir), network: "grader", timeout: 5, run: run)
    runner.instance_variable_set(:@spawned_process, process)

    runner.send(:heartbeat!)

    expect(run.reload.last_heartbeat_at).to be_within(2.seconds).of(Time.current)
    expect(process.reload.last_chunk_at).to be_within(0.001.seconds).of(process_last_chunk_at)
  end

  it "throttles spawned process resource attribution writes between liveness heartbeats" do
    process = SpawnedProcess.create!(
      kind: "agent",
      command: "agent",
      hostname: "worker-a",
      started_at: (ProcessRunner::SPAWNED_PROCESS_HEARTBEAT_INTERVAL_SECONDS + 120).seconds.ago,
      # Older than the liveness-heartbeat throttle on purpose: these two
      # examples are about the *resource attribution* throttle, and a
      # last_chunk_at inside the heartbeat window makes heartbeat! return before
      # it ever reaches that code. Expressed against the constant so tuning the
      # interval cannot silently neuter them again -- raising it to 120s is
      # exactly what broke these.
      last_chunk_at: (ProcessRunner::SPAWNED_PROCESS_HEARTBEAT_INTERVAL_SECONDS + 60).seconds.ago,
      resource_attribution: { "method" => "initial" }
    )
    sampler = double("sampler", sample!: nil, payload: { "method" => "sampled" })
    runner = described_class.new(env: {}, command: [ ruby, "-e", "exit 0" ], mounts: described_class.mounts(@dir), network: "grader", timeout: 5)
    runner.instance_variable_set(:@spawned_process, process)
    runner.instance_variable_set(:@resource_sampler, sampler)
    runner.instance_variable_set(:@last_resource_attribution_persisted_at, Time.current)

    runner.send(:heartbeat!)

    expect(sampler).not_to have_received(:sample!)
    expect(process.reload.last_chunk_at).to be_within(2.seconds).of(Time.current)
    expect(process.resource_attribution).to eq("method" => "initial")
  end

  it "refreshes spawned process resource attribution once the throttle window elapses" do
    process = SpawnedProcess.create!(
      kind: "agent",
      command: "agent",
      hostname: "worker-a",
      started_at: (ProcessRunner::SPAWNED_PROCESS_HEARTBEAT_INTERVAL_SECONDS + 120).seconds.ago,
      # Older than the liveness-heartbeat throttle on purpose: these two
      # examples are about the *resource attribution* throttle, and a
      # last_chunk_at inside the heartbeat window makes heartbeat! return before
      # it ever reaches that code. Expressed against the constant so tuning the
      # interval cannot silently neuter them again -- raising it to 120s is
      # exactly what broke these.
      last_chunk_at: (ProcessRunner::SPAWNED_PROCESS_HEARTBEAT_INTERVAL_SECONDS + 60).seconds.ago,
      resource_attribution: { "method" => "initial" }
    )
    sampler = double("sampler", sample!: nil, payload: { "method" => "sampled" })
    runner = described_class.new(env: {}, command: [ ruby, "-e", "exit 0" ], mounts: described_class.mounts(@dir), network: "grader", timeout: 5)
    runner.instance_variable_set(:@spawned_process, process)
    runner.instance_variable_set(:@resource_sampler, sampler)
    runner.instance_variable_set(
      :@last_resource_attribution_persisted_at,
      (ProcessRunner::RESOURCE_ATTRIBUTION_UPDATE_INTERVAL_SECONDS + 1).seconds.ago
    )

    runner.send(:heartbeat!)

    expect(sampler).to have_received(:sample!)
    expect(process.reload.resource_attribution).to eq("method" => "sampled")
  end

  it "reconciles a stopped chat turn when the process exits before output" do
    user = Factories.user(claude_oauth_token: "oat-test")
    chat = ChatSession.create!(user: user, workspace_path: @dir, stop_requested_at: Time.current)
    chat.messages.create!(role: "user", content: { "text" => "Stop before output" })

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "agent"
    ).run

    expect(result).to be_success
    expect(chat.reload.stop_requested_at).to be_nil
    expect(chat).not_to be_turn_in_flight
    expect(chat.messages.order(:created_at).pluck(:role, :content)).to include(
      [ "system", { "text" => "Cancelled by operator." } ]
    )
  end

  it "records truncated command strings without splitting UTF-8 characters" do
    prefix = [ ruby, "-e", "exit 0", "" ].join(" ")
    filler = "a" * (4095 - prefix.bytesize)

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0", "#{filler}€tail" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "agent"
    ).run

    process = SpawnedProcess.order(:id).last
    expect(result).to be_success
    expect(process.command.bytesize).to be <= 4096
    expect(process.command).to be_valid_encoding
  end

  it "redacts GitHub credentials before storing spawned process commands" do
    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      kind: "git",
      display_command: "git clone https://x-access-token:ghp_storesecret@github.com/acme/widgets.git"
    ).run

    process = SpawnedProcess.find(result.spawned_process_id)
    expect(process.command).to eq("git clone https://x-access-token:[REDACTED]@github.com/acme/widgets.git")
    expect(process.command).not_to include("ghp_storesecret")
    expect(process.command).not_to include("x-access-token:ghp_")
  end

  describe "workspace lock release" do
    let(:workflow) { Workflow.create!(job: Factories.job_record, trigger_kind: "initial", state: "running") }
    let(:runner) do
      described_class.new(env: {}, command: [ ruby, "-e", "exit 0" ], mounts: described_class.mounts(@dir),
        network: "grader", timeout: 5, workflow: workflow)
    end

    before do
      path = Pathname.new(@dir).join("workspace.lock")
      allow(WorkflowWorkspace).to receive(:lock_path_for).with(workflow).and_return(path)
      allow_any_instance_of(File).to receive(:close).and_wrap_original do |close|
        sentinel = close.receiver.path == path.to_s
        close.call
        raise Errno::EBADF if sentinel
      end
    end

    it "preserves the result when closing the unlocked sentinel reports a bad descriptor" do
      expect(runner.send(:with_workspace_lock) { :completed }).to eq(:completed)
    end

    it "preserves a subprocess error when close also fails" do
      expect { runner.send(:with_workspace_lock) { raise "command failed" } }.to raise_error("command failed")
    end
  end

  it "holds a shared workspace flock for the subprocess's lifetime, blocking a concurrent exclusive lock" do
    # Mirrors WorkflowWorkspace.cleanup_for's non-blocking exclusive flock
    # check: while this subprocess is alive, cleanup must not be able to
    # acquire the lock and delete the workspace out from under it.
    data_root = Dir.mktmpdir("process-runner-workspace")
    ENV["SYRUS_DATA_ROOT"] = data_root
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    lock_path = WorkflowWorkspace.lock_path_for(workflow)

    runner_thread = Thread.new do
      described_class.new(
        env: {},
        command: [ ruby, "-e", "sleep 0.5" ],
        mounts: described_class.mounts(@dir),
        network: "grader",
        timeout: 5,
        workflow: workflow
      ).run
    end

    probe = nil
    Timeout.timeout(5) do
      loop do
        if lock_path.exist?
          candidate = File.open(lock_path, File::CREAT | File::RDWR)
          if candidate.flock(File::LOCK_EX | File::LOCK_NB) == false
            probe = candidate
            break
          end
          candidate.flock(File::LOCK_UN)
          candidate.close
        end
        sleep 0.01
      end
    end
    probe.close

    runner_thread.join

    probe = File.open(lock_path, File::CREAT | File::RDWR)
    expect(probe.flock(File::LOCK_EX | File::LOCK_NB)).to eq(0)
    probe.flock(File::LOCK_UN)
    probe.close
  ensure
    ENV.delete("SYRUS_DATA_ROOT")
    FileUtils.rm_rf(data_root) if data_root
  end

  it "derives the workflow lock from a workflow-scoped chdir when workflow is not supplied" do
    data_root = Dir.mktmpdir("process-runner-workspace")
    ENV["SYRUS_DATA_ROOT"] = data_root
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    workspace_path = WorkflowWorkspace.path_for(workflow)
    FileUtils.mkdir_p(workspace_path.join("nested").to_s)
    lock_path = WorkflowWorkspace.lock_path_for(workflow)

    runner_thread = Thread.new do
      described_class.new(
        env: {},
        command: [ ruby, "-e", "sleep 0.5" ],
        mounts: described_class.mounts(workspace_path.join("nested")),
        network: "grader",
        timeout: 5
      ).run
    end

    probe = nil
    Timeout.timeout(5) do
      loop do
        if lock_path.dirname.directory?
          candidate = File.open(lock_path, File::CREAT | File::RDWR)
          if candidate.flock(File::LOCK_EX | File::LOCK_NB) == false
            probe = candidate
            break
          end
          candidate.close
        end
        runner_thread.value unless runner_thread.alive?
        sleep 0.01
      end
    end

    expect(probe).to be_present
    probe.close

    runner_thread.join
  ensure
    runner_thread&.join
    ENV.delete("SYRUS_DATA_ROOT")
    FileUtils.rm_rf(data_root) if data_root
  end

  it "raises when a workflow-scoped chdir disagrees with the supplied workflow" do
    data_root = Dir.mktmpdir("process-runner-workspace")
    ENV["SYRUS_DATA_ROOT"] = data_root
    job = Factories.job_record
    first = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    second = Workflow.create!(job: job, trigger_kind: "retry", state: "running")
    FileUtils.mkdir_p(WorkflowWorkspace.path_for(first).to_s)

    expect do
      described_class.new(
        env: {},
        command: [ ruby, "-e", "exit 0" ],
        mounts: described_class.mounts(WorkflowWorkspace.path_for(first)),
      network: "grader",
        timeout: 5,
        workflow: second
      )
    end.to raise_error(ProcessRunner::WorkspaceAttributionError, /inside Workflow ##{first.id}/)
  ensure
    ENV.delete("SYRUS_DATA_ROOT")
    FileUtils.rm_rf(data_root) if data_root
  end

  it "does not touch any lock file when no workflow is given" do
    expect(WorkflowWorkspace).not_to receive(:lock_path_for)

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5
    ).run

    expect(result).to be_success
    expect(Dir.children(@dir)).to eq([])
  end

  it "kills the subprocess when silent_timeout elapses with no output" do
    # The subprocess prints once and then sleeps — past silent_timeout
    # with no further output, ProcessRunner must terminate it and
    # surface silent_timed_out so the agent caller can fail the Run
    # quickly instead of holding its SolidQueue claim open.
    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "STDOUT.sync = true; puts 'starting'; sleep 10" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 30,
      silent_timeout: 0.5,
      kill_grace_seconds: 0
    ).run

    expect(result).to be_silent_timed_out
    expect(result).not_to be_timed_out
    expect(result).not_to be_success
    expect(result.exit_status).to be_nil
    expect(result.duration_s).to be < 5
  end

  it "terminates the process group when the silent timeout elapses" do
    marker = File.join(@dir, "silent-child.pid")
    terminated = File.join(@dir, "silent-child.terminated")
    child_command = <<~RUBY
      trap('TERM') { File.write(#{terminated.inspect}, 'yes'); exit! }
      File.write(#{marker.inspect}, Process.pid.to_s)
      STDOUT.sync = true
      puts "ready"
      sleep 120
    RUBY
    command = <<~RUBY
      Process.spawn(
        #{ruby.inspect}, "-e",
        #{child_command.inspect}
      )
      sleep 120
    RUBY
    result = described_class.new(
      env: {}, command: [ ruby, "-e", command ],
      mounts: described_class.mounts(@dir), network: "grader",
      timeout: 30, silent_timeout: 2, kill_grace_seconds: 0.5
    ).run

    expect(result).to be_silent_timed_out
    expect(Integer(File.read(marker))).to be_positive
    Timeout.timeout(5) do
      sleep 0.01 until File.exist?(terminated)
    end
    expect(File.read(terminated)).to eq("yes")
  end

  it "counts changing out-of-band activity as output for the silent timeout" do
    activity = 0

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "sleep 0.8" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      silent_timeout: 0.3,
      kill_grace_seconds: 0,
      activity_probe: -> { activity += 1 }
    ).run

    expect(result).to be_success
    expect(result).not_to be_silent_timed_out
  end

  it "silently times out when the configured activity probe does not change" do
    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "sleep 10" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      silent_timeout: 0.3,
      kill_grace_seconds: 0,
      activity_probe: -> { Time.at(1) }
    ).run

    expect(result).to be_silent_timed_out
    expect(result).not_to be_timed_out
  end

  it "silently times out when the configured activity probe fails" do
    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "sleep 10" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      silent_timeout: 0.3,
      kill_grace_seconds: 0,
      activity_probe: -> { raise Errno::ENOENT }
    ).run

    expect(result).to be_silent_timed_out
    expect(result).not_to be_timed_out
  end

  it "detects a parent that exits while a child holds the stdout pipe open" do
    # Reproduces today's edge case: the agent process exits but a
    # child it spawned inherits the stdout fd and keeps the pipe
    # alive, so the Ruby reader never sees EOF. ProcessRunner's
    # aliveness probe (`Process.kill 0, parent_pid`) detects the
    # parent's death directly and terminates the process group.
    skip "bash not available" unless system("which bash >/dev/null 2>&1")

    result = described_class.new(
      env: {},
      command: [ "bash", "-c", "sleep 10 & disown; exit 0" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 30,
      silent_timeout: nil,
      kill_grace_seconds: 0
    ).run

    # Without the aliveness probe, the run would hang at least 10s
    # waiting for the disowned child's pipe to close. With the probe,
    # it completes in well under a second.
    expect(result).to be_success
    expect(result).not_to be_aliveness_failed
    expect(result.exit_status).to eq(0)
    expect(result.duration_s).to be < 3
  end

  it "does not kill a process that keeps producing output within silent_timeout" do
    # The subprocess prints every 100ms for 0.8 seconds, well under
    # silent_timeout once the Ruby child has booted. Keep enough
    # startup headroom for full-suite load so this spec measures
    # output cadence, not interpreter startup time.
    script = <<~RUBY
      STDOUT.sync = true
      8.times do
        puts 'tick'
        sleep 0.1
      end
    RUBY
    result = described_class.new(
      env: {},
      command: [ ruby, "-e", script ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 30,
      silent_timeout: 2
    ).run

    expect(result).to be_success
    expect(result).not_to be_silent_timed_out
  end

  it "builds forwarded env from an allowlist plus explicit extras" do
    saved = ENV.to_h
    ENV.replace("HOME" => "/tmp/home", "RAILS_MASTER_KEY" => "secret")

    env = described_class.forwarded_env(%w[HOME], extra: { "TOKEN" => "x", "EMPTY" => nil })

    expect(env).to eq("HOME" => "/tmp/home", "TOKEN" => "x")
  ensure
    ENV.replace(saved)
  end

  it "delivers stdin_data to the child" do
    lines = []
    result = described_class.new(
      env: {},
      command: [ ruby, "-e", "print STDIN.read.bytesize" ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      stdin_data: "hello stdin",
      on_output_line: ->(line) { lines << line }
    ).run

    expect(result).to be_success
    expect(lines.join).to eq("hello stdin".bytesize.to_s)
  end

  it "delivers an initial stdin byte before a slow-scheduled writer thread can run" do
    prompt = "x" * (described_class::SYNC_STDIN_BYTES + 1)
    lines = []
    original_thread_new = Thread.method(:new)

    allow(Thread).to receive(:new).and_wrap_original do |_original, *args, &block|
      if args.first == prompt.byteslice(described_class::SYNC_STDIN_BYTES..)
        original_thread_new.call(*args) do |*thread_args|
          sleep 0.3
          block.call(*thread_args)
        end
      else
        original_thread_new.call(*args, &block)
      end
    end

    script = <<~RUBY
      ready, = IO.select([ STDIN ], nil, nil, 0.1)
      unless ready
        warn "Warning: no stdin data received in 0.1s, proceeding without it."
        exit 7
      end

      print STDIN.read.bytesize
    RUBY

    result = described_class.new(
      env: {},
      command: [ ruby, "-e", script ],
      mounts: described_class.mounts(@dir),
      network: "grader",
      timeout: 5,
      stdin_data: prompt,
      on_output_line: ->(line) { lines << line }
    ).run

    expect(result).to be_success
    expect(lines.join).to eq(prompt.bytesize.to_s)
  end

  it "records stdin_not_consumed when a failing child closes stdin before taking the payload" do
    payload = "x" * (3 * 1024 * 1024)
    result = described_class.new(
      env: {}, command: [ ruby, "-e", "STDIN.close; sleep 0.3; exit 1" ],
      mounts: described_class.mounts(@dir), network: "grader", timeout: 5,
      stdin_data: payload, kind: "grader"
    ).run

    expect(SpawnedProcess.find(result.spawned_process_id).outcome).to eq("stdin_not_consumed")
  end

  it "records stdin_not_consumed even when the child printed its own stdin complaint" do
    payload = "x" * (3 * 1024 * 1024)
    result = described_class.new(
      env: {}, command: [ ruby, "-e", "STDIN.close; puts 'Warning: no stdin data received'; $stdout.flush; sleep 0.3; exit 1" ],
      mounts: described_class.mounts(@dir), network: "grader", timeout: 5,
      stdin_data: payload, kind: "grader"
    ).run

    expect(SpawnedProcess.find(result.spawned_process_id).outcome).to eq("stdin_not_consumed")
  end

  it "keeps a plain failure as failed when stdin was fully delivered" do
    result = described_class.new(
      env: {}, command: [ ruby, "-e", "STDIN.read; exit 1" ],
      mounts: described_class.mounts(@dir), network: "grader", timeout: 5,
      stdin_data: "hello", kind: "grader"
    ).run

    expect(SpawnedProcess.find(result.spawned_process_id).outcome).to eq("failed")
  end

  it "does not deadlock when a large stdin payload is written while the child streams output" do
    # The payload (2 MiB) far exceeds the ~64 KiB stdin pipe buffer, and the
    # child echoes every line back — so a synchronous stdin write would wedge
    # (we block writing stdin; child blocks writing stdout nobody reads yet).
    # The concurrent writer thread must prevent that.
    big = "x" * (2 * 1024 * 1024)
    script = 'n = 0; STDIN.each_line { |l| n += l.bytesize }; STDOUT.puts n'
    total_bytes = nil

    result = Timeout.timeout(20) do
      described_class.new(
        env: {},
        command: [ ruby, "-e", script ],
        mounts: described_class.mounts(@dir),
        network: "grader",
        timeout: 15,
        stdin_data: big + "\n",
        on_output_line: ->(line) { total_bytes = line.to_i }
      ).run
    end

    expect(result).to be_success
    expect(total_bytes).to eq(big.bytesize + 1)
  end

  def run_command(*command)
    described_class.new(env: {}, command: command, mounts: described_class.mounts(@dir), network: "grader", timeout: 5).run
  end

  def ruby
    RbConfig.ruby
  end
end
