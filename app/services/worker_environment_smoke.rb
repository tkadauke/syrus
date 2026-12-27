require "json"
require "time"
require_relative "worker_environment_smoke/shell"
require_relative "worker_environment_smoke/checks"
require_relative "worker_environment_smoke/formatter"

# Proves this worker can run the work Syrus routes to it, before it claims any.
#
# Capability probes answer "what is this worker" (os, arch, Xcode). This
# answers "does the toolchain behind it actually work": the CLIs a step shells
# out to start, a C extension compiles, mysql2 can find a MySQL client to build
# against, and the workflow data root supports the flock/hardlink/rename
# semantics workspaces rely on. Every one of those has broken under a running
# worker after an environment change, and each was found by jobs failing hours
# later instead of by the worker refusing the work.
#
# The report rides along with the worker's capability diagnostics (instance
# heartbeat, health samples), so it is recorded wherever capabilities are. A
# failed check fails closed for the work that needs that check only:
# RunQueueResolver stops choosing the worker for a step whose required checks
# (WorkerEnvironmentSmoke::Requirements) include a failure, and RunJob hands
# such a step back instead of starting it. A worker with no report, or a check
# it does not report, is treated as unknown rather than failed, so an older
# worker revision keeps taking work during a rollout.
#
# Checks are fast (a few seconds in total, a few at a time) and side-effect
# free: compiles happen in a private temp directory, and the data-root check
# creates and removes its own uniquely named scratch files.
#
# A worker computes its report in a short-lived forked child (see
# .compute_in_child), not in the process that publishes it. That process is
# Solid Queue's fork supervisor, whose loop reaps every exited child with
# waitpid2(-1): a check's subprocess spawned there could be reaped before
# ProcessRunner waited on it, and the check crashed. Its connection pool also
# serves the heartbeat, so checks queued on connections until they timed out.
# The child has neither problem, and hands the report back over a pipe.
#
# Self-contained on purpose: `bin/worker-environment-smoke` runs it without
# booting Rails so an operator, or a Mac release cutover, can check a host
# before a worker process ever starts. Rails-only inputs (plugin-contributed
# checks, the prepare env forward list) are resolved only when Rails is loaded.
class WorkerEnvironmentSmoke
  REPORT_VERSION = 1
  DIAGNOSTIC_KEY = "environment_smoke".freeze
  REFRESH_INTERVAL_SECONDS = 15 * 60
  PASSED = "passed".freeze
  FAILED = "failed".freeze
  # Some checks failed, none of them essential: the worker keeps taking the
  # work that does not need the failed checks.
  DEGRADED = "degraded".freeze
  # Checks run this many at a time: each one's ProcessRunner registers its
  # process in the database, so running all of them at once needs as many
  # connections as there are checks.
  CONCURRENCY = 4
  # Every check carries its own timeout (at most Checks::COMPILE_TIMEOUT);
  # this bounds the whole forked run, a few rounds of the slowest.
  CHILD_TIMEOUT_SECONDS = 120

  # The forked child could not produce a report. The caller keeps the report
  # it had and tries again on the next heartbeat.
  ComputeFailed = Class.new(StandardError)

  # Mirrors Steps::Prepare::BASE_ENV_FORWARD: a check is only meaningful when
  # it runs with the environment the work it vouches for runs with. Inside
  # Rails the live list (including plugin-forwarded keys) is used instead.
  BASE_ENV_FORWARD = %w[
    HOME USER LOGNAME PATH TERM LANG LC_ALL LC_CTYPE TZ HOSTNAME TMPDIR SHELL
    MISE_DATA_DIR
  ].freeze

  class << self
    # The report this process publishes. Computed once at boot (the first
    # capability snapshot) and refreshed by the heartbeat, so a repaired host
    # starts taking work again without a restart.
    def current
      @mutex ||= Mutex.new
      @mutex.synchronize { @current ||= compute }
    end

    def refresh!
      report = carry_forward(@current, compute)
      (@mutex ||= Mutex.new).synchronize { @current = report }
    end

    # A check that only timed out right after a genuine pass keeps that pass
    # for this one round, marked carried_forward. A timeout is no evidence the
    # toolchain went missing: a host-wide stall once timed out every Linux
    # worker's compile checks in the same round, which took the whole pool off
    # landing work for a refresh interval and failed the trains dispatched in
    # it. A second timeout in a row, or a first report that times out, still
    # fails, so a check that really hangs stops the worker one round later.
    def carry_forward(previous, report)
      return report unless previous.is_a?(Hash) && report.is_a?(Hash) && report["checks"].is_a?(Hash)

      prior_checks = previous["checks"].to_h
      checks = report["checks"].to_h do |name, result|
        prior = prior_checks[name]
        if carry_forward_check?(result, prior)
          [ name, prior.merge("carried_forward" => true, "timed_out_reason" => result["reason"], "duration_ms" => result["duration_ms"]).compact ]
        else
          [ name, result ]
        end
      end
      return report if checks == report["checks"]

      failed, status = summarize(checks)
      report.merge("checks" => checks, "failed" => failed, "status" => status)
    end

    def carry_forward_check?(result, prior)
      result.is_a?(Hash) && result["status"] == FAILED && result["timed_out"] &&
        prior.is_a?(Hash) && prior["status"] == PASSED && !prior["carried_forward"]
    end

    # => [failed check names, report status] for a set of check results.
    def summarize(results)
      failed = results.select { |_name, result| result["status"] == FAILED }.keys.sort
      status = if failed.empty? then PASSED
      elsif failed.any? { |name| results.dig(name, "essential") } then FAILED
      else DEGRADED
      end
      [ failed, status ]
    end

    # The report for this host: in a forked child wherever this process
    # publishes one (see the class comment), in process otherwise.
    def compute
      isolate? ? compute_in_child : new.call
    end

    def isolate?(env: ENV)
      Process.respond_to?(:fork) && publishable?(env: env)
    end

    # Runs the checks in a forked child and returns its report. The child
    # inherits only the forking thread -- not Solid Queue's reaping loop --
    # and Active Record gives it pools of its own. Its own exit status is not
    # needed, so it does not matter whether Process.detach or the supervisor
    # reaps it. exit! skips the at_exit hooks the child inherited, such as the
    # instance supervisor's, which would mark this worker finished.
    def compute_in_child(timeout: CHILD_TIMEOUT_SECONDS)
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        payload = begin
          JSON.generate(new.call)
        rescue Exception => e # rubocop:disable Lint/RescueException -- the child must always answer
          JSON.generate("compute_error" => "#{e.class}: #{e.message}")
        end
        writer.write(payload)
        writer.close
        disconnect_child_connections
        exit!(0)
      end
      writer.close
      Process.detach(pid)
      report = JSON.parse(read_child_report(reader, pid, timeout))
      raise ComputeFailed, report.fetch("compute_error") if report.key?("compute_error")

      report
    rescue JSON::ParserError => e
      raise ComputeFailed, "the environment check child returned no report: #{e.message}"
    ensure
      reader&.close
      writer&.close unless writer.nil? || writer.closed?
    end

    def refresh_if_stale!(now: Time.now)
      report = @current
      return refresh! if report.nil?

      observed = Time.iso8601(report["observed_at"].to_s) rescue nil
      return report if observed && now - observed < REFRESH_INTERVAL_SECONDS

      refresh!
    end

    def reset!
      @current = nil
    end

    def read_child_report(reader, pid, timeout)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      output = +""
      loop do
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if remaining <= 0 || !reader.wait_readable(remaining)
          Process.kill(:KILL, pid) rescue nil
          raise ComputeFailed, "the environment checks did not finish within #{timeout}s"
        end
        chunk = reader.read_nonblock(64 * 1024, exception: false)
        break if chunk.nil?

        output << chunk unless chunk == :wait_readable
      end
      output
    end

    def disconnect_child_connections
      ActiveRecord::Base.connection_handler.clear_all_connections! if defined?(ActiveRecord::Base)
    rescue StandardError
      nil
    end

    # Only worker processes publish a report. Web pods do not run work, and
    # the test suite must not shell out to the real toolchain from every spec
    # that builds a capability snapshot.
    def publishable?(env: ENV)
      return false if env["SYRUS_WORKER_ENVIRONMENT_SMOKE"] == "0"
      return false if defined?(Rails) && Rails.respond_to?(:env) && Rails.env.test?

      env.fetch("SYRUS_ROLE", "") == "worker"
    end

    # => names of checks this report says failed. A missing or malformed report
    # fails nothing: "unknown" must never read as "broken".
    def failed_checks(report)
      return [] unless report.is_a?(Hash)

      Array(report["failed"]).map(&:to_s)
    end

    # The failed checks among `required` -- what stops this worker from taking
    # a given step.
    def blocking_failures(report, required)
      failed_checks(report) & Array(required).map(&:to_s)
    end

    def failure_reasons(report, names)
      checks = report.is_a?(Hash) ? report["checks"].to_h : {}
      Array(names).to_h { |name| [ name, checks.dig(name, "reason").to_s ] }
    end

    def prepare_env_keys
      if defined?(Steps::Prepare) && Steps::Prepare.respond_to?(:prep_env_forward)
        Steps::Prepare.prep_env_forward
      else
        BASE_ENV_FORWARD
      end
    rescue StandardError
      BASE_ENV_FORWARD
    end

    def data_root(env: ENV)
      env["SYRUS_DATA_ROOT"] || File.expand_path("~/.syrus")
    end
  end

  def initialize(checks: nil, shell: Shell.new, env: ENV, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
    @shell = shell
    @env = env
    @clock = clock
    @checks = checks || Checks.default(env: env, data_root: self.class.data_root(env: env))
  end

  def call
    started = @clock.call
    child_env = child_environment
    results = run_checks(child_env)
    failed, status = self.class.summarize(results)

    {
      "version" => REPORT_VERSION,
      "status" => status,
      "observed_at" => Time.now.utc.iso8601,
      "duration_ms" => ((@clock.call - started) * 1000).round,
      "failed" => failed,
      "checks" => results
    }
  end

  private

  def run_checks(child_env)
    queue = Queue.new
    @checks.each { |check| queue << check }
    queue.close
    results = {}
    lock = Mutex.new
    Array.new([ CONCURRENCY, @checks.size ].min) do
      Thread.new do
        while (check = queue.pop)
          result = run_check(check, child_env)
          lock.synchronize { results[check.name] = result }
        end
      end
    end.each(&:join)
    results
  end

  def run_check(check, child_env)
    started = @clock.call
    result = check.call(shell: @shell, env: child_env)
    result.merge("duration_ms" => ((@clock.call - started) * 1000).round)
  rescue StandardError => e
    { "status" => FAILED, "reason" => "check raised #{e.class}: #{e.message}", "duration_ms" => ((@clock.call - started) * 1000).round }
  end

  def child_environment
    self.class.prepare_env_keys.each_with_object({}) do |key, env|
      env[key] = @env[key] if @env[key]
    end
  end
end
