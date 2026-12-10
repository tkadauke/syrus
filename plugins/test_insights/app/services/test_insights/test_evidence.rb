module TestInsights
  # Supplies per-run test evidence to core's main-branch failure classifier.
  #
  # The classifier distinguishes a grader failure inherited from a broken base
  # branch from one this PR introduced, and does that far more precisely when
  # it can diff failing test identities than when it can only compare pass/fail.
  # It already had a coarser fallback for repositories with no test data, so
  # core degrades to that when this plugin is absent rather than depending on it.
  class TestEvidence
    FAILURE_STATUSES = %w[failed error].freeze
    FAILURE_MESSAGE_SNIPPET_BYTES = 300

    def self.test_case_count(run:, grader_name:)
      return 0 if run.nil?

      TestCase.joins(:test_run)
              .where(test_insight_runs: { run_id: run.id, grader_name: grader_name })
              .count
    end

    def self.failed_test_identities(run:, grader_name:)
      return [] if run.nil?

      TestCase.joins(:test_run)
              .where(test_insight_runs: { run_id: run.id, grader_name: grader_name }, status: FAILURE_STATUSES)
              .pluck(:suite_name, :name)
              .map { |suite_name, name| [ suite_name, name ].join(0.chr) }
              .uniq
              .sort
    end

    def self.failed_test_cases(run:, grader_name:)
      return [] if run.nil?

      failed_test_case_scope(run: run, grader_name: grader_name)
              .map { |test_case| failed_test_case_payload(test_case) }
              .uniq
              .sort_by { |test_case| test_case.fetch("identity") }
    end

    def self.failed_test_summary(run:, grader_name:, limit:)
      return { "failed_count" => 0, "failures" => [] } if run.nil?

      scope = failed_test_case_scope(run: run, grader_name: grader_name)
      {
        "failed_count" => scope.unscope(:select).count,
        "failures" => scope.order(:suite_name, :name, :id).limit(limit).map { |test_case| failed_test_case_payload(test_case) }
      }
    end

    # A dismissal may only interpret the grader's nonzero exit as test-caused
    # when the persisted aggregate and every persisted case agree. Missing or
    # partial JUnit therefore fails closed instead of letting the few parsed
    # failures stand in for the whole command result.
    def self.grader_failure_explained_by_tests?(run:, grader_name:, failed_test_cases:)
      test_run = TestRun.find_by(run: run, grader_name: grader_name)
      return false unless test_run

      cases = test_run.test_cases.to_a
      return false unless cases.size == test_run.total_count.to_i

      failures = cases.select { |test_case| FAILURE_STATUSES.include?(test_case.status) }
      return false unless failures.size == test_run.failed_count.to_i + test_run.error_count.to_i

      expected = Array(failed_test_cases).map { |test_case| [ test_case["suite_name"], test_case["name"] ] }.uniq.sort
      actual = failures.map { |test_case| [ test_case.suite_name, test_case.name ] }.uniq.sort
      actual == expected
    end

    # First line only, byte-bounded -- this rides inline in the job detail
    # payload, not behind a click like the full grade log, so it must stay
    # short regardless of how verbose the underlying matcher failure was.
    def self.failure_message_snippet(message)
      return nil if message.blank?

      message.to_s.lines.first.to_s.strip.safe_byteslice(0, FAILURE_MESSAGE_SNIPPET_BYTES)
    end

    def self.failed_test_case_scope(run:, grader_name:)
      TestCase.joins(:test_run)
        .where(test_insight_runs: { run_id: run.id, grader_name: grader_name }, status: FAILURE_STATUSES)
        .select(:repository_id, :suite_name, :name, :file_path, :failure_message, :test_identity_id)
    end

    def self.failed_test_case_payload(test_case)
      {
        "suite_name" => test_case.suite_name,
        "name" => test_case.name,
        "file_path" => test_case.file_path,
        "identity" => [ test_case.suite_name, test_case.name ].join(0.chr),
        "failure_message" => failure_message_snippet(test_case.failure_message),
        "app_path" => "/repositories/#{test_case.repository_id}/plugin/tests?test_id=#{test_case.test_identity_id}"
      }
    end

    # Backs Adjudicators::KnownFlakyFailure. Delegates entirely to
    # TestCase.flakiness_score, which already excludes self-repaired loop
    # failures (`.scored`) and can omit the workflow currently being
    # adjudicated -- this must not reimplement that filtering.
    def self.flakiness_score(repository:, suite_name:, name:, exclude_workflow: nil)
      return nil if repository.nil? || suite_name.blank? || name.blank?

      TestCase.flakiness_score(repository: repository, suite_name: suite_name, name: name, exclude_workflow: exclude_workflow)
    end

    # A flaky identity is not enough: only the same failure mode may be
    # dismissed. Compare the bounded signature used by failed_test_cases so
    # current and historical evidence have identical normalization.
    def self.historical_failure_signatures(repository:, suite_name:, name:, exclude_workflow: nil)
      scope = TestCase.score_scope_for(
        repository: repository, suite_name: suite_name, name: name, exclude_workflow: exclude_workflow
      ).scored.failure_like.where.not(failure_message: [ nil, "" ])
      scope.limit(TestCase::FLAKINESS_LOOKBACK).pluck(:failure_message)
           .filter_map { |message| failure_message_snippet(message) }.uniq
    end

    # Backs Adjudicators::IsolatedReproDismissal. Writes into
    # test_insight_isolated_repro_attempts, an entirely separate table from
    # test_insight_cases -- deliberately: TestCase.flakiness_score's `scored`
    # pool must never be diluted by a deliberate single-example repro
    # attempt, which is a different kind of evidence than a grader execution.
    # A plain writer: IsolatedReproRecorder (core) has already validated the
    # SHA and the failing-test match before calling this.
    def self.record_isolated_repro!(repository:, grader_name:, suite_name:, name:, sha:, reproduced:, command:, output:,
                                     exit_status: nil, job: nil, workflow: nil, run: nil)
      IsolatedReproAttempt.create!(
        repository: repository,
        job_id: job&.id,
        workflow_id: workflow&.id,
        run_id: run&.id,
        grader_name: grader_name.to_s,
        suite_name: TestCase.truncate_string_column(suite_name),
        name: TestCase.truncate_string_column(name),
        sha: sha.to_s,
        reproduced: !!reproduced,
        command: IsolatedReproAttempt.truncate_command(command),
        output: IsolatedReproAttempt.truncate_output(output),
        exit_status: exit_status
      )
      nil
    end

    # Returns nil when no isolated repro record exists for this exact
    # (suite_name, name, sha) -- "cannot tell," not "reproduced." When
    # multiple records exist (an agent re-ran the repro), any attempt that
    # reproduced wins over later ones that did not: each attempt is run by
    # Syrus at the graded SHA, so a reproduction is real, and letting a later
    # pass override it would let retries launder the failure (NY60 A;
    # formal/SyrusModel/IsolatedRepro.lean). Otherwise the most recent wins.
    def self.isolated_repro_evidence(repository:, suite_name:, name:, sha:)
      return nil if repository.nil? || suite_name.blank? || name.blank? || sha.blank?

      record = IsolatedReproAttempt.for_lookup(repository: repository, suite_name: suite_name, name: name, sha: sha)
                                    .order(reproduced: :desc, created_at: :desc, id: :desc)
                                    .first
      return nil unless record

      {
        reproduced: record.reproduced,
        recorded_at: record.created_at,
        command: record.command,
        grader_name: record.grader_name
      }
    end
  end
end
