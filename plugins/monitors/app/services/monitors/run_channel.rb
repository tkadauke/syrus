require "json"
require "tmpdir"
require "timeout"

module Monitors
  # Supervises the Node process that executes one run. The runner and this
  # process talk over the runner's stdio, one JSON object per line. The only
  # requests answered are the four RunnerApi operations, for the one run this
  # channel was opened for. The runner has no network path into Rails and no
  # database access.
  #
  # When the process ends without finishing the run, or stops reporting, the
  # run is interrupted: that is not a failure of the monitor.
  class RunChannel
    RUNNER_PATH = File.expand_path("../../../runner/runner.mjs", __dir__)
    MAX_LINE_BYTES = 24 * 1024 * 1024
    STDERR_TAIL_BYTES = 4096
    MAX_RUN_SECONDS = 2.hours.to_i
    STOP_REQUEST_POLL_SECONDS = 1
    HEARTBEAT_FRACTION = 2

    attr_reader :stderr_tail

    def initialize(run, worker_hostname:, node: "node", runner_path: RUNNER_PATH, env: {}, stall_seconds: RunSettings::STALL_SECONDS, redactor: Redactor.new)
      @run = run
      @api = RunnerApi.new(run, worker_hostname: worker_hostname, redactor: redactor)
      @node = node
      @runner_path = runner_path
      @env = env
      @stall_seconds = stall_seconds
      @stderr_tail = +""
    end

    def call
      reason = converse
      Interruption.interrupt!(@run, reason: reason || "runner_exited")
    rescue Exception # rubocop:disable Lint/RescueException
      # A restarting worker raises a signal exception here; the run is lost.
      Interruption.interrupt!(@run, reason: "worker_lost")
      raise
    end

    private

    # Serves the runner until it exits. Returns an interruption reason when the
    # runner had to be stopped, nil otherwise.
    def converse
      Dir.mktmpdir("monitor-run") do |dir|
        in_path = File.join(dir, "in")
        err_path = File.join(dir, "err")
        File.mkfifo(in_path)
        # Opened read-write so opening never blocks on the runner's side.
        File.open(in_path, "r+") do |stdin|
          stdin.sync = true
          @reason = nil
          Syrus::Host::ProcessRunner.new(
            env: { "PATH" => ENV.fetch("PATH", "") }.merge(@env,
              "MONITOR_IN" => in_path,
              "MONITOR_ERR" => err_path,
              "MONITOR_HEARTBEAT_INTERVAL_MS" => (@stall_seconds.to_f * 1000 / HEARTBEAT_FRACTION).floor.to_s),
            command: [ "/bin/bash", "-c", 'exec "$@" < "$MONITOR_IN" 2> "$MONITOR_ERR"', "monitor-runner", @node, @runner_path ],
            mounts: Syrus::Host::ProcessRunner.mounts(dir),
            network: "agent", timeout: MAX_RUN_SECONDS, silent_timeout: @stall_seconds,
            max_output_line_bytes: MAX_LINE_BYTES,
            on_output_line_too_long: ->(*) { @reason ||= "runner_exited" },
            stop_requested: -> { stop_requested? },
            on_output_line: ->(line) { serve(stdin, line) }
          ).run.tap { |result| @reason ||= "runner_stalled" if result.silent_timed_out? }
        ensure
          collect_stderr(err_path)
        end
      end
      @reason
    end

    def serve(stdin, line)
      stdin.write(JSON.generate(answer(line)) + "\n")
    rescue Errno::EPIPE, IOError
      nil
    end

    # ProcessRunner calls this while the child is running, including while an
    # executor is blocked inside one step. Reload so cancellation written by
    # another process does not wait for the runner's next protocol message.
    def stop_requested?
      return true if @reason

      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return false if @last_stop_request_poll && now - @last_stop_request_poll < STOP_REQUEST_POLL_SECONDS

      @last_stop_request_poll = now
      if @run.reload.cancel_requested_at?
        @reason = "cancel_requested"
        true
      else
        false
      end
    end

    def collect_stderr(path)
      @stderr_tail = File.read(path).last(STDERR_TAIL_BYTES)
    rescue SystemCallError
      nil
    end

    def answer(line)
      request = JSON.parse(line)
      id = request["id"]
      operation = request["op"].to_s
      unless RunnerApi::OPERATIONS.include?(operation)
        return reply(id, Result.refused(Refusal.new(:operation_unknown, operation: operation)))
      end

      arguments = request["args"].to_h.transform_keys(&:to_sym)
      reply(id, @api.public_send(operation, **arguments))
    rescue JSON::ParserError
      reply(nil, Result.refused(Refusal.new(:operation_unknown, operation: "")))
    rescue ArgumentError, TypeError
      reply(request.is_a?(Hash) ? request["id"] : nil, Result.refused(Refusal.new(:operation_unknown, operation: operation.to_s)))
    end

    def reply(id, result)
      if result.ok?
        { id: id, ok: true, value: result.value }
      else
        { id: id, ok: false, refusals: result.refusals.map(&:to_h) }
      end
    end
  end
end
