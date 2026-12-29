# One persisted outcome taxonomy for grader Steps and their collectors.
#
# A grader is `test_failed` only when Syrus holds a valid process exit status
# (an integer 0..255) AND captured
# evidence of the failure (log output, a log artifact, or a JUnit/JSON
# reference). Everything that merely means "we could not observe the tests
# run" -- missing exit status, worker death, setup or dependency-install
# failure, lost result transport, timeout --
# is never a source-code failure. Those are decided from runner-observed facts
# (exit status, signals, timeouts, run outcomes), never from the repository's
# own test output: a spec printing "database is locked" is still a test failure.
class GraderOutcome
  PASSED = "passed".freeze
  TEST_FAILED = "test_failed".freeze
  INFRASTRUCTURE_FAILED = "infrastructure_failed".freeze
  INCONCLUSIVE = "inconclusive".freeze
  CANCELLED = "cancelled".freeze
  ALL = [ PASSED, TEST_FAILED, INFRASTRUCTURE_FAILED, INCONCLUSIVE, CANCELLED ].freeze

  INFRASTRUCTURE_RUN_OUTCOMES = %w[worker_died disk_full].freeze

  Result = Data.define(:outcome, :reason, :evidence) do
    def to_h = { "outcome" => outcome, "reason" => reason, "evidence" => evidence }
    def test_failed? = outcome == TEST_FAILED
    def passed? = outcome == PASSED
  end

  class << self
    def for_step(step, failed_run: step.runs.where(state: "failed").reorder(created_at: :desc, id: :desc).first)
      call(
        details: step.details.to_h,
        state: step.state,
        run_outcome: failed_run&.agent_outcome.presence || failed_run&.run_failure_classification&.classification
      )
    end

    # Rank only failed attempts, including when the newest retry was cancelled.
    # Project ids first so the window sort never carries large Run payloads.
    def for_failed_steps(steps)
      return {} if steps.empty?

      ActiveRecord::Associations::Preloader.new(records: steps, associations: :step_detail_values).call
      ranked = Run.where(step_id: steps.map(&:id), state: "failed").reorder(nil)
        .select("id, ROW_NUMBER() OVER (PARTITION BY step_id ORDER BY created_at DESC, id DESC) AS attempt_rank")
      ids = Run.from(ranked, :ranked_runs).where("attempt_rank = 1").select("ranked_runs.id")
      latest = Run.where(id: ids).select(:id, :step_id, :agent_outcome)
        .preload(:run_failure_classification).index_by(&:step_id)
      steps.to_h { |step| [ step.id, for_step(step, failed_run: latest[step.id]) ] }
    end

    # `entry` is a collector iteration entry or Step details.
    def for_entry(entry)
      entry = entry.to_h.stringify_keys
      return Result.new(entry["outcome"], entry["outcome_reason"], {}) if ALL.include?(entry["outcome"])

      status = entry["status"].to_s
      state = status == "passed" ? "succeeded" : (status == "cancelled" ? "cancelled" : "failed")
      call(details: entry, state: state)
    end

    def call(details:, state:, run_outcome: nil)
      details = details.to_h.stringify_keys
      evidence = evidence_for(details, run_outcome)

      return result(PASSED, "grader_passed", evidence) if state.to_s == "succeeded"
      return result(CANCELLED, "grader_cancelled", evidence) if state.to_s == "cancelled" || cancelled?(details)
      return result(INFRASTRUCTURE_FAILED, "worker_died", evidence) if INFRASTRUCTURE_RUN_OUTCOMES.include?(run_outcome.to_s)
      return result(INCONCLUSIVE, "silent_timed_out", evidence) if silent_timed_out?(details)
      return result(INCONCLUSIVE, "timed_out", evidence) if timed_out?(details)

      return result(INCONCLUSIVE, "missing_exit_status", evidence) if details["exit_code"].nil?
      return result(INCONCLUSIVE, "invalid_exit_status", evidence) unless valid_exit_status?(details["exit_code"])
      return result(INCONCLUSIVE, "exit_status_zero_without_pass", evidence) if details["exit_code"].to_i.zero?
      return result(INCONCLUSIVE, "missing_failure_evidence", evidence) unless failure_evidence?(details)

      result(TEST_FAILED, "nonzero_exit_with_evidence", evidence)
    end

    def valid_exit_status?(value)
      return false if value.nil? || value == true || value == false
      return false unless value.is_a?(Integer) || value.to_s.match?(/\A\d+\z/)

      value.to_i.between?(0, 255)
    end

    private

    def result(outcome, reason, evidence) = Result.new(outcome, reason, evidence)

    def timed_out?(details)
      return true if details["timed_out"] == true || details["timed_out"].to_s == "true"

      !details.key?("timed_out") && details["exit_code"].to_i == GraderFailureSignal::TIMEOUT_EXIT_CODE
    end

    def silent_timed_out?(details)
      details["silent_timed_out"] == true || details["silent_timed_out"].to_s == "true"
    end

    def cancelled?(details)
      details["cancelled"] == true || details["operator_killed"] == true || details["stopped"] == true
    end

    def failure_evidence?(details)
      details["output"].to_s.strip.present? ||
        details["log_bytes"].to_i.positive? ||
        details["junit_output"].present? ||
        details["json_output"].present?
    end

    def evidence_for(details, run_outcome)
      {
        "command" => details["command"],
        "source_sha" => details["source_sha"] || details["commit_sha"],
        "worker" => details["worker"] || details["worker_id"],
        "exit_code" => details["exit_code"],
        "timed_out" => details["timed_out"],
        "silent_timed_out" => details["silent_timed_out"],
        "configured_timeout_s" => details["configured_timeout_s"],
        "duration_s" => details["duration_s"],
        "process_outcome" => details["process_outcome"],
        "cancelled" => details["cancelled"],
        "run_outcome" => run_outcome,
        "log_path" => details["log_path"],
        "junit_output" => details["junit_output"],
        "json_output" => details["json_output"]
      }.compact
    end
  end
end
