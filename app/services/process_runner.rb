require "open3"
require "socket"
require "ipaddr"
require "fileutils"
require "pathname"
require "tempfile"
require "tmpdir"

# Small shared wrapper for subprocess lifetime management. Callers still own
# command construction and output parsing; this class owns the boring parts:
# scrubbed env, process-group spawning, timeout/stop handling, streaming,
# SpawnedProcess registration + heartbeats + the operator kill switch, and
# a common result shape.
class ProcessRunner
  class_attribute :backend, default: Execution::Router.new
  AUTHORIZATION_CHECKPOINT_POLL_INTERVAL_SECONDS = 1

  # Output collected by #capture. Buffers are capped independently so a noisy
  # child cannot grow the worker heap without bound; callers can distinguish a
  # complete value from its retained prefix through the truncation flags.
  CaptureResult = Data.define(:result, :stdout, :stderr, :stdout_truncated, :stderr_truncated) do
    def success? = result.success?
  end

  PipelineResult = Data.define(:results, :output) do
    def success? = results.all?(&:success?)
    def exit_status = results.last&.exit_status
  end

  class BoundedBuffer
    attr_reader :value

    def initialize(limit)
      @limit = Integer(limit)
      raise ArgumentError, "capture limit must be positive" unless @limit.positive?

      @value = +""
      @truncated = false
    end

    def <<(chunk)
      remaining = @limit - @value.bytesize
      @value << chunk.byteslice(0, remaining) if remaining.positive?
      @truncated ||= chunk.bytesize > remaining
      self
    end

    def truncated? = @truncated

    # An abandoned drain leaves a real but incomplete capture. Callers decide
    # what a partial stream is worth; they cannot decide it if it looks whole.
    def truncate!
      @truncated = true
      self
    end
  end

  # A background process remains a normal ProcessRunner invocation: it gets
  # the same DB registration, attribution, heartbeat, cancellation, cleanup,
  # and final outcome. The handle is durable because its identity is the
  # SpawnedProcess row, while an in-process handle can additionally join the
  # owner thread and return the precise Result.
  class BackgroundHandle
    attr_reader :spawned_process_id

    def initialize(spawned_process_id:, thread: nil)
      @spawned_process_id = spawned_process_id
      @thread = thread
    end

    def self.find(spawned_process_id)
      new(spawned_process_id: spawned_process_id)
    end

    def spawned_process = SpawnedProcess.find(spawned_process_id)

    # Callers which need to publish a background process (for example a
    # preview registry) should obtain its identifiers from the managed handle,
    # never by reaching around ProcessRunner's spawn path.
    def pid = spawned_process.pid
    def pgid = spawned_process.pgid

    def finished?
      spawned_process.finished_at.present?
    end

    def cancel!(user: nil)
      process = spawned_process
      process.request_kill!(user: user) unless process.finished?
      ProcessRunner.terminate_durable_process(process) unless @thread
      self
    end

    def alive?
      ProcessRunner.durable_process_alive?(spawned_process)
    end

    def finalize(timeout: nil)
      if @thread
        joined = timeout ? @thread.join(timeout) : @thread.join
        return nil unless joined
        raise @thread[:process_runner_error] if @thread[:process_runner_error]
        return @thread[:process_runner_result]
      end

      process = spawned_process
      if timeout && !process.finished_at
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        until process.reload.finished_at || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          sleep 0.05
        end
      end
      return nil unless process.finished_at

      ProcessRunner.result_from_spawned_process(process)
    end
  end

  # Durable handles may be reconstructed after their original runner thread
  # disappeared. A PID alone is not enough to signal safely because the OS can
  # reuse it. Persist and verify the Linux boot id plus /proc start time and
  # process group before an ownerless handle sends a local signal.
  class ProcessIdentity
    BOOT_ID_PATH = "/proc/sys/kernel/random/boot_id"

    def self.capture(pid, pgid: nil)
      stat = read_stat(pid)
      return unless stat

      {
        "boot_id" => File.read(BOOT_ID_PATH).strip,
        "start_time_ticks" => stat.fetch(:start_time_ticks),
        "pgid" => pgid || stat.fetch(:pgid)
      }
    rescue Errno::ENOENT, Errno::EACCES
      nil
    end

    def self.matches?(pid, identity)
      return false if pid.blank? || identity.blank?
      return false unless File.read(BOOT_ID_PATH).strip == identity["boot_id"]

      stat = read_stat(pid)
      stat && stat.fetch(:start_time_ticks) == identity["start_time_ticks"].to_i &&
        stat.fetch(:pgid) == identity["pgid"].to_i
    rescue Errno::ENOENT, Errno::EACCES
      false
    end

    def self.read_stat(pid)
      raw = File.read("/proc/#{Integer(pid)}/stat")
      fields = raw[(raw.rindex(")") + 2)..].split
      { pgid: Integer(fields[2]), start_time_ticks: Integer(fields[19]) }
    rescue ArgumentError, TypeError
      nil
    end
    private_class_method :read_stat
  end

  class WorkspaceAttributionError < StandardError; end
  class MountAssertionError < StandardError; end
  class NetworkAssertionError < StandardError; end
  class OutputLineTooLongError < StandardError; end

  Result = Data.define(
    :exit_status, :timed_out, :stopped, :silent_timed_out, :operator_killed,
    :aliveness_failed, :duration_s, :spawned_process_id
  ) do
    def success?
      !timed_out && !stopped && !silent_timed_out && !operator_killed && !aliveness_failed && exit_status == 0
    end
    def timed_out? = timed_out
    def stopped? = stopped
    def silent_timed_out? = silent_timed_out
    def operator_killed? = operator_killed
    def aliveness_failed? = aliveness_failed
  end

  TERM_GRACE_SECONDS = 5
  READ_CHUNK_BYTES = 16 * 1024
  # Only ever spent after the child has exited, draining what it already wrote.
  CAPTURE_DRAIN_GRACE_SECONDS = 5
  MAX_OUTPUT_LINE_BYTES = 1.megabyte
  KILL_POLL_INTERVAL_SECONDS = 5
  SPAWNED_PROCESS_HEARTBEAT_INTERVAL_SECONDS = 120
  SYNC_STDIN_BYTES = 32 * 1024
  # Live process resource samples are useful for the admin UI, but the JSON
  # update is a hot write on long-running agent/grader processes. Persist
  # sparingly while running; finalization always writes the final attribution.
  RESOURCE_ATTRIBUTION_UPDATE_INTERVAL_SECONDS = 5 * 60

  class << self
    def durable_process_alive?(process)
      return false unless process.hostname == Socket.gethostname

      ProcessIdentity.matches?(process.pid, process.resource_attribution["process_identity"])
    end

    def terminate_durable_process(process, grace_seconds: TERM_GRACE_SECONDS)
      return false unless durable_process_alive?(process)
      pgid = process.pgid || process.resource_attribution.dig("process_identity", "pgid")
      return false unless pgid.present? && pgid.to_i == process.pid.to_i

      Process.kill("TERM", -pgid.to_i)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + grace_seconds
      while durable_process_alive?(process) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        sleep 0.05
      end
      Process.kill("KILL", -pgid.to_i) if durable_process_alive?(process)
      true
    rescue Errno::ESRCH, Errno::EPERM
      false
    end
  end

  Mount = Data.define(:host_path, :mount_path) do
    def initialize(host_path:, mount_path: nil)
      host = Pathname.new(host_path.to_s).expand_path
      super(host_path: host.to_s, mount_path: (mount_path || host).to_s)
    end

    def include?(path)
      path = Pathname.new(path.to_s).expand_path
      root = Pathname.new(host_path).expand_path
      relative = path.relative_path_from(root).to_s
      relative == "." || !relative.start_with?("../")
    rescue ArgumentError
      false
    end

    def to_h
      { host_path: host_path, mount_path: mount_path }
    end
  end

  Mounts = Data.define(:workdir, :read_write, :read_only, :artifacts) do
    def initialize(workdir:, read_write:, read_only: [], artifacts: nil)
      workdir_path = Pathname.new(workdir.to_s).expand_path.to_s
      rw = Array(read_write).map { |mount| ProcessRunner.normalize_mount(mount) }
      ro = Array(read_only).map { |mount| ProcessRunner.normalize_mount(mount) }
      artifact_mount = artifacts ? ProcessRunner.normalize_mount(artifacts) : nil
      super(workdir: workdir_path, read_write: rw, read_only: ro, artifacts: artifact_mount)
    end

    def writable_mounts
      [ *read_write, artifacts ].compact
    end

    def declared_mounts
      [ *read_write, *read_only, artifacts ].compact
    end

    def writable?(path)
      writable_mounts.any? { |mount| mount.include?(path) }
    end

    def read_only?(path)
      read_only.any? { |mount| mount.include?(path) }
    end

    def declared?(path)
      declared_mounts.any? { |mount| mount.include?(path) }
    end

    def to_h
      {
        workdir: workdir,
        read_write: read_write.map(&:to_h),
        read_only: read_only.map(&:to_h),
        artifacts: artifacts&.to_h
      }.compact
    end
  end

  MountAccess = Data.define(:path, :mode) do
    def write?
      mode == :write
    end
  end

  NetworkAccess = Data.define(:address, :port, :family) do
    LOOPBACK_V4 = IPAddr.new("127.0.0.0/8")
    LOOPBACK_V6 = IPAddr.new("::1")

    def loopback?
      return true if address.to_s == "localhost"

      ip = IPAddr.new(address)
      LOOPBACK_V4.include?(ip) || LOOPBACK_V6.include?(ip)
    rescue IPAddr::InvalidAddressError
      false
    end
  end

  module NetworkProfile
    class Base
      attr_reader :name

      def initialize(name)
        @name = name
      end

      def network_access_violation(_access)
        nil
      end
    end

    class Grader < Base
      def initialize = super("grader")

      def network_access_violation(access)
        return nil if access.loopback?

        "non-local egress to #{access.address}#{":#{access.port}" if access.port}"
      end
    end

    class Prepare < Base
      def initialize = super("prepare")
    end

    class Agent < Base
      def initialize = super("agent")
    end

    class GitFetch < Base
      def initialize = super("git_fetch")
    end

    PROFILES = {
      "grader" => Grader.new,
      "prepare" => Prepare.new,
      "agent" => Agent.new,
      "git_fetch" => GitFetch.new
    }.freeze

    def self.for(value)
      PROFILES.fetch(value.to_s) do
        raise ArgumentError, "unknown ProcessRunner network profile #{value.inspect}; expected #{PROFILES.keys.join(', ')}"
      end
    end
  end

  class MountTraceParser
    DESTINATION_WRITE_SYSCALLS = %w[
      link linkat rename renameat renameat2 symlink symlinkat
    ].freeze
    ALL_PATH_WRITE_SYSCALLS = %w[
      rename renameat renameat2
    ].freeze
    WRITE_SYSCALLS = %w[
      creat mkdir mkdirat mknod mknodat open openat openat2 rename renameat
      renameat2 rmdir symlink symlinkat link linkat unlink unlinkat truncate
      ftruncate chmod fchmodat chown fchownat lchown utime utimes utimensat
    ].freeze
    READ_SYSCALLS = %w[
      access faccessat faccessat2 stat statx lstat newfstatat readlink
      readlinkat execve
    ].freeze
    PATH_ARGUMENT_SYSCALLS = (WRITE_SYSCALLS + READ_SYSCALLS + %w[chdir]).uniq.freeze

    def initialize(trace_path, initial_cwd:)
      @trace_path = trace_path
      @initial_cwd = Pathname.new(initial_cwd.to_s).expand_path.to_s
      @cwd_by_pid = Hash.new(@initial_cwd)
    end

    def accesses
      return [] unless File.exist?(@trace_path)

      File.readlines(@trace_path, chomp: true).flat_map { |line| accesses_for(line) }
    end

    private

    def accesses_for(line)
      pid, syscall, args, success = parse_line(line)
      return [] unless success
      return [] unless PATH_ARGUMENT_SYSCALLS.include?(syscall)

      paths = path_args(args)
      return [] if paths.empty?

      if syscall == "chdir"
        record_chdir(pid, absolute_path(paths.first, cwd: @cwd_by_pid[pid]))
        return []
      end

      paths.each_with_index.map do |path, index|
        MountAccess.new(
          path: absolute_path(path, cwd: @cwd_by_pid[pid]),
          mode: access_mode(syscall, args, index, paths.length)
        )
      end
    end

    def parse_line(line)
      text = line.to_s
      pid = text[/\A\d+/]&.to_i
      text = text.sub(/\A\d+\s+/, "")
      match = text.match(/\A(?<syscall>\w+)\((?<args>.*)\)\s+=\s+(?<result>-?\d+|0x[0-9a-f]+|\?)/)
      return [ pid || 0, nil, nil, false ] unless match

      result = match[:result]
      success = result == "?" || result.to_i >= 0
      [ pid || 0, match[:syscall], match[:args], success ]
    end

    def path_args(args)
      args.to_s.scan(/"((?:\\.|[^"\\])*)"/).flatten.reject { |path| path == "." || path == ".." }
    end

    def absolute_path(path, cwd:)
      decoded = path.to_s.gsub(/\\x([0-9a-fA-F]{2})/) { Regexp.last_match(1).hex.chr }
      pathname = Pathname.new(decoded)
      pathname = Pathname.new(cwd).join(pathname) unless pathname.absolute?
      pathname.cleanpath.to_s
    end

    def record_chdir(pid, path)
      @cwd_by_pid[pid] = path
    end

    def access_mode(syscall, args, index, path_count)
      return :write if ALL_PATH_WRITE_SYSCALLS.include?(syscall)
      return index == path_count - 1 ? :write : :read if DESTINATION_WRITE_SYSCALLS.include?(syscall)
      write_access?(syscall, args) ? :write : :read
    end

    def write_access?(syscall, args)
      return true if WRITE_SYSCALLS.include?(syscall) && syscall != "open" && syscall != "openat" && syscall != "openat2"

      args.to_s.match?(/\b(O_WRONLY|O_RDWR|O_CREAT|O_TRUNC|O_APPEND)\b/)
    end
  end

  class NetworkTraceParser
    def initialize(trace_path)
      @trace_path = trace_path
    end

    def accesses
      return [] unless File.exist?(@trace_path)

      File.readlines(@trace_path, chomp: true).filter_map { |line| access_for(line) }
    end

    private

    def access_for(line)
      return nil unless line.match?(/\bconnect\(/)

      address = ipv4_address(line) || ipv6_address(line) || localhost_address(line)
      return nil unless address

      NetworkAccess.new(address: address, port: port(line), family: family(line))
    end

    def ipv4_address(line)
      line[/inet_addr\("([^"]+)"\)/, 1]
    end

    def ipv6_address(line)
      line[/inet_pton\(AF_INET6,\s*"([^"]+)"/, 1]
    end

    def localhost_address(line)
      "localhost" if line.include?("AF_UNIX")
    end

    def port(line)
      raw = line[/sin6?_port=htons\((\d+)\)/, 1]
      raw&.to_i
    end

    def family(line)
      line[/sa_family=(AF_[A-Z0-9_]+)/, 1]
    end
  end

  def self.forwarded_env(keys, extra: {})
    ENV.slice(*keys).merge(extra.compact)
  end

  def self.mounts(workdir, read_write: nil, read_only: [], artifacts: nil)
    Mounts.new(workdir: workdir, read_write: read_write || workdir, read_only: read_only, artifacts: artifacts)
  end

  def self.agent_mounts(workdir, agent_home)
    mounts(workdir, read_write: [ workdir, agent_home ])
  end

  # Where a version/capability probe runs.
  #
  # `#capture` puts its named pipes in a temporary directory under the
  # runner's workdir, so the workdir has to be writable. `Dir.pwd` is not: in
  # the deployed image it is the application root, owned by root and copied in
  # read-only, so every probe mounted there died on `Errno::EACCES` creating
  # its pipe directory. A probe has no workspace of its own and no reason to
  # write into the application root, so it gets a directory under the worker's
  # data root -- the volume the worker already writes everything else to.
  PROBE_SCRATCH_DIR = "runtime-probes".freeze

  def self.probe_mounts
    mounts(probe_workdir.to_s)
  end

  def self.probe_workdir
    dir = WorkflowWorkspace.data_root.join(PROBE_SCRATCH_DIR)
    FileUtils.mkdir_p(dir)
    dir
  rescue SystemCallError
    # A probe that cannot get a scratch directory should report "tool
    # unavailable" through its own capture, not raise out of whatever asked.
    Pathname.new(Dir.tmpdir)
  end

  def self.normalize_mounts(value)
    return value if value.is_a?(Mounts)

    hash = value.to_h
    Mounts.new(
      workdir: hash[:workdir] || hash["workdir"],
      read_write: hash[:read_write] || hash["read_write"],
      read_only: hash[:read_only] || hash["read_only"] || [],
      artifacts: hash[:artifacts] || hash["artifacts"]
    )
  end

  def self.normalize_mount(value)
    return value if value.is_a?(Mount)

    if value.respond_to?(:to_h)
      hash = value.to_h
      host_path = hash[:host_path] || hash["host_path"]
      mount_path = hash[:mount_path] || hash["mount_path"]
      return Mount.new(host_path: host_path, mount_path: mount_path)
    end

    Mount.new(host_path: value)
  end

  def self.result_from_spawned_process(process)
    outcome = process.outcome
    Result.new(
      exit_status: process.exit_status,
      timed_out: outcome == "timed_out",
      stopped: outcome == "stopped",
      silent_timed_out: outcome == "silent_timed_out",
      operator_killed: outcome == "operator_killed",
      aliveness_failed: outcome == "aliveness_failed",
      duration_s: process.duration_s,
      spawned_process_id: process.id
    )
  end

  # Build a real OS pipeline out of ordinary ProcessRunner children. Named
  # pipes let every command keep its own lifecycle record and process group;
  # starting consumers first also makes partial producer-spawn failures close
  # cleanly instead of leaving an unaccounted child behind.
  # Named pipe directories left behind by a hard kill.
  #
  # mktmpdir removes its directory on normal exit, but SIGKILL -- a killed test
  # run, an OOM, a crashed worker -- skips that and leaves the directory with
  # its FIFOs sitting in the working tree. A stray FIFO is not inert: anything
  # that walks the tree and opens it blocks forever, at zero CPU, with no
  # error. Tailwind's source detection and `docker build`'s context transfer
  # both did exactly that, and the resulting hangs read as network or
  # emulation faults rather than as a leftover pipe. git compounds it by
  # ignoring non-regular files entirely, so the debris never appears in
  # `git status`, not even as untracked.
  #
  # The directory has to live under the mounted workdir so a sandboxed child
  # can reach it, so it cannot simply be moved somewhere ignored. Instead each
  # invocation collects the previous one's debris. Two hours is well past the
  # longest capture timeout in this codebase (30 minutes), so a live
  # invocation's directory is never a candidate.
  STALE_PIPE_DIR_PREFIXES = %w[ process-runner-capture process-runner-pipeline ].freeze
  STALE_PIPE_DIR_AGE = 2.hours

  def self.sweep_stale_pipe_dirs(root)
    return if root.to_s.empty?

    cutoff = Time.now - STALE_PIPE_DIR_AGE
    STALE_PIPE_DIR_PREFIXES.each do |prefix|
      Dir.glob(File.join(root.to_s, "#{prefix}*")).each do |path|
        next unless File.directory?(path)
        next if File.mtime(path) > cutoff

        FileUtils.rm_rf(path)
      end
    end
  rescue StandardError => e
    # Debris collection must never fail the command it is clearing the way for.
    Rails.logger.warn("[ProcessRunner] stale pipe-dir sweep failed for #{root}: #{e.class}: #{e.message}") if defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger
  end

  def self.pipeline(commands:, output_limit: 1.megabyte, **options)
    raise ArgumentError, "pipeline requires at least one command" if commands.empty?

    mounts = normalize_mounts(options.fetch(:mounts))
    options = options.merge(mounts: mounts)
    sweep_stale_pipe_dirs(mounts.workdir)
    Dir.mktmpdir("process-runner-pipeline", mounts.workdir) do |dir|
      pipes = Array.new(commands.length - 1) { |index| File.join(dir, "pipe-#{index}") }
      pipes.each { |path| File.mkfifo(path) }
      output = BoundedBuffer.new(output_limit)
      results = Array.new(commands.length)
      threads = []

      (commands.length - 1).downto(0) do |index|
        input = index.positive? ? pipes[index - 1] : nil
        destination = index < pipes.length ? pipes[index] : nil
        script = +"exec \"$@\""
        script << " < \"$PROCESS_RUNNER_PIPE_IN\"" if input
        script << " > \"$PROCESS_RUNNER_PIPE_OUT\"" if destination
        env = options.fetch(:env).merge(
          "PROCESS_RUNNER_PIPE_IN" => input,
          "PROCESS_RUNNER_PIPE_OUT" => destination
        ).compact
        callback = index == commands.length - 1 ? ->(chunk) { output << chunk } : nil
        runner_options = options.merge(
          env: env,
          command: [ "bash", "-c", script, "process-runner", *commands[index] ],
          display_command: Array(commands[index]).join(" "),
          on_output_chunk: callback
        )
        threads << Thread.new(index, new(**runner_options)) do |child_index, runner|
          results[child_index] = runner.run
        end
      end
      threads.each(&:value)
      PipelineResult.new(results: results, output: output.value)
    end
  end

  # `kind:` is the SpawnedProcess kind (one of SpawnedProcess::KINDS) —
  # production callers always pass this so the spawned-process admin
  # surface sees them. Test callers can omit it; nil means we skip
  # registration.
  #
  # `silent_timeout` (seconds, or nil to disable): kill the subprocess
  # if it produces no output for this long. The wall-clock `timeout`
  # is a separate ceiling — the silent timeout fires faster for the
  # common "agent process wedged" failure mode (today's incident: a
  # codex CLI stopped emitting output and the worker thread blocked
  # on the IO.select read for 50+ minutes, holding its SolidQueue
  # claim + concurrency semaphore for the rest of the worker's life).
  #
  # Don't set silent_timeout for inherently bursty commands like
  # `bundle install` or `git clone` — those have natural silent
  # phases longer than any sensible threshold. Reserve for streaming
  # agent invocations where continuous output is the norm.
  # `activity_probe` may return a changing marker for meaningful activity
  # that occurs outside stdout; probe failures are treated as no activity.
  # `on_output_line` always receives complete newline-delimited records. A
  # record over `max_output_line_bytes` raises unless the caller explicitly
  # supplies a fragment consumer or an oversized-record callback. The latter
  # discards through the next newline before normal delivery resumes.
  # `stall_diagnostic` (a ProcessRunner::StallDiagnostic, local runs only):
  # after its quiet period, write a process-tree snapshot and the stack dumps
  # of cooperating processes into the output, before any silent timeout.
  def initialize(env:, command:, mounts:, network:, timeout:, stdin_data: nil,
                 unsetenv_others: true, pgroup: true,
                 resource_limits: nil,
                 stop_requested: -> { false },
                 on_output_chunk: nil,
                 on_output_line: nil,
                 on_output_line_fragment: nil,
                 on_output_line_too_long: nil,
                 max_output_line_bytes: MAX_OUTPUT_LINE_BYTES,
                 kill_grace_seconds: TERM_GRACE_SECONDS,
                 silent_timeout: nil,
                 stall_diagnostic: nil,
                 kind: nil,
                 run: nil,
                 workflow: nil,
                 job: nil,
                 chat_session: nil,
                 agent: nil,
                 display_command: nil,
                 on_spawned_process: nil,
                 activity_probe: nil,
                 workload_policy: nil,
                 resource_attribution: {},
                 backend: self.class.backend)
    @env = RuntimeImages::OciRegistry::WorkloadEnvironment.scrub(env, inherit: !unsetenv_others)
    if run && %w[agent prepare grader].include?(kind)
      @env = ManualAgenticRun::GithubAccess.workload_environment(@env,
        agent_run: (run if kind == "agent"), inherit: !unsetenv_others)
    end
    @command = command
    @mounts = self.class.normalize_mounts(mounts)
    @chdir = @mounts.workdir
    # A checkout whose overlay exists only in a user namespace: run through
    # the wrapper that mounts it, started from the (host-visible) mount point.
    # One seam for every backend and call site; see NamespaceMount.
    if (@namespace_mount = ImmutableSourceCheckoutOverlay::NamespaceMount.for(@mounts.workdir))
      @command = @namespace_mount.wrap(command, chdir: @mounts.workdir)
      @chdir = @namespace_mount.mount_path
    end
    @stall_diagnostic = stall_diagnostic
    if @stall_diagnostic
      @env = @env.merge(@stall_diagnostic.env)
      @mounts = Mounts.new(workdir: @mounts.workdir, read_write: [ *@mounts.read_write, @stall_diagnostic.dir ],
        read_only: @mounts.read_only, artifacts: @mounts.artifacts)
    end
    @network_name = network.to_s
    @network = NetworkProfile.for(network)
    @timeout = timeout
    @stdin_data = stdin_data
    @unsetenv_others = unsetenv_others
    @pgroup = pgroup
    @resource_limits = resource_limits
    budget = run.agent_budget if kind == "agent" && run.respond_to?(:agent_budget)
    @stop_requested = budget ? -> { budget.exhausted? || stop_requested.call } : stop_requested
    @on_output_chunk = on_output_chunk
    @on_output_line = on_output_line
    @on_output_line_fragment = on_output_line_fragment
    @on_output_line_too_long = on_output_line_too_long
    @max_output_line_bytes = Integer(max_output_line_bytes)
    raise ArgumentError, "max_output_line_bytes must be positive" unless @max_output_line_bytes.positive?
    @discarding_output_line = false
    @kill_grace_seconds = kill_grace_seconds
    @silent_timeout = silent_timeout
    @activity_probe = activity_probe
    @kind = kind
    @run = run
    @workflow = resolve_workflow_attribution(workflow)
    @job = job || @run&.job || @workflow&.job || Thread.current[:syrus_current_job]
    @chat_session = chat_session
    @agent = agent
    @display_command = display_command
    @on_spawned_process = on_spawned_process
    @workload_policy = workload_policy
    @initial_resource_attribution = resource_attribution.deep_stringify_keys
    if @chat_session&.current_turn_message_id.present?
      @initial_resource_attribution["chat_turn_message_id"] = @chat_session.current_turn_message_id
    end
    if @workload_policy&.respond_to?(:runtime_image_digest) && @workload_policy.runtime_image_digest.present?
      @initial_resource_attribution["runtime_image_digest"] = @workload_policy.runtime_image_digest
    end
    @backend = backend
    @last_authorization_checkpoint_check = nil

    # Idempotent — only the first call in this process spawns the
    # supervisor thread. Web pods never reach this code path so they
    # never get a supervisor thread (nothing to supervise there).
    SpawnedProcessSupervisor.ensure_running if @kind
  end

  def run
    @backend.run(execution_request)
  ensure
    # The command's overlay died with its namespace; surface what it wrote.
    @namespace_mount&.export_outputs!
  end

  def run_with_local_backend(on_spawned_process: @on_spawned_process)
    previous_callback = @on_spawned_process
    @on_spawned_process = on_spawned_process
    with_workspace_lock { run_process }
  ensure
    @on_spawned_process = previous_callback
  end

  # Capture is implemented as a ProcessRunner invocation rather than an
  # Open3 shortcut. The child writes each stream to a named pipe that a reader
  # drains continuously. BoundedBuffer retains only the configured prefix but
  # the readers keep consuming discarded bytes, so neither worker memory nor
  # workspace disk grows with untrusted child output. The runner still owns
  # spawning, stdin delivery, timeouts, cancellation and outcome.
  def capture(limit: 1.megabyte)
    stdout = BoundedBuffer.new(limit)
    stderr = BoundedBuffer.new(limit)
    self.class.sweep_stale_pipe_dirs(@chdir)
    Dir.mktmpdir("process-runner-capture", @chdir) do |dir|
      stdout_path = File.join(dir, "stdout")
      stderr_path = File.join(dir, "stderr")
      File.mkfifo(stdout_path)
      File.mkfifo(stderr_path)
      readers = [
        Thread.new { drain_capture_pipe(stdout_path, stdout) },
        Thread.new { drain_capture_pipe(stderr_path, stderr) }
      ]
      original_command = @command
      original_env = @env
      original_display_command = @display_command
      @env = @env.merge("PROCESS_RUNNER_STDOUT" => stdout_path, "PROCESS_RUNNER_STDERR" => stderr_path)
      # Keep the wrapper's original output descriptors open while it waits for
      # the redirected child. ProcessRunner monitors those descriptors for
      # timeout/cancellation; `exec` would close them immediately and make the
      # monitor block later in WaitThread#value without enforcing a deadline.
      @command = [ "/bin/bash", "-c", '"$@" > "$PROCESS_RUNNER_STDOUT" 2> "$PROCESS_RUNNER_STDERR"', "process-runner", *@command ]
      @display_command ||= original_command.compact.map(&:to_s).join(" ")
      result = run
      drain_capture_readers!(readers, [ stdout, stderr ])
      CaptureResult.new(
        result: result,
        stdout: stdout.value,
        stderr: stderr.value,
        stdout_truncated: stdout.truncated?,
        stderr_truncated: stderr.truncated?
      )
    ensure
      readers&.each { |reader| reader.kill if reader.alive? }
      @command = original_command
      @env = original_env
      @display_command = original_display_command
    end
  end

  def start
    raise ArgumentError, "managed background processes require kind:" unless @kind

    ready = Queue.new
    previous_callback = @on_spawned_process
    @on_spawned_process = ->(process) do
      previous_callback&.call(process)
      ready << process.id
    end
    thread = Thread.new do
      Thread.current[:process_runner_result] = run
    rescue StandardError => e
      Thread.current[:process_runner_error] = e
      ready << nil if ready.empty?
    end
    spawned_process_id = ready.pop
    raise thread[:process_runner_error] if spawned_process_id.nil?

    process = SpawnedProcess.find(spawned_process_id)
    until process.reload.pid || !thread.alive?
      sleep 0.01
    end
    raise thread[:process_runner_error] if thread[:process_runner_error]

    BackgroundHandle.new(spawned_process_id: spawned_process_id, thread: thread)
  end

  private

  # `run` returns once the child is gone, but a FIFO reader only sees EOF after
  # every writer has closed. Anything that inherited the redirected descriptors
  # -- a grandchild the command left behind, a daemon it started -- keeps them
  # open past the child's exit, and joining these readers without a deadline
  # then blocks the calling thread for as long as that process lives. A
  # two-second capability probe is how a worker came to sit wedged for hours,
  # with its own timeout machinery already satisfied and nothing left to
  # enforce.
  #
  # The deadline on the child belongs to `run` and has already been served by
  # the time we get here, so this grace is only for draining bytes already
  # written, which is fast. Past it, take what arrived, say so in the capture,
  # and let the orphan hold its end of a pipe that is about to be unlinked.
  def drain_capture_readers!(readers, buffers)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + CAPTURE_DRAIN_GRACE_SECONDS
    readers.each do |reader|
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      reader.join(remaining.clamp(0, CAPTURE_DRAIN_GRACE_SECONDS))
    end
    return if readers.none?(&:alive?)

    readers.each { |reader| reader.kill if reader.alive? }
    buffers.each(&:truncate!)
    Rails.logger.warn(
      "[ProcessRunner] abandoned capture drain after #{CAPTURE_DRAIN_GRACE_SECONDS}s; " \
      "a writer outlived #{(@display_command || @command.to_s).to_s.truncate(200)}"
    ) if defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger
  end

  # `readpartial`, not `read`: `read(n)` only returns once it has the whole n
  # bytes or reaches EOF, so a child that writes a little and leaves its pipe
  # open -- or whose descriptors outlive it -- left those bytes sitting unread
  # in the kernel buffer and out of the capture. Taking each chunk as it
  # arrives is also what makes the drain continuous, which is the reason it
  # runs on its own thread at all.
  def drain_capture_pipe(path, buffer)
    File.open(path, "rb") do |pipe|
      loop do
        begin
          buffer << pipe.readpartial(READ_CHUNK_BYTES)
        rescue EOFError
          break
        end
      end
    end
  end

  def execution_request
    Execution::Request.new(
      env: @env,
      command: @command,
      chdir: @chdir,
      mounts: @mounts,
      network: @network_name,
      resource_limits: @resource_limits,
      timeout: @timeout,
      stdin_data: @stdin_data,
      unsetenv_others: @unsetenv_others,
      pgroup: @pgroup,
      stop_requested: @stop_requested,
      on_output_chunk: @on_output_chunk,
      on_output_line: @on_output_line,
      kill_grace_seconds: @kill_grace_seconds,
      silent_timeout: @silent_timeout,
      activity_probe: @activity_probe,
      kind: @kind,
      run: @run,
      workflow: @workflow,
      job: @job,
      chat_session: @chat_session,
      agent: @agent,
      display_command: @display_command,
      on_spawned_process: @on_spawned_process,
      workload_policy: @workload_policy,
      local_runner: self
    )
  end

  # Held for the lifetime of the spawned subprocess so
  # WorkflowWorkspace.cleanup_for's non-blocking exclusive flock on the
  # same sentinel file can detect a still-live process and defer rm_rf,
  # even when the DB-tracked SpawnedProcess/Run rows look stale (the
  # heartbeat/poll signal cleanup_for otherwise relies on). Shared so
  # multiple subprocesses can run concurrently in the same workspace
  # (e.g. a landing fanout's parallel grader Runs).
  #
  # A macOS worker's kernel now and then refuses flock on this file with
  # ENOTSUP while nothing holds it, the same refusal the preparation lock
  # retries. A refused acquire is retried; a refused unlock is ignored, since
  # with_lock_file closes the file and closing releases the lock. Raising from
  # the unlock failed a Step whose command had already succeeded -- an
  # implement step lost a finished, committed agent turn that way.
  def with_workspace_lock
    return yield unless @workflow

    lock_path = WorkflowWorkspace.lock_path_for(@workflow)
    WorkflowWorkspace.with_lock_file(lock_path) do |lock_file|
      acquire_shared_workspace_lock!(lock_file, lock_path)
      begin
        yield
      ensure
        begin
          lock_file.flock(File::LOCK_UN)
        rescue *WorkflowWorkspace::REFUSED_LOCK_ERRORS => e
          Rails.logger.warn("[ProcessRunner] unlocking #{lock_path}: #{e.message}")
        end
      end
    end
  end

  def acquire_shared_workspace_lock!(lock_file, lock_path)
    attempt = 0
    begin
      attempt += 1
      lock_file.flock(File::LOCK_SH)
    rescue *WorkflowWorkspace::REFUSED_LOCK_ERRORS => e
      if attempt >= WorkflowWorkspace::PREPARATION_LOCK_ATTEMPTS
        raise WorkflowWorkspace::PreparationLockUnavailable.new(lock_path: lock_path, error: e)
      end

      sleep(WorkflowWorkspace::PREPARATION_LOCK_RETRY_DELAY)
      retry
    end
  end

  def resolve_workflow_attribution(workflow)
    workflow_id = workflow_id_from_chdir
    return workflow unless workflow_id

    if workflow && workflow.id != workflow_id
      raise WorkspaceAttributionError,
            "ProcessRunner chdir #{@chdir} is inside Workflow ##{workflow_id}, but workflow ##{workflow.id} was supplied"
    end

    Workflow.find_by(id: workflow_id) ||
      raise(WorkspaceAttributionError, "ProcessRunner chdir #{@chdir} is inside Workflow ##{workflow_id}, but no Workflow row exists")
  end

  def workflow_id_from_chdir
    root = WorkflowWorkspace.data_root.join("workflows").expand_path
    chdir_path = Pathname.new(@chdir).expand_path
    relative = chdir_path.relative_path_from(root)
    return nil if relative.to_s == "."
    return nil if relative.to_s.start_with?("../")

    first = relative.each_filename.first
    return nil unless first.to_s.match?(/\A\d+\z/)

    Integer(first)
  rescue ArgumentError
    nil
  end

  def run_process
    timed_out = false
    stopped = false
    silent_timed_out = false
    operator_killed = false
    aliveness_failed = false
    result = nil
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    effective_command = command_with_local_execution_request_assertions

    @spawned_process = register_spawned_process

    spawn_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    begin
      Open3.popen2e(@env, *effective_command,
                    chdir: @chdir,
                    unsetenv_others: @unsetenv_others,
                    close_others: true,
                    pgroup: @pgroup) do |stdin, output, wait_thread|
        @on_spawned_process&.call(@spawned_process) if @spawned_process
        record_chat_process_spawn_latency!(spawn_started_at)
        update_pid!(wait_thread.pid)
        write_stdin(stdin)

        timeout_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout

        last_kill_check = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        # Tracks the first time we observed the pid missing. The
        # aliveness probe only fires if ESRCH persists past
        # ALIVENESS_GRACE — that races otherwise with the wait_thread's
        # async exit-status update, killing every fast-exiting clean
        # subprocess (e.g. `git --version` finishing before Ruby's
        # wait_thread thread notices it exited).
        aliveness_grace = 1.0
        first_esrch_at = nil

        last_probe_value = activity_probe_value
        last_probe_activity_at = nil
        silent_since = nil
        silent_check = ->(last_chunk_at) {
          silent_since = last_chunk_at
          # If wait_thread is done, the process exited normally — let
          # the main loop break out cleanly.
          return false if wait_thread.respond_to?(:join) && wait_thread.join(0)

          begin
            Process.kill(0, wait_thread.pid)
            first_esrch_at = nil
          rescue Errno::ESRCH
            # Pid is gone. If wait_thread had also reported done, the
            # branch above would have returned false. Wait the grace
            # window for wait_thread to catch up; if it still hasn't,
            # treat as the genuine "parent dead, pipe held by child"
            # case and terminate.
            first_esrch_at ||= Process.clock_gettime(Process::CLOCK_MONOTONIC)
            elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - first_esrch_at
            return :aliveness if elapsed >= aliveness_grace
          rescue Errno::EPERM
            # Can't signal — pid exists. Fall through to silence check.
            first_esrch_at = nil
          end

          # Silence-based check. Only fires if a silent_timeout was
          # configured; default behavior is unlimited silence
          # (relying on the wall-clock timeout to backstop).
          return false unless @silent_timeout
          return false unless last_chunk_at
          probe_value = activity_probe_value
          if probe_value && probe_value != last_probe_value
            last_probe_value = probe_value
            last_probe_activity_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          end
          most_recent_activity = [ last_chunk_at, last_probe_activity_at ].compact.max
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - most_recent_activity
          elapsed >= @silent_timeout ? :silent : false
        }

        kill_poll = ->(now) {
          # Cross-pod kill via DB: the operator's Kill button stamps
          # SpawnedProcess#kill_requested_at; poll coarsely so long-running
          # graders do not turn operator-kill checks into DB read pressure.
          return false unless @spawned_process
          return false if now - last_kill_check < KILL_POLL_INTERVAL_SECONDS

          last_kill_check = now
          @spawned_process.reload
          @spawned_process.kill_requested?
        }

        stream_output(output, wait_thread, silent_check) do
          heartbeat!
          @stall_diagnostic&.poll(root_pid: wait_thread.pid, silent_since: silent_since,
            emit: ->(text) { @on_output_chunk&.call(text) })
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= timeout_at
            timed_out = true
            terminate(wait_thread.pid)
            next
          end

          if @stop_requested.call || authorization_checkpoint_waiting?
            stopped = true
            terminate(wait_thread.pid)
            next
          end

          if kill_poll.call(Process.clock_gettime(Process::CLOCK_MONOTONIC))
            operator_killed = true
            terminate(wait_thread.pid)
            next
          end

          case @last_silent_kill
          when :aliveness
            aliveness_failed = true
            @last_silent_kill = nil
            terminate(wait_thread.pid)
          when :silent
            silent_timed_out = true
            @last_silent_kill = nil
            terminate(wait_thread.pid)
          end
        end

        @stdin_writer&.join
        sample_resource_attribution!
        status = wait_thread.value
        sample_cgroup_exit!
        # nil when something else in this process already reaped the child --
        # Solid Queue's fork supervisor reaps every exited child with
        # waitpid2(-1). The exit status is lost, so the command counts as
        # failed rather than crashing the caller.
        if status.nil?
          Rails.logger.warn("[ProcessRunner] pid #{wait_thread.pid} was reaped by another waiter; its exit status is unknown")
        end
        process_exit_status = status&.exitstatus || 1
        operator_killed ||= @spawned_process&.reload&.kill_requested?
        clean_exit_after_aliveness =
          aliveness_failed &&
          process_exit_status.zero? &&
          !timed_out &&
          !stopped &&
          !silent_timed_out &&
          !operator_killed
        aliveness_failed = false if clean_exit_after_aliveness

        result = Result.new(
          exit_status: (timed_out || silent_timed_out || aliveness_failed || operator_killed) ? nil : process_exit_status,
          timed_out: timed_out,
          stopped: stopped,
          silent_timed_out: silent_timed_out,
          operator_killed: operator_killed,
          aliveness_failed: aliveness_failed,
          duration_s: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at,
          spawned_process_id: @spawned_process&.id
        )
      end

      assert_local_execution_request! if result
    rescue StandardError
      finalize_spawned_process!(outcome: "failed", exit_status: nil)
      raise
    ensure
      @stall_diagnostic&.cleanup
    end

    finalize_spawned_process!(outcome: outcome_for(result), exit_status: result.exit_status)
    result
  end

  # Authorization checkpoints are durable suspension points, not work for a
  # provider process to wait on. Poll only agent processes: commands spawned by
  # an agent may finish atomically, while the provider itself must relinquish
  # its worker and queue claim as soon as the request has been persisted.
  def authorization_checkpoint_waiting?
    return false unless @kind == "agent"

    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    if @last_authorization_checkpoint_check &&
        now - @last_authorization_checkpoint_check < AUTHORIZATION_CHECKPOINT_POLL_INTERVAL_SECONDS
      return false
    end
    @last_authorization_checkpoint_check = now

    [ @run, @workflow, @job, @chat_session ].compact.uniq.any? do |origin|
      origin.reload.waiting_for_permission?
    end
  rescue ActiveRecord::RecordNotFound
    false
  rescue StandardError => error
    Rails.logger.warn("[ProcessRunner] authorization checkpoint poll failed: #{error.class}: #{error.message}")
    false
  end

  private

  def activity_probe_value
    @activity_probe&.call
  rescue StandardError
    nil
  end

  def command_with_local_execution_request_assertions
    return @command unless local_execution_request_assertions_enabled?

    strace = find_executable("strace")
    unless strace
      raise MountAssertionError, "execution_request_assertions requires strace on the local backend"
    end

    @execution_request_assertion_trace_path = Tempfile.new([ "syrus-process-runner-execution-request-", ".strace" ])
    @execution_request_assertion_trace_path.close
    [ strace, "-f", "-e", "trace=file,network", "-qq", "-o", @execution_request_assertion_trace_path.path, "--", *@command ]
  end

  def local_execution_request_assertions_enabled?
    Feature.execution_request_assertions_enabled?
  rescue StandardError
    false
  end

  def find_executable(name)
    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
      path = File.join(dir, name)
      return path if File.executable?(path) && !File.directory?(path)
    end
    nil
  end

  def assert_local_execution_request!
    return unless @execution_request_assertion_trace_path

    assert_local_mount_accesses!
    assert_local_network_accesses!
  ensure
    @execution_request_assertion_trace_path&.unlink
  end

  def assert_local_mount_accesses!
    accesses = MountTraceParser.new(@execution_request_assertion_trace_path.path, initial_cwd: @chdir).accesses
    violations = accesses.filter_map { |access| mount_access_violation(access) }
    return if violations.empty?

    raise MountAssertionError, "execution request mount declaration mismatch: #{violations.uniq.first(5).join('; ')}"
  end

  def assert_local_network_accesses!
    accesses = NetworkTraceParser.new(@execution_request_assertion_trace_path.path).accesses
    violations = accesses.filter_map { |access| @network.network_access_violation(access) }
    return if violations.empty?

    raise NetworkAssertionError, "execution request network declaration mismatch for #{@network.name}: #{violations.uniq.first(5).join('; ')}"
  end

  def mount_access_violation(access)
    return nil unless assertion_scoped_path?(access.path)

    if access.write? && @mounts.read_only?(access.path)
      return "write to read-only mount #{access.path}"
    end

    if access.write? && !@mounts.writable?(access.path)
      return "write outside writable mounts #{access.path}"
    end

    return nil if @mounts.declared?(access.path)

    "access outside declared mounts #{access.path}"
  end

  def assertion_scoped_path?(path)
    return true if @mounts.declared?(path)

    data_root = WorkflowWorkspace.data_root.expand_path
    absolute = Pathname.new(path.to_s).expand_path
    relative = absolute.relative_path_from(data_root).to_s
    relative == "." || !relative.start_with?("../")
  rescue ArgumentError
    false
  end

  # Only chat-attributed spawns (the "process spawn" stage of chat startup
  # latency) report here -- workflow/grader spawns already have separate
  # Run/CommandSpan-based worker health correlation (see
  # read_run_worker_health) and shouldn't be double-counted under a phase
  # name that promises chat scope.
  def record_chat_process_spawn_latency!(spawn_started_at)
    return unless @chat_session

    duration_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - spawn_started_at) * 1000.0
    PerformanceLogging.report_duration(
      "chat_startup.process_spawn",
      duration_ms,
      metadata: { kind: @kind.to_s, chat_session_id: @chat_session.id }.compact,
      capture_host_pressure: true
    )
  rescue StandardError
    nil
  end

  def register_spawned_process
    return nil unless @kind

    process = SpawnedProcess.transaction do
      RuntimeImages::Revocation.assert_launchable!(@initial_resource_attribution["runtime_image_digest"])
      SpawnedProcess.create!(
        kind: @kind,
        command: command_string,
        workdir: @chdir.presence,
        hostname: Socket.gethostname,
        started_at: Time.current,
        wall_timeout_s: @timeout&.to_i,
        silent_timeout_s: @silent_timeout&.to_i,
        run: @run,
        workflow: @workflow,
        job: @job,
        chat_session: @chat_session,
        agent: @agent,
        resource_attribution: @initial_resource_attribution
      )
    end
    attempt = Thread.current[:syrus_current_job_classification_attempt]
    attempt&.update_columns(spawned_process_id: process.id) if attempt&.spawned_process_id.blank?
    @cgroup = SpawnedProcessCgroup.new(spawned_process: process, resource_limits: @resource_limits)
    process.update_column(:resource_attribution, current_resource_attribution)
    process
  rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::NoDatabaseError => error
    # Digest-pinned execution is a security boundary, not observability. If
    # durable revocation state cannot be checked, never launch the image.
    raise if @initial_resource_attribution["runtime_image_digest"].present?

    # This row is observability: the supervisor reads it to reap strays, and
    # the UI reads it to show what is running. It is not what makes the
    # subprocess work, and a runner with no row already behaves correctly
    # (that is the `kind:`-less path above) -- ProcessRunner still enforces
    # its own wall and silent timeouts in-process. So when there is no
    # database to write to, degrade instead of taking the spawn down with it.
    # Letting this raise meant a missing database could stop a subprocess that
    # had nothing to do with the database.
    Rails.logger.warn("[ProcessRunner] spawn not registered (#{error.class}): #{command_string}")
    nil
  end

  def update_pid!(pid)
    return unless @spawned_process

    pgid = if @pgroup
      begin
        Process.getpgid(pid)
      rescue Errno::ESRCH
        nil
      end
    end
    attach_cgroup!(pid)
    @resource_sampler = ProcessResourceSampler.new(pid: pid, pgid: pgid)
    @process_identity = ProcessIdentity.capture(pid, pgid: pgid)
    sample_resource_attribution!
    @spawned_process.update!(
      pid: pid,
      pgid: pgid,
      resource_attribution: current_resource_attribution
    )
    @last_resource_attribution_persisted_at = Time.current
  rescue StandardError => e
    Rails.logger.warn("[ProcessRunner] failed to record pid #{pid}: #{e.class}: #{e.message}")
  end

  def heartbeat!
    heartbeat_run!(Time.current)
    return unless @spawned_process

    now = Time.current
    last = @spawned_process.last_chunk_at
    return if last && (now - last) < SPAWNED_PROCESS_HEARTBEAT_INTERVAL_SECONDS

    if persist_resource_attribution?(now)
      sample_resource_attribution!
      @spawned_process.update_columns(
        last_chunk_at: now,
        resource_attribution: current_resource_attribution
      )
      @last_resource_attribution_persisted_at = now
    else
      @spawned_process.update_columns(last_chunk_at: now)
    end
  rescue StandardError => e
    Rails.logger.warn("[ProcessRunner] heartbeat failed: #{e.class}: #{e.message}")
  end

  def heartbeat_run!(now)
    return unless @run

    RunHeartbeat.touch(@run, now: now)
  end

  # Conditional UPDATE races safely with SpawnedProcessSupervisor#tick,
  # which uses the same WHERE finished_at IS NULL pattern. Whichever
  # transaction commits first wins; the loser silently no-ops. In the
  # rare race where the supervisor wins (subprocess exited microseconds
  # before our wait_thread noticed), the row keeps the supervisor's
  # "orphaned" guess instead of our accurate outcome — acceptable
  # fidelity loss for the simpler synchronization story.
  def finalize_spawned_process!(outcome:, exit_status:)
    return unless @spawned_process

    sample_resource_attribution!
    sample_cgroup_exit!
    cleanup_cgroup!
    resource_attribution = current_resource_attribution
    finished_at = Time.current
    rows = SpawnedProcess.where(id: @spawned_process.id, finished_at: nil)
                         .update_all(
                           finished_at: finished_at,
                           outcome: outcome,
                           exit_status: exit_status,
                           resource_attribution: resource_attribution
                         )
    if rows.zero?
      Rails.logger.info("[ProcessRunner] SpawnedProcess ##{@spawned_process.id} already finalized (supervisor beat us)")
    else
      CommandSpan.where(spawned_process_id: @spawned_process.id).find_each do |span|
        span.update_column(:resource_attribution, command_span_process_owned_payload)
      end
      unless ChatTurnAutoRetryReconciler.reconcile_spawned_process!(@spawned_process, finished_at: finished_at)
        ChatStopReconciler.reconcile_spawned_process!(@spawned_process, finished_at: finished_at)
      end
    end
  rescue StandardError => e
    Rails.logger.warn("[ProcessRunner] finalize failed: #{e.class}: #{e.message}")
  end

  def sample_resource_attribution!
    @resource_sampler&.sample!
  end

  def attach_cgroup!(pid)
    @cgroup&.attach!(pid)
  end

  def sample_cgroup_exit!
    return if @cgroup_exit_sampled

    @cgroup&.sample_exit!
    @cgroup_exit_sampled = true
  end

  def cleanup_cgroup!
    @cgroup&.cleanup!
  end

  def persist_resource_attribution?(now)
    return false unless @resource_sampler
    return true unless @last_resource_attribution_persisted_at

    (now - @last_resource_attribution_persisted_at) >= RESOURCE_ATTRIBUTION_UPDATE_INTERVAL_SECONDS
  end

  def current_resource_attribution
    payload = @initial_resource_attribution.merge(@resource_sampler&.payload || {})
    payload["process_identity"] = @process_identity if @process_identity
    return payload unless @cgroup

    payload.merge("cgroup" => @cgroup.payload)
  end

  def command_span_process_owned_payload
    {
      "method" => "spawned_process_owned",
      "version" => ProcessResourceSampler::VERSION,
      "confidence" => "low",
      "sample_count" => 0,
      "unavailable_reason" => "process-group resource attribution is owned by the spawned process"
    }
  end

  def outcome_for(result)
    return "operator_killed" if result.operator_killed?
    return "aliveness_failed" if result.aliveness_failed?
    return "silent_timed_out" if result.silent_timed_out?
    return "timed_out" if result.timed_out?
    return "stopped" if result.stopped?
    return "succeeded" if result.success?
    # Delivery fact observed here: the child failed after closing stdin before
    # taking the whole payload (EPIPE on our write). The consumer decides
    # whether that fact outranks a more specific declared outcome.
    return "stdin_not_consumed" if @stdin_unconsumed && @stdin_data

    "failed"
  end

  def command_string
    CommandRedactor.redact(@display_command.presence || @command.compact.map(&:to_s).join(" ")).safe_byteslice(0, 4096)
  end

  # Feed the child's stdin. Write a bounded prefix synchronously so children
  # with short stdin-wait windows observe input before the async writer can be
  # delayed by host CPU/IO pressure. Payloads larger than the safe prefix still
  # finish on a separate thread so the caller can drain stdout immediately; a
  # fully synchronous large write could deadlock once the pipe buffer fills.
  def write_stdin(stdin)
    unless @stdin_data
      stdin.close unless stdin.closed?
      return
    end

    remaining = write_stdin_prefix(stdin)
    if remaining.empty?
      stdin.close unless stdin.closed?
      return
    end

    @stdin_writer = Thread.new(remaining) do |payload|
      Thread.current.report_on_exception = false
      Thread.current.priority = [ Thread.current.priority, 1 ].max
      stdin.write(payload)
    rescue Errno::EPIPE, IOError
      # Child closed stdin before consuming the whole payload (e.g. it exited
      # early or read only what it needed). It already has what it read.
      @stdin_unconsumed = true
    ensure
      stdin.close unless stdin.closed?
    end
  end

  def write_stdin_prefix(stdin)
    prefix = @stdin_data.byteslice(0, SYNC_STDIN_BYTES)
    remaining = @stdin_data.byteslice(SYNC_STDIN_BYTES..) || +""
    stdin.write(prefix)
    remaining
  rescue Errno::EPIPE, IOError
    @stdin_unconsumed = true
    +""
  end

  def stream_output(output, wait_thread, silent_check)
    line_buffer = +""
    fragmented_line = false
    last_chunk_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    loop do
      # The yield block is given a chance to terminate the process
      # based on the stop_requested / silent_timeout / kill_requested
      # signals. The `@last_silent_kill` flag we set just below tells
      # the block what reason to record before killing.
      @last_silent_kill = silent_check.call(last_chunk_at)
      yield
      break if wait_thread.respond_to?(:join) && wait_thread.join(0)

      ready, = IO.select([ output ], nil, nil, 0.1)
      next unless ready

      begin
        chunk = output.read_nonblock(READ_CHUNK_BYTES)
        @output_seen = true
        last_chunk_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        heartbeat!
        @on_output_chunk&.call(chunk)
        fragmented_line = stream_lines(chunk, line_buffer, fragmented_line)
      rescue IO::WaitReadable
        next
      rescue Errno::EINTR
        # A signal (SIGCHLD from another child, in a forking supervisor or a
        # parallel test run) interrupted the read; nothing was consumed.
        next
      rescue EOFError
        break
      end
    end

    fragmented_line = drain_output(output, line_buffer, fragmented_line)
    if @on_output_line && !@discarding_output_line && !line_buffer.empty?
      (fragmented_line ? @on_output_line_fragment : @on_output_line).call(line_buffer)
    end
  end

  def drain_output(output, line_buffer, fragmented_line)
    loop do
      chunk = output.read_nonblock(READ_CHUNK_BYTES)
      @output_seen = true
      @on_output_chunk&.call(chunk)
      fragmented_line = stream_lines(chunk, line_buffer, fragmented_line)
    rescue IO::WaitReadable
      ready, = IO.select([ output ], nil, nil, 0)
      next if ready
      break
    rescue Errno::EINTR
      next
    rescue EOFError
      break
    end
    fragmented_line
  end

  def stream_lines(chunk, line_buffer, fragmented_line = false)
    return fragmented_line unless @on_output_line

    line_buffer << chunk
    loop do
      if @discarding_output_line
        newline = line_buffer.index("\n")
        unless newline
          line_buffer.clear
          break
        end

        line_buffer.slice!(0..newline)
        @discarding_output_line = false
      end

      newline = line_buffer.index("\n")
      if newline && newline < @max_output_line_bytes
        callback = fragmented_line ? @on_output_line_fragment : @on_output_line
        callback.call(line_buffer.slice!(0..newline))
        fragmented_line = false
      elsif line_buffer.bytesize > @max_output_line_bytes || newline
        if @on_output_line_fragment
          @on_output_line_fragment.call(line_buffer.slice!(0, @max_output_line_bytes))
          fragmented_line = true
        elsif @on_output_line_too_long
          @on_output_line_too_long.call(@max_output_line_bytes)
          @discarding_output_line = true
        else
          raise OutputLineTooLongError,
            "subprocess output line exceeds #{@max_output_line_bytes} bytes"
        end
      else
        break
      end
    end
    fragmented_line
  end

  def terminate(pid)
    # Collected before signalling anything: once the group dies its children
    # are reparented to init and the ppid trail is gone.
    descendants = descendant_pids(pid)
    signal_target = @pgroup ? -Process.getpgid(pid) : pid

    Process.kill("TERM", signal_target)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @kill_grace_seconds
    loop do
      Process.kill(0, signal_target)
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep 0.1
    end
    Process.kill("KILL", signal_target)
  rescue Errno::ESRCH, Errno::EPERM
    # Already dead. ESRCH is the usual answer, but a group that exits while we
    # are signalling it can report EPERM instead -- the pgid no longer names
    # our group, and on BSD/macOS the kernel answers "not permitted" rather
    # than "no such process". Both mean the same thing here, and letting EPERM
    # escape turned a timeout into `base_retry_error: Errno::EPERM`, losing
    # the fact that the command had timed out at all. The other two kill
    # paths in this class already pair them.
  ensure
    reap_escaped_descendants(descendants, pid)
  end

  # Killing `-pid` signals our child's process group, which is right until
  # something inside it starts a group of its own. `parallel_tests` does
  # exactly that for each test worker, so a wedged worker survived every
  # grader timeout: three were found alive on one production node, orphaned
  # to init, the oldest 3h19m after its grader had been killed at 60 minutes,
  # each still holding a few hundred MB and the parent's inherited sockets.
  #
  # Best-effort by design: a racing exit, an unreadable entry or a missing
  # process table all just mean fewer pids to follow up on, never a failed
  # terminate. /proc is the fast path on Linux (production); `ps` is the
  # portable fallback so this is exercisable on a macOS dev machine too.
  def descendant_pids(root)
    children = parent_to_children_map
    return [] if children.empty?

    found = []
    queue = [ root ]
    until queue.empty?
      Array(children[queue.shift]).each do |child|
        next if found.include?(child) || child == root

        found << child
        queue << child
      end
    end
    found
  rescue StandardError => e
    Rails.logger.warn("[ProcessRunner] could not enumerate descendants of #{root}: #{e.class}: #{e.message}")
    []
  end

  def parent_to_children_map
    if File.directory?("/proc")
      Dir.children("/proc").each_with_object({}) do |entry, map|
        next unless entry.match?(/\A\d+\z/)

        stat = begin
          File.read("/proc/#{entry}/stat")
        rescue SystemCallError, IOError
          next
        end
        # comm (field 2) is parenthesised and may itself contain spaces or
        # parens, so parse after the last ')' rather than splitting the line.
        ppid = stat[(stat.rindex(")").to_i + 1)..].to_s.split[1].to_i
        (map[ppid] ||= []) << entry.to_i
      end
    else
      out, status = Open3.capture2("ps", "-A", "-o", "pid=,ppid=")
      return {} unless status.success?

      out.each_line.each_with_object({}) do |line, map|
        pid, ppid = line.split.map(&:to_i)
        next unless pid&.positive? && ppid

        (map[ppid] ||= []) << pid
      end
    end
  rescue StandardError => e
    Rails.logger.warn("[ProcessRunner] could not read the process table: #{e.class}: #{e.message}")
    {}
  end

  def reap_escaped_descendants(pids, root)
    survivors = Array(pids).reject { |pid| pid == root }.select { |pid| alive?(pid) }
    return if survivors.empty?

    Rails.logger.warn("[ProcessRunner] reaping #{survivors.size} descendant(s) that outlived process group #{root}: #{survivors.join(', ')}")
    survivors.each { |pid| signal_quietly("TERM", pid) }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @kill_grace_seconds
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      break if survivors.none? { |pid| alive?(pid) }

      sleep 0.1
    end
    survivors.each { |pid| signal_quietly("KILL", pid) if alive?(pid) }
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  rescue Errno::EPERM
    true
  end

  def signal_quietly(signal, pid)
    Process.kill(signal, pid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end
end
