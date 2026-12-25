require "fileutils"
require "tmpdir"
require_relative "errors"

module Ios
  module Simulator
    # Runs one external command with a hard timeout and a bound on captured
    # output. Never goes through a shell: arguments are an argv array.
    #
    # The driver only depends on `#call` and `#stream`, so specs inject a fake
    # with the same two methods instead of executing anything.
    class CommandRunner
      Result = Data.define(:argv, :stdout, :stderr, :exit_status, :truncated) do
        def success? = exit_status == 0
      end

      DEFAULT_TIMEOUT = 30
      DEFAULT_MAX_OUTPUT = 8 * 1024 * 1024
      STDERR_LIMIT = 64 * 1024
      STREAM_CEILING = 24 * 60 * 60
      ENV_KEYS = %w[PATH HOME USER TMPDIR DEVELOPER_DIR LANG IDB_COMPANION_PATH].freeze

      # overflow: :raise raises OutputTooLarge; :truncate keeps the first
      # `max_output` bytes and flags the result. The host ProcessRunner owns the
      # launch, so the deadline is enforced through process exit and the child
      # is attributed to a SpawnedProcess record.
      def call(argv, timeout: DEFAULT_TIMEOUT, max_output: DEFAULT_MAX_OUTPUT, overflow: :raise, stdin_data: nil, env: {})
        argv = normalize(argv)
        capture = begin
          runner_for(argv, timeout: timeout, stdin_data: stdin_data, env: env).capture(limit: max_output)
        rescue Errno::ENOENT, Errno::EACCES => e
          raise missing(argv, e)
        end
        result = capture.result
        raise missing(argv, capture.stderr) if launch_failure?(result.exit_status, capture.stderr)
        raise CommandTimeout.new("#{argv.first} timed out after #{timeout}s", argv: argv, timeout: timeout) if result.timed_out?

        if capture.stdout_truncated && overflow == :raise
          raise OutputTooLarge.new("#{argv.first} produced more than #{max_output} bytes", argv: argv, limit: max_output)
        end

        Result.new(argv: argv, stdout: capture.stdout.to_s.b, stderr: capture.stderr.to_s.b,
                   exit_status: result.exit_status || 1, truncated: capture.stdout_truncated)
      end

      # Yields stdout chunks as they arrive. Raises CommandTimeout when no
      # output arrives for `idle_timeout` seconds, or when `timeout` (overall,
      # optional) elapses. The process is always stopped when the consumer stops.
      def stream(argv, idle_timeout: DEFAULT_TIMEOUT, timeout: nil, workdir: nil)
        argv = normalize(argv)
        return enum_for(:stream, argv, idle_timeout: idle_timeout, timeout: timeout, workdir: workdir) unless block_given?

        queue = Queue.new
        stop = false
        errdir = Dir.mktmpdir("ios-stream", Syrus::Host::ProcessRunner.probe_mounts.workdir.to_s)
        errfile = File.join(errdir, "stderr")
        # The wrapper is deliberately not exec'd: it keeps the runner's output
        # descriptors open, so a child that closes stdout/stderr and keeps
        # running still hits the deadline instead of blocking the wait.
        wrapped = [ "/bin/sh", "-c", '"$@" 2>"$IOS_STREAM_STDERR"', "ios-stream", *argv ]
        runner = runner_for(wrapped, timeout: timeout || STREAM_CEILING, silent_timeout: idle_timeout,
                                  env: { "IOS_STREAM_STDERR" => errfile }, workdir: workdir,
                                  on_output_chunk: ->(chunk) { queue << chunk.dup.b },
                                  stop_requested: -> { stop })
        worker = Thread.new do
          queue << [ :done, runner.run ]
        rescue StandardError => e
          queue << [ :error, e ]
        end
        begin
          loop do
            item = queue.pop
            if item.is_a?(Array)
              finish_stream(argv, item, errfile)
              break
            end
            yield item
          end
        ensure
          stop = true
          worker.join(5) || worker.kill
          FileUtils.rm_rf(errdir)
        end
        nil
      end

      private

      def normalize(argv)
        list = Array(argv).map(&:to_s)
        raise ArgumentError, "empty command" if list.empty?

        list
      end

      # With a +workdir+ the command runs rooted there (xcodebuild builds a
      # Swift package from its working directory); the probe scratch directory
      # stays writable for the stderr capture file.
      def runner_for(argv, timeout:, stdin_data: nil, env: {}, workdir: nil, **options)
        mounts = Syrus::Host::ProcessRunner.probe_mounts
        if workdir
          mounts = Syrus::Host::ProcessRunner.mounts(workdir, read_write: [ workdir, mounts.workdir ])
        end
        Syrus::Host::ProcessRunner.new(
          env: Syrus::Host::ProcessRunner.forwarded_env(ENV_KEYS, extra: env), command: argv,
          mounts: mounts, network: "grader", timeout: timeout,
          stdin_data: stdin_data, kind: "runtime_session", run: Thread.current[:syrus_current_run], **options
        )
      end

      # The wrapping shell reports a launch failure as 126/127 plus a message.
      def launch_failure?(exit_status, stderr)
        [ 126, 127 ].include?(exit_status) && stderr.to_s.match?(/No such file|not found|Permission denied/i)
      end

      def finish_stream(argv, item, errfile)
        kind, value = item
        raise value if kind == :error

        return if value.success? || value.stopped?

        stderr = File.exist?(errfile) ? File.binread(errfile, STDERR_LIMIT).to_s.dup.force_encoding("UTF-8").scrub : ""
        raise missing(argv, stderr) if launch_failure?(value.exit_status, stderr)
        raise CommandTimeout.new("#{argv.first} stream timed out", argv: argv) if value.timed_out? || value.silent_timed_out?

        raise CommandFailed.new("#{argv.first} exited with #{value.exit_status}", argv: argv, exit_status: value.exit_status, stderr: stderr)
      end

      def missing(argv, error)
        ToolMissing.new("#{argv.first} is not installed or not executable (#{error.to_s.strip.slice(0, 200)})", argv: argv, tool: argv.first)
      end
    end
  end
end
