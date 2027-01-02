require "rails_helper"

RSpec.describe "App API job test results", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user) }

  before { sign_in_as(user) }

  def parse_body = JSON.parse(response.body)

  def build_test_run(run:, grader_name: "rspec", **attrs)
    TestInsights::TestRun.create!(
      run: run,
      repository: repo,
      grader_name: grader_name,
      total_count: attrs.fetch(:total_count, 3),
      passed_count: attrs.fetch(:passed_count, 2),
      failed_count: attrs.fetch(:failed_count, 1),
      skipped_count: attrs.fetch(:skipped_count, 0),
      error_count: attrs.fetch(:error_count, 0),
      duration_ms: attrs.fetch(:duration_ms, nil)
    )
  end

  def build_test_case(test_run:, **attrs)
    TestInsights::TestCase.create!(
      test_run: test_run,
      repository: repo,
      name: attrs.fetch(:name, "it does something"),
      suite_name: attrs.fetch(:suite_name, "MySpec"),
      status: attrs.fetch(:status, "passed"),
      file_path: attrs.fetch(:file_path, nil),
      duration_ms: attrs.fetch(:duration_ms, nil),
      failure_message: attrs.fetch(:failure_message, nil),
      failure_backtrace: attrs.fetch(:failure_backtrace, nil),
      output: attrs.fetch(:output, nil)
    )
  end

  describe "GET /api/v1/app/jobs/:job_id/test_results" do
    it "binds a failing case to its grader revision and rejects replaced evidence" do
      job = Factories.job_with_run(user: user, repository: repo)
      run = job.initial_run
      run.update!(head_sha: "a" * 40)
      result = build_test_run(run: run)
      failed = build_test_case(test_run: result, status: "failed")
      path = "/api/v1/app/jobs/#{job.id}/test_results"
      get path, params: { paginate_cases: true }
      body = parse_body
      expect(body["test_runs"].first).to include("head_sha" => run.head_sha, "id" => result.id)
      expect(body.dig("suites", 0, "test_cases", 0)).to include("id" => failed.id, "test_run_id" => result.id)
      expect(body["repository_id"]).to eq(repo.id)
      result.update!(duration_ms: 10)
      get path, params: { paginate_cases: true, revision: body.fetch("revision") }
      expect(response).to have_http_status(:conflict)
    end

    it "pairs cases by identity within the authorized Job and rejects an unrelated baseline" do
      job = Factories.job_with_run(user: user, repository: repo)
      base = build_test_run(run: job.initial_run)
      step = Step.create!(workflow: job.workflows.first, kind: "implement", position: 1, state: "queued")
      current = build_test_run(run: Factories.run(job: job, step: step, state: "skipped"))
      identity = TestInsights::TestIdentity.create!(repository: repo, suite_name: "MySpec", name: "same",
        fingerprint: TestInsights::TestIdentity.fingerprint_for(suite_name: "MySpec", name: "same"))
      build_test_case(test_run: base, name: "same", duration_ms: 15).update!(test_identity: identity)
      build_test_case(test_run: current, name: "same", duration_ms: 31, status: "failed").update!(test_identity: identity)
      path = "/api/v1/app/jobs/#{job.id}/test_results"
      get path, params: { paginate_cases: true }
      query = { paginate_cases: true, result: current.id, baseline: base.id, revision: parse_body.fetch("revision") }
      get path, params: query
      expect(parse_body.fetch("comparison").sole).to include("previous" => { "duration_ms" => 15, "status" => "passed" },
        "latest" => { "duration_ms" => 31, "status" => "failed" })
      unrelated = build_test_run(run: Factories.job_with_run(user: user, repository: repo).initial_run)
      get path, params: query.merge(baseline: unrelated.id)
      expect(response).to have_http_status(:conflict)
    end

    it "returns empty test_runs when no test runs exist for the job" do
      job = Factories.job_with_run(user: user, repository: repo)

      get "/api/v1/app/jobs/#{job.id}/test_results", params: { include_suites: true }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["job_id"]).to eq(job.id)
      expect(body["workflow_id"]).to be_nil
      expect(body["test_runs"]).to eq([])
    end

    it "returns grader summaries without suites by default" do
      job = Factories.job_with_run(user: user, repository: repo)
      test_run = build_test_run(run: job.initial_run)
      build_test_case(test_run: test_run, status: "failed", failure_message: "large detail")

      get "/api/v1/app/jobs/#{job.id}/test_results"

      expect(parse_body.dig("test_runs", 0)).not_to have_key("suites")
      expect(parse_body.dig("truncation", "suites_included")).to be(false)
    end

    it "returns test runs from the latest workflow that has them" do
      job = Factories.job_with_run(user: user, repository: repo)
      run = job.initial_run
      test_run = build_test_run(run: run, grader_name: "rspec", total_count: 2, passed_count: 1, failed_count: 1)
      build_test_case(test_run: test_run, name: "passes", suite_name: "FooSpec", status: "passed")
      build_test_case(test_run: test_run, name: "fails", suite_name: "FooSpec", status: "failed",
                      failure_message: "expected true, got false", failure_backtrace: "spec/foo_spec.rb:10")

      get "/api/v1/app/jobs/#{job.id}/test_results", params: { include_suites: true }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["job_id"]).to eq(job.id)
      expect(body["workflow_id"]).to be_a(Integer)
      expect(body["test_runs"].size).to eq(1)

      tr = body["test_runs"].first
      expect(tr["grader_name"]).to eq("rspec")
      expect(tr["total_count"]).to eq(2)
      expect(tr["passed_count"]).to eq(1)
      expect(tr["failed_count"]).to eq(1)

      suite = tr["suites"].first
      expect(suite["suite_name"]).to eq("FooSpec")
      expect(suite["test_cases"].size).to eq(2)

      failed_case = suite["test_cases"].find { |tc| tc["status"] == "failed" }
      expect(failed_case["failure_message"]).to eq("expected true, got false")
      expect(failed_case["failure_backtrace"]).to eq("spec/foo_spec.rb:10")
    end

    it "groups test cases by suite_name" do
      job = Factories.job_with_run(user: user, repository: repo)
      run = job.initial_run
      test_run = build_test_run(run: run, total_count: 3, passed_count: 3, failed_count: 0)
      build_test_case(test_run: test_run, name: "a", suite_name: "AlphaSpec", status: "passed")
      build_test_case(test_run: test_run, name: "b", suite_name: "BetaSpec", status: "passed")
      build_test_case(test_run: test_run, name: "c", suite_name: "AlphaSpec", status: "passed")

      get "/api/v1/app/jobs/#{job.id}/test_results", params: { include_suites: true }

      suites = parse_body.dig("test_runs", 0, "suites")
      suite_names = suites.map { |s| s["suite_name"] }
      expect(suite_names).to match_array([ "AlphaSpec", "BetaSpec" ])

      alpha = suites.find { |s| s["suite_name"] == "AlphaSpec" }
      expect(alpha["total_count"]).to eq(2)
      expect(alpha["test_cases"].size).to eq(2)
    end

    it "returns multiple test_runs ordered by grader_name" do
      job = Factories.job_with_run(user: user, repository: repo)
      run = job.initial_run
      build_test_run(run: run, grader_name: "rspec", total_count: 1, passed_count: 1, failed_count: 0)
      build_test_run(run: run, grader_name: "jest", total_count: 1, passed_count: 1, failed_count: 0)

      get "/api/v1/app/jobs/#{job.id}/test_results", params: { include_suites: true }

      grader_names = parse_body["test_runs"].map { |tr| tr["grader_name"] }
      expect(grader_names).to eq([ "jest", "rspec" ])
    end

    it "includes flakiness fields for test cases" do
      job = Factories.job_with_run(user: user, repository: repo)
      run = job.initial_run
      test_run = build_test_run(run: run, total_count: 1, passed_count: 1, failed_count: 0)

      # Build history: 2 passes and 1 failure for this test
      build_test_case(test_run: test_run, name: "flaky spec", suite_name: "S", status: "passed")
      build_test_case(test_run: test_run, name: "flaky spec", suite_name: "S", status: "failed")
      build_test_case(test_run: test_run, name: "flaky spec", suite_name: "S", status: "passed")

      get "/api/v1/app/jobs/#{job.id}/test_results", params: { include_suites: true }

      tc = parse_body.dig("test_runs", 0, "suites", 0, "test_cases", 0)
      expect(tc["flakiness_score"]).to be_a(Float).and(be > 0).and(be < 1)
      expect(tc["flakiness_failed_count"]).to eq(1)
      expect(tc["flakiness_total_count"]).to eq(3)
      expect(tc["flakiness_run_statuses"]).to be_an(Array).and(have_attributes(size: 3))
    end

    it "returns nil flakiness fields when test has no history beyond itself" do
      job = Factories.job_with_run(user: user, repository: repo)
      run = job.initial_run
      test_run = build_test_run(run: run, total_count: 1, passed_count: 1, failed_count: 0)
      build_test_case(test_run: test_run, name: "new test", suite_name: "S", status: "passed")

      # Only one record exists — score will be 0.0 (not flaky), but fields should still be present
      get "/api/v1/app/jobs/#{job.id}/test_results", params: { include_suites: true }

      tc = parse_body.dig("test_runs", 0, "suites", 0, "test_cases", 0)
      expect(tc).to have_key("flakiness_score")
      expect(tc).to have_key("flakiness_run_statuses")
    end

    it "returns 404 for a job belonging to another user" do
      other_user = Factories.user
      job = Factories.job_with_run(user: other_user, repository: Factories.repository(user: other_user))

      get "/api/v1/app/jobs/#{job.id}/test_results", params: { include_suites: true }

      expect(response).to have_http_status(:not_found)
    end

    it "returns test results for a repository collaborator who does not own the job" do
      owner = Factories.user(email_address: "owner@example.com")
      shared_repo = Factories.repository(user: owner)
      collaborator = Factories.user(email_address: "collaborator@example.com")
      shared_repo.repository_memberships.create!(user: collaborator, role: "read")
      job = Factories.job_with_run(user: owner, repository: shared_repo)
      test_run = TestInsights::TestRun.create!(
        run: job.initial_run,
        repository: shared_repo,
        grader_name: "rspec",
        total_count: 1,
        passed_count: 1,
        failed_count: 0,
        skipped_count: 0,
        error_count: 0
      )
      TestInsights::TestCase.create!(
        test_run: test_run,
        repository: shared_repo,
        name: "works for collaborators",
        suite_name: "SharedSpec",
        status: "passed"
      )
      sign_in_as(collaborator)

      get "/api/v1/app/jobs/#{job.id}/test_results", params: { include_suites: true }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["job_id"]).to eq(job.id)
      expect(body.dig("test_runs", 0, "suites", 0, "test_cases", 0, "name")).to eq("works for collaborators")
    end

    it "returns test results for a team-granted repository user who does not own the job" do
      owner = Factories.user(email_address: "team-owner@example.com")
      shared_repo = Factories.repository(user: owner)
      teammate = Factories.user(email_address: "teammate@example.com")
      team = Team.create!(name: "Test Insights Readers")
      team.team_memberships.create!(user: teammate, role: "member")
      team.team_repositories.create!(repository: shared_repo, role: "read")
      job = Factories.job_with_run(user: owner, repository: shared_repo)
      TestInsights::TestRun.create!(
        run: job.initial_run,
        repository: shared_repo,
        grader_name: "rspec",
        total_count: 0,
        passed_count: 0,
        failed_count: 0,
        skipped_count: 0,
        error_count: 0
      )
      sign_in_as(teammate)

      get "/api/v1/app/jobs/#{job.id}/test_results", params: { include_suites: true }

      expect(response).to have_http_status(:ok)
      expect(parse_body["job_id"]).to eq(job.id)
    end

    it "returns test cases with all expected fields" do
      job = Factories.job_with_run(user: user, repository: repo)
      run = job.initial_run
      test_run = build_test_run(run: run, duration_ms: 1234)
      build_test_case(
        test_run: test_run, name: "does it", suite_name: "MySpec",
        status: "failed", file_path: "spec/my_spec.rb", duration_ms: 50,
        failure_message: "oops", failure_backtrace: "line 1", output: "stdout output"
      )

      get "/api/v1/app/jobs/#{job.id}/test_results", params: { include_suites: true }

      tc = parse_body.dig("test_runs", 0, "suites", 0, "test_cases", 0)
      expect(tc["name"]).to eq("does it")
      expect(tc["suite_name"]).to eq("MySpec")
      expect(tc["file_path"]).to eq("spec/my_spec.rb")
      expect(tc["status"]).to eq("failed")
      expect(tc["duration_ms"]).to eq(50)
      expect(tc["failure_message"]).to eq("oops")
      expect(tc["failure_backtrace"]).to eq("line 1")
      expect(tc["output"]).to eq("stdout output")

      tr = parse_body["test_runs"].first
      expect(tr["duration_ms"]).to eq(1234)
    end

    it "bounds returned suite cases using the requested case limit" do
      job = Factories.job_with_run(user: user, repository: repo)
      test_run = build_test_run(run: job.initial_run, total_count: 3, passed_count: 2, failed_count: 1)
      build_test_case(test_run: test_run, name: "failure", status: "failed")
      build_test_case(test_run: test_run, name: "pass one", status: "passed")
      build_test_case(test_run: test_run, name: "pass two", status: "passed")

      get "/api/v1/app/jobs/#{job.id}/test_results", params: { case_limit: 1, include_suites: true }

      body = parse_body
      cases = body.dig("test_runs", 0, "suites").flat_map { |suite| suite.fetch("test_cases") }
      expect(cases.map { |test_case| test_case.fetch("name") }).to eq([ "failure" ])
      expect(body.fetch("truncation")).to include(
        "case_limit" => 1,
        "suite_cases_returned" => 1,
        "suite_cases_omitted" => 2
      )
    end

    it "returns explicit case pagination and applies search, status, and suite filters" do
      job = Factories.job_with_run(user: user, repository: repo)
      test_run = build_test_run(run: job.initial_run, total_count: 3, passed_count: 2, failed_count: 1)
      build_test_case(test_run: test_run, name: "ordinary", suite_name: "Alpha", status: "passed")
      build_test_case(test_run: test_run, name: "late needle", suite_name: "Omega", status: "failed")
      build_test_case(test_run: test_run, name: "other", suite_name: "Omega", status: "passed")

      get "/api/v1/app/jobs/#{job.id}/test_results", params: {
        paginate_cases: true,
        page: 9,
        per_page: 1,
        search: "needle",
        status: "failed",
        suite: "Omega"
      }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.fetch("pagination")).to eq("page" => 1, "per_page" => 1, "filtered_total" => 1, "total_pages" => 1)
      expect(body.dig("suites", 0, "test_cases", 0, "name")).to eq("late needle")
      expect(body.dig("test_runs", 0)).to include("total_count" => 3, "passed_count" => 2, "failed_count" => 1)
      expect(body.fetch("available_suites")).to match_array([ "Alpha", "Omega" ])
    end
  end
end
