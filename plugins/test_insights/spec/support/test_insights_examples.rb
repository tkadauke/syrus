module TestInsightsExamples
  def prepare_identity_search
    SyrusSearchDatabaseTasks.prepare!
    TestInsights::SearchIndex.delete_all
  end

  def ingest_identities(count, samples: 1)
    cases = (count * samples).times.map do |index|
      JunitXmlParser::ParsedCase.new(
        name: "case #{index % count}", suite_name: "Suite", status: "passed", duration_ms: 100,
        file_path: nil, output: nil, failure_message: nil, failure_backtrace: nil
      )
    end
    report = JunitXmlParser::ParsedRun.new(
      total_count: cases.size, passed_count: cases.size, failed_count: 0, skipped_count: 0,
      error_count: 0, duration_ms: cases.size * 100, cases: cases
    )
    run = Factories.job_with_run.initial_run
    TestInsights::Ingester.new(run: run, grader_name: "rspec", parsed_run: report).ingest!
    TestInsights::TestIdentity.where(repository: run.job.repository).order(:id).ids
  end

  def prepare_grader_checkout(workflow, directory)
    system("git", "init", "-q", "-b", "main", directory.to_s, exception: true)
    system("git", "-C", directory.to_s, "-c", "user.name=Test", "-c", "user.email=test@example.org",
      "commit", "-q", "--allow-empty", "-m", "base", exception: true)
    system("git", "-C", directory.to_s, "update-ref", "refs/remotes/origin/main", "HEAD", exception: true)
    allow(WorkflowWorkspace).to receive(:path_for).and_call_original
    allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(directory)
  end

  def insight_queries(pattern = /\bFROM [`"]?test_insight_cases\b/i)
    queries = []
    record = lambda do |*, payload|
      sql = payload[:sql].to_s
      queries << sql if payload[:name] != "SCHEMA" && sql.match?(pattern)
    end
    ActiveSupport::Notifications.subscribed(record, "sql.active_record") { yield }
    queries
  end
end
