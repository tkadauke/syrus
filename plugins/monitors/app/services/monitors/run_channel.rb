require "json"
require "open3"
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
    EXIT_GRACE_SECONDS = 5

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
      environment = { "PATH" => ENV.fetch("PATH", "") }.merge(@env)
      Open3.popen3(environment, @node, @runner_path, unsetenv_others: true) do |stdin, stdout, stderr, waiter|
        stdin.sync = true
        reader = Thread.new { collect_stderr(stderr) }
        reason = serve(stdin, stdout, waiter)
        finish_process(waiter)
        reader.join(1)
        reason
      end
    end

    def serve(stdin, stdout, waiter)
      loop do
        return "runner_stalled".tap { kill(waiter) } unless IO.select([ stdout ], nil, nil, @stall_seconds)

        line = stdout.gets("\n", MAX_LINE_BYTES)
        return nil if line.nil?
        return "runner_exited".tap { kill(waiter) } unless line.end_with?("\n")

        stdin.write(JSON.generate(answer(line)) + "\n")
      end
    rescue Errno::EPIPE, IOError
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

    def collect_stderr(stream)
      stream.each_line do |line|
        @stderr_tail << line
        @stderr_tail = @stderr_tail.last(STDERR_TAIL_BYTES)
      end
    rescue IOError
      nil
    end

    def kill(waiter)
      Process.kill("KILL", waiter.pid)
    rescue Errno::ESRCH
      nil
    end

    def finish_process(waiter)
      Timeout.timeout(EXIT_GRACE_SECONDS) { waiter.value }
    rescue Timeout::Error
      kill(waiter)
    end
  end
end
