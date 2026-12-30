require "rails_helper"
require_relative "../../support/test_insights_examples"

RSpec.describe TestInsights::RunResults do
  include TestInsightsExamples

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }

  def build_test_run(run:, grader_name: "rspec", **attrs)
    TestInsights::TestRun.create!(
      run: run,
      repository: repository,
      grader_name: grader_name,
      total_count: attrs.fetch(:total_count, 1),
      passed_count: attrs.fetch(:passed_count, 1),
      failed_count: attrs.fetch(:failed_count, 0),
      skipped_count: attrs.fetch(:skipped_count, 0),
      error_count: attrs.fetch(:error_count, 0),
      duration_ms: attrs.fetch(:duration_ms, 100)
    )
  end

  def build_test_case(test_run:, **attrs)
    TestInsights::TestCase.create!(
      test_run: test_run,
      repository: repository,
      test_identity: attrs.fetch(:test_identity, nil),
      name: attrs.fetch(:name, "example"),
      suite_name: attrs.fetch(:suite_name, "ExampleSpec"),
      status: attrs.fetch(:status, "passed"),
      file_path: attrs.fetch(:file_path, "spec/example_spec.rb"),
      duration_ms: attrs.fetch(:duration_ms, 50),
      failure_message: attrs.fetch(:failure_message, nil),
      failure_backtrace: attrs.fetch(:failure_backtrace, nil),
      output: attrs.fetch(:output, nil)
    )
  end

  it "returns an empty job payload when no workflow has ingested tests" do
    job = Factories.job(user: user, repository: repository)

    payload = described_class.for_job(job: job)

    expect(payload).to include(job_id: job.id, job_slug: job.slug, workflow_id: nil, test_runs: [])
    expect(payload.fetch(:truncation)).to include(failed_error_cases_returned: 0, suites_included: false)
  end

  it "returns compact passing run summaries without suites by default" do
    job = Factories.job(user: user, repository: repository)
    run = job.initial_run
    test_run = build_test_run(run: run, total_count: 2, passed_count: 2, duration_ms: 250)
    build_test_case(test_run: test_run, name: "passes")

    payload = described_class.for_run(run: run)

    expect(payload).to include(job_id: job.id, workflow_id: run.workflow_id, run_id: run.id)
    expect(payload.fetch(:test_runs).first).to include(
      id: test_run.id,
      grader_name: "rspec",
      total_count: 2,
      passed_count: 2,
      failed_count: 0,
      duration_ms: 250,
      failed_error_cases: []
    )
    expect(payload.fetch(:test_runs).first).not_to have_key(:suites)
  end

  it "includes bounded failed and error cases with flakiness annotations" do
    job = Factories.job(user: user, repository: repository)
    run = job.initial_run
    identity = TestInsights::TestIdentity.create!(
      repository: repository,
      fingerprint: TestInsights::TestIdentity.fingerprint_for(suite_name: "FlakySpec", name: "fails sometimes"),
      suite_name: "FlakySpec",
      name: "fails sometimes"
    )
    test_run = build_test_run(run: run, total_count: 3, passed_count: 1, failed_count: 1, error_count: 1)
    build_test_case(test_run: test_run, test_identity: identity, suite_name: "FlakySpec", name: "fails sometimes", status: "passed")
    failing = build_test_case(test_run: test_run, test_identity: identity, suite_name: "FlakySpec", name: "fails sometimes", status: "failed", failure_message: "bad", output: "x" * 3.kilobytes)
    build_test_case(test_run: test_run, suite_name: "OtherSpec", name: "errors", status: "error", failure_message: "boom")

    payload = described_class.for_run(run: run, case_limit: 1)
    cases = payload.dig(:test_runs, 0, :failed_error_cases)

    expect(cases.map { |test_case| test_case.fetch(:id) }).to eq([ failing.id ])
    expect(cases.first.dig(:failure, :message, :text)).to eq("bad")
    expect(cases.first.dig(:failure, :output, :truncated)).to be(true)
    expect(cases.first.dig(:flakiness, :failed_count)).to eq(1)
    expect(cases.first.dig(:flakiness, :total_count)).to eq(2)
    expect(payload.fetch(:truncation)).to include(failed_error_cases_returned: 1, failed_error_cases_omitted: 1)
  end

  it "filters job results to the latest workflow with ingested tests and optional grader name" do
    job = Factories.job(user: user, repository: repository)
    older_run = job.initial_run
    older_test_run = build_test_run(run: older_run, grader_name: "rspec")
    build_test_case(test_run: older_test_run, name: "old")

    newer_workflow = Workflow.create!(job: job, trigger_kind: "retry", created_at: 1.hour.from_now)
    step = newer_workflow.steps.create!(kind: "implement", position: 0)
    newer_run = step.runs.create!(job: job, trigger_kind: "retry")
    build_test_run(run: newer_run, grader_name: "rspec")
    jest = build_test_run(run: newer_run, grader_name: "jest")
    build_test_case(test_run: jest, name: "new")

    payload = described_class.for_job(job: job, grader_name: "jest")

    expect(payload).to include(workflow_id: newer_workflow.id, run_id: nil, grader_name: "jest")
    expect(payload.fetch(:test_runs).map { |test_run| test_run.fetch(:grader_name) }).to eq([ "jest" ])
  end

  it "can include slow cases and full suite grouping" do
    job = Factories.job(user: user, repository: repository)
    run = job.initial_run
    test_run = build_test_run(run: run, total_count: 2, passed_count: 2)
    build_test_case(test_run: test_run, name: "fast", suite_name: "A", duration_ms: 10)
    build_test_case(test_run: test_run, name: "slow", suite_name: "A", duration_ms: 500)

    payload = described_class.for_run(run: run, include_slow_cases: true, include_suites: true, case_limit: 1)
    run_payload = payload.fetch(:test_runs).first

    expect(run_payload.fetch(:slow_cases).map { |test_case| test_case.fetch(:name) }).to eq([ "slow" ])
    expect(run_payload.fetch(:slow_cases_omitted)).to eq(1)
    expect(run_payload.dig(:suites, 0, :test_cases).map { |test_case| test_case.fetch(:name) }).to eq([ "fast" ])
    expect(payload.fetch(:truncation)).to include(slow_cases_returned: 1, slow_cases_omitted: 1, suites_included: true)
  end

  it "bounds suite cases and truncates legacy failure fields" do
    job = Factories.job(user: user, repository: repository)
    run = job.initial_run
    test_run = build_test_run(run: run, total_count: 4, passed_count: 3, failed_count: 1)
    failure = build_test_case(
      test_run: test_run,
      name: "failure",
      status: "failed",
      failure_message: "m" * 3.kilobytes,
      failure_backtrace: "b" * 3.kilobytes,
      output: "o" * 3.kilobytes
    )
    3.times { |index| build_test_case(test_run: test_run, name: "pass #{index}") }

    payload = described_class.for_job(job: job, include_suites: true, case_limit: 2)
    run_payload = payload.fetch(:test_runs).first
    returned_cases = run_payload.fetch(:suites).flat_map { |suite| suite.fetch(:test_cases) }

    expect(returned_cases.size).to eq(2)
    expect(returned_cases.first.fetch(:id)).to eq(failure.id)
    expect(returned_cases.first.fetch(:failure_message).bytesize).to be <= described_class::FAILURE_SNIPPET_BYTES
    expect(returned_cases.first.fetch(:failure_backtrace).bytesize).to be <= described_class::FAILURE_SNIPPET_BYTES
    expect(returned_cases.first.fetch(:output).bytesize).to be <= described_class::FAILURE_SNIPPET_BYTES
    expect(run_payload.dig(:suites, 0, :total_count)).to eq(4)
    expect(payload.fetch(:truncation)).to include(suite_cases_returned: 2, suite_cases_omitted: 2)
  end

  it "batch-loads cases and suite counts across test runs" do
    job = Factories.job(user: user, repository: repository)
    add_run = lambda do |index|
      test_run = build_test_run(run: job.initial_run, grader_name: "grader #{index}", total_count: 2, passed_count: 1, failed_count: 1)
      build_test_case(test_run: test_run, name: "failure #{index}", status: "failed")
      build_test_case(test_run: test_run, name: "pass #{index}")
    end

    add_run.call(0)
    one = insight_queries { described_class.for_job(job: job, include_suites: true) }
    (1..4).each { |index| add_run.call(index) }
    many = insight_queries do
      payload = described_class.for_job(job: job, include_suites: true)
      runs = payload.fetch(:test_runs)
      expect(runs.pluck(:grader_name)).to match_array(5.times.map { |index| "grader #{index}" })
      runs.each do |run|
        expect(run.fetch(:suites).sole).to include(total_count: 2, passed_count: 1, failed_count: 1)
      end
    end

    expect(many.size).to be <= one.size
  end

  it "bounds the case records loaded per run as more cases fall outside the suite limit" do
    job = Factories.job(user: user, repository: repository)
    limit = 2
    runs = %w[rspec jest].map do |grader|
      build_test_run(run: job.initial_run, grader_name: grader, total_count: 3, passed_count: 3)
    end

    measure = lambda do |total|
      loaded = 0
      count_cases = lambda do |*, event|
        loaded += event.fetch(:record_count) if event[:class_name] == TestInsights::TestCase.name
      end
      payload = ActiveSupport::Notifications.subscribed(count_cases, "instantiation.active_record") do
        described_class.for_job(job: job, include_suites: true, case_limit: limit)
      end
      expect(payload.fetch(:test_runs).pluck(:id)).to match_array(runs.map(&:id))
      payload.fetch(:test_runs).each do |run|
        suite = run.fetch(:suites).sole
        expect(suite).to include(total_count: total, passed_count: total)
        expect(suite.fetch(:test_cases).size).to eq(limit)
      end
      loaded
    end

    runs.each { |run| 3.times { |i| build_test_case(test_run: run, name: "case #{i}") } }
    small = measure.call(3)
    runs.each do |run|
      (3...30).each { |i| build_test_case(test_run: run, name: "case #{i}") }
      run.update!(total_count: 30, passed_count: 30)
    end
    expect(measure.call(30)).to be <= small
  end

  it "paginates and filters all cases while preserving complete run aggregates" do
    job = Factories.job(user: user, repository: repository)
    test_run = build_test_run(run: job.initial_run, total_count: 674, passed_count: 672, failed_count: 1, error_count: 1)
    now = Time.current
    rows = 674.times.map do |index|
      {
        test_run_id: test_run.id,
        repository_id: repository.id,
        name: index == 620 ? "late searchable case" : format("case %03d", index),
        suite_name: index == 620 ? "ZuluSuite" : "Suite #{index / 25}",
        file_path: "spec/suite_#{index / 25}_spec.rb",
        status: index == 620 ? "failed" : index == 621 ? "error" : "passed",
        created_at: now,
        updated_at: now
      }
    end
    TestInsights::TestCase.insert_all!(rows)

    first = described_class.for_job(job: job, paginate_cases: true, per_page: 50)
    later = described_class.for_job(job: job, paginate_cases: true, page: 14, per_page: 50)
    searched = described_class.for_job(job: job, paginate_cases: true, search: "late searchable")
    filtered = described_class.for_job(job: job, paginate_cases: true, statuses: "failed", suite_name: "ZuluSuite")

    expect(first.fetch(:pagination)).to eq(page: 1, per_page: 50, filtered_total: 674, total_pages: 14)
    expect(first.fetch(:suites).sum { |suite| suite.fetch(:test_cases).size }).to eq(50)
    expect(first.dig(:test_runs, 0)).to include(total_count: 674, passed_count: 672, failed_count: 1, error_count: 1)
    expect(first.fetch(:available_suites)).to include("ZuluSuite")
    expect(later.fetch(:suites).flat_map { |suite| suite.fetch(:test_cases) }.map { |test_case| test_case.fetch(:name) }).to include("late searchable case")
    expect(searched.fetch(:pagination)).to include(filtered_total: 1)
    expect(searched.dig(:suites, 0, :test_cases, 0, :name)).to eq("late searchable case")
    expect(filtered.fetch(:pagination)).to include(page: 1, filtered_total: 1)
    expect(filtered.dig(:suites, 0)).to include(total_count: 1, visible_count: 1)
  end

  it "loads only the requested page of case records" do
    job = Factories.job(user: user, repository: repository)
    test_run = build_test_run(run: job.initial_run, total_count: 120, passed_count: 120)
    120.times { |index| build_test_case(test_run: test_run, name: "case #{index}", suite_name: "Suite #{index / 20}") }
    page_queries = lambda do |size|
      insight_queries do
        payload = described_class.for_job(job: job, paginate_cases: true, per_page: size)
        expect(payload.fetch(:suites).sum { |suite| suite.fetch(:test_cases).size }).to eq(size)
      end
    end

    small = page_queries.call(10)
    large = page_queries.call(50)
    expect(large.grep(/LIMIT/)).not_to be_empty
    expect(large.size).to be <= small.size
  end

  it "degrades a malformed test run instead of failing the whole payload" do
    job = Factories.job(user: user, repository: repository)
    run = job.initial_run
    test_run = build_test_run(run: run)
    build_test_case(test_run: test_run, name: "passes")
    allow_any_instance_of(TestInsights::TestRun).to receive(:run).and_raise(RuntimeError, "boom")

    payload = described_class.for_run(run: run)

    row = payload.fetch(:test_runs).first
    expect(row.fetch(:error_serializing)).to include("boom")
    expect(row.fetch(:id)).to eq(test_run.id)
    expect(row.fetch(:type)).to eq("TestRun")
  end
end
