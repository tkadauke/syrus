require "open3"
require "timeout"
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
      CHUNK = 64 * 1024

      # overflow: :raise raises OutputTooLarge; :truncate keeps the first
      # `max_output` bytes, kills the process and flags the result.
      def call(argv, timeout: DEFAULT_TIMEOUT, max_output: DEFAULT_MAX_OUTPUT, overflow: :raise, stdin_data: nil)
        argv = normalize(argv)
        out = "".b
        err = "".b
        overflowed = false

        begin
          Open3.popen3(*argv) do |stdin, stdout, stderr, waiter|
            begin
              stdin.write(stdin_data) if stdin_data
            rescue Errno::EPIPE
              nil
            ensure
              stdin.close unless stdin.closed?
            end

            readers = [ [ stdout, out ], [ stderr, err ] ].map do |io, buffer|
              Thread.new do
                loop do
                  buffer << io.readpartial(CHUNK)
                  if buffer.bytesize > max_output
                    overflowed = true
                    buffer.slice!(max_output..)
                    break
                  end
                end
              rescue EOFError, IOError
                nil
              end
            end

            deadline = monotonic + timeout
            timed_out = false
            until (readers.none?(&:alive?) && !waiter.alive?) || overflowed
              if monotonic >= deadline
                timed_out = true
                break
              end
              # Keep enforcing the deadline through process exit: a child can
              # close stdout/stderr and keep running.
              (readers.find(&:alive?) || waiter).join(0.02)
            end
            terminate(waiter) if timed_out || overflowed
            readers.each { |reader| reader.join(1) }
            raise CommandTimeout.new("#{argv.first} timed out after #{timeout}s", argv: argv, timeout: timeout) if timed_out
            raise OutputTooLarge.new("#{argv.first} produced more than #{max_output} bytes", argv: argv, limit: max_output) if overflowed && overflow == :raise

            status = waiter.value
            return Result.new(argv: argv, stdout: out, stderr: err, exit_status: status.exitstatus || 128 + status.termsig.to_i, truncated: overflowed)
          end
        rescue Errno::ENOENT, Errno::EACCES => e
          raise ToolMissing.new("#{argv.first} is not installed or not executable (#{e.class})", argv: argv, tool: argv.first)
        end
      end

      # Yields stdout chunks as they arrive. Raises CommandTimeout when no
      # output arrives for `idle_timeout` seconds, or when `timeout` (overall,
      # optional) elapses. The process is always killed when the consumer stops.
      def stream(argv, idle_timeout: DEFAULT_TIMEOUT, timeout: nil)
        argv = normalize(argv)
        return enum_for(:stream, argv, idle_timeout: idle_timeout, timeout: timeout) unless block_given?

        begin
          Open3.popen3(*argv) do |stdin, stdout, stderr, waiter|
            stdin.close
            err = "".b
            err_reader = Thread.new do
              loop do
                data = stderr.readpartial(CHUNK)
                err << data if err.bytesize < STDERR_LIMIT
              end
            rescue EOFError, IOError
              nil
            end
            deadline = timeout && monotonic + timeout
            begin
              loop do
                wait = [ idle_timeout, (deadline ? deadline - monotonic : idle_timeout) ].min
                raise CommandTimeout.new("#{argv.first} stream timed out", argv: argv) if wait <= 0 || !IO.select([ stdout ], nil, nil, wait)

                begin
                  yield stdout.readpartial(CHUNK)
                rescue EOFError
                  break
                end
              end
              err_reader.join(1)
              exit_wait = deadline ? [ deadline - monotonic, 0 ].max : idle_timeout
              raise CommandTimeout.new("#{argv.first} did not exit after closing its output", argv: argv) unless waiter.join(exit_wait)

              status = waiter.value
              unless status.success?
                raise CommandFailed.new("#{argv.first} exited with #{status.exitstatus}", argv: argv, exit_status: status.exitstatus, stderr: err.to_s.dup.force_encoding("UTF-8").scrub)
              end
            ensure
              terminate(waiter) if waiter.alive?
              err_reader.kill
            end
          end
        rescue Errno::ENOENT, Errno::EACCES => e
          raise ToolMissing.new("#{argv.first} is not installed or not executable (#{e.class})", argv: argv, tool: argv.first)
        end
        nil
      end

      private

      def normalize(argv)
        list = Array(argv).map(&:to_s)
        raise ArgumentError, "empty command" if list.empty?

        list
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def terminate(waiter)
        pid = waiter.pid
        Process.kill("TERM", pid)
        return if waiter.join(2)

        Process.kill("KILL", pid)
        waiter.join(2)
      rescue Errno::ESRCH
        nil
      end
    end
  end
end
