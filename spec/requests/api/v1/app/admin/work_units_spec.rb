require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/work_units", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user }
  let_it_be(:other_user) { Factories.user }
  let(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:other_repo) { Factories.repository(user: other_user, owner: "acme", name: "elsewhere") }

  before do
    WorkUnitMember.delete_all
    WorkUnitLock.delete_all
    WorkUnit.delete_all
    WorkIntent.delete_all
  end

  def parse_body
    JSON.parse(response.body)
  end

  it "requires an admin user" do
    user.update!(global_role: "user")
    sign_in_as(user)

    get "/api/v1/app/admin/work_units"

    expect(response).to have_http_status(:forbidden)
  end

  it "lists intents and units across users with job and workflow links" do
    sign_in_as(admin)
    first = work_unit_fixture(user: user, repository: repo, issue_number: 10, kind: "initial")
    second = work_unit_fixture(user: other_user, repository: other_repo, issue_number: 11, kind: "ci_failure")
    AppSetting.current.update!(show_work_unit_debug: true)

    get "/api/v1/app/admin/work_units"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("settings", "show_work_unit_debug")).to be true
    expect(body.dig("filter_schema").map { |field| field["field"] }).to include("intent_state", "intent_kind", "unit_state", "unit_kind", "job_id", "workflow_id")
    expect(body.dig("intents").map { |intent| intent["id"] }).to include(first.fetch(:intent).id, second.fetch(:intent).id)

    serialized = body.fetch("intents").find { |intent| intent["id"] == first.fetch(:intent).id }
    expect(serialized).to include(
      "kind" => "initial",
      "label" => "Initial implementation",
      "state" => "requested",
      "repository" => include("slug" => "acme/widgets"),
      "actor" => include("id" => user.id)
    )
    expect(serialized.fetch("jobs")).to include(include("id" => first.fetch(:job).id, "path" => "/jobs/#{first.fetch(:job).id}"))
    expect(serialized.fetch("units")).to include(
      include(
        "id" => first.fetch(:unit).id,
        "workflow" => include(
          "id" => first.fetch(:workflow).id,
          "path" => "/jobs/#{first.fetch(:job).id}?tab=workflows#workflow-#{first.fetch(:workflow).id}"
        )
      )
    )
    expect(serialized.fetch("debug")).to include("delivery_track", "wait_details", "source_repository", "target_repository")
    expect(serialized.fetch("units").first.fetch("debug")).to include("kind", "scope_type", "blocked_details", "created_at", "repository")
  end

  it "omits intent and unit debug fields when work unit debug is disabled" do
    sign_in_as(admin)
    fixture = work_unit_fixture(user: user, repository: repo, issue_number: 17, kind: "initial")
    AppSetting.current.update!(show_work_unit_debug: false)

    get "/api/v1/app/admin/work_units"

    serialized = parse_body.fetch("intents").find { |intent| intent["id"] == fixture.fetch(:intent).id }
    expect(serialized).not_to have_key("debug")
    expect(serialized.fetch("units").first).not_to have_key("debug")
  end

  it "attributes provider availability blocks to the owning user's credential state" do
    sign_in_as(admin)
    user.update!(claude_oauth_token: "expired-claude")
    fixture = work_unit_fixture(user: user, repository: repo, issue_number: 16, kind: "initial")
    fixture.fetch(:unit).block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)
    ProviderAvailabilityEvidence.create!(
      user: user,
      provider: "claude",
      status: "auth_error",
      source: "usage_probe",
      observed_at: 7.hours.ago,
      http_status: 401,
      details: { message: "expired" }
    )
    App::ProviderAvailability.clear_cache!

    get "/api/v1/app/admin/work_units"

    serialized = parse_body.fetch("intents").find { |intent| intent["id"] == fixture.fetch(:intent).id }
    unit = serialized.fetch("units").find { |row| row["id"] == fixture.fetch(:unit).id }
    expect(unit.fetch("provider_availability")).to include(
      "provider" => "claude",
      "state" => "auth_error"
    )
    expect(unit.dig("provider_availability", "evidence", "current")).to include("http_status" => 401)
  end

  it "batches provider availability lookups for blocked units on the page" do
    sign_in_as(admin)
    3.times do |index|
      owner = Factories.user(email_address: "blocked-#{index}@example.com", claude_oauth_token: "expired-#{index}")
      repository = Factories.repository(user: owner, owner: "acme", name: "blocked-#{index}")
      fixture = work_unit_fixture(user: owner, repository: repository, issue_number: 30 + index, kind: "initial")
      fixture.fetch(:unit).block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)
      ProviderAvailabilityEvidence.create!(
        user: owner,
        provider: "claude",
        status: "auth_error",
        source: "usage_probe",
        observed_at: 7.hours.ago,
        http_status: 401,
        details: { message: "expired" }
      )
    end
    App::ProviderAvailability.clear_cache!

    metrics = capture_performance_budget do
      get "/api/v1/app/admin/work_units", params: { q: Filters::QueryParam.encode("and" => [ { "field" => "unit_state", "op" => "is", "value" => "blocked" } ]) }
    end

    expect(response).to have_http_status(:ok)
    evidence_queries = metrics.fetch(:queries).grep(/FROM "provider_availability_evidences"/)
    expect(evidence_queries.grep(/"provider_availability_evidences"."user_id" =/)).to be_empty
  end

  it "sorts and pages over narrow rows, loading full intents only for the page" do
    fixtures = Array.new(3) { |i| work_unit_fixture(user: user, repository: repo, issue_number: 20 + i, kind: "initial") }
    fixtures.each_with_index { |fixture, i| fixture.fetch(:intent).update_columns(requested_at: (10 - i).minutes.ago) }
    sorted_selects = sorted_intent_queries(per_page: 2, page: 1)

    expect(response).to have_http_status(:ok)
    expected = fixtures.map { |fixture| fixture.fetch(:intent).id }.reverse.first(2)
    expect(parse_body.fetch("intents").map { |intent| intent["id"] }).to eq(expected)
    # The ORDER BY query must not drag the JSON payload columns through the
    # sort; MySQL ran out of sort memory doing that on deep pages.
    expect(sorted_selects).not_to be_empty
    expect(sorted_selects).to all(satisfy { |sql| !sql.include?("work_intents.*") && !sql.include?("payload_artifacts") })
  end

  it "filters by job membership" do
    sign_in_as(admin)
    matching = work_unit_fixture(user: user, repository: repo, issue_number: 12, kind: "initial")
    work_unit_fixture(user: other_user, repository: other_repo, issue_number: 13, kind: "ci_failure")
    q = Filters::QueryParam.encode("and" => [ { "field" => "job_id", "op" => "is", "value" => matching.fetch(:job).id } ])

    get "/api/v1/app/admin/work_units", params: { q: q }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("intents").map { |intent| intent["id"] }).to eq([ matching.fetch(:intent).id ])
  end

  it "does not force distinct sorting for the unfiltered listing" do
    queries = sorted_intent_queries

    expect(queries).to all(satisfy { |sql| !sql.match?(/\bDISTINCT\b/i) })
    expect(queries).to include(a_string_matching(/ORDER BY work_intents.requested_at desc, work_intents.id desc/i))
  end

  it "paginates with a narrow projection before hydrating intent payloads" do
    queries = sorted_intent_queries(page: 30, per_page: 100)

    expect(queries).to all(satisfy { |sql| !sql.match?(/\*|payload_artifacts/i) })
    expect(queries).to include(a_string_matching(/SELECT work_intents.id, work_intents.requested_at/i))
    expect(queries).to include(a_string_matching(/LIMIT 100 OFFSET 2900/i))
    expect(parse_body.fetch("pagination")).to include("page" => 30, "per_page" => 100)
  end

  it "keeps distinct when joined filters can duplicate intents" do
    q = Filters::QueryParam.encode("and" => [ { "field" => "unit_state", "op" => "is", "value" => "running" } ])

    expect(sorted_intent_queries(q: q)).to include(a_string_matching(/SELECT DISTINCT .*JOIN work_units/i))
  end

  def sorted_intent_queries(params = {})
    sign_in_as(admin)
    # Include limit and offset values even on adapters that normally bind them.
    metrics = ActiveRecord::Base.connection_pool.with_connection do |connection|
      connection.unprepared_statement do
        capture_performance_budget { get "/api/v1/app/admin/work_units", params: params }
      end
    end
    expect(response).to have_http_status(:ok)
    metrics.fetch(:queries).map { |sql| sql.delete('"`') }.grep(/FROM work_intents\b.*ORDER BY/i)
  end

  it "loads joined unit filters without duplicate counts" do
    sign_in_as(admin)
    matching = work_unit_fixture(user: user, repository: repo, issue_number: 14, kind: "initial")
    WorkUnit.create!(
      work_intent: matching.fetch(:intent),
      kind: "ci_failure",
      state: "running",
      repository: repo,
      scope_type: "job",
      scope_id: matching.fetch(:job).id,
      started_at: Time.current
    )
    work_unit_fixture(user: other_user, repository: other_repo, issue_number: 15, kind: "ci_failure")
    q = Filters::QueryParam.encode("and" => [ { "field" => "unit_state", "op" => "is", "value" => "running" } ])

    get "/api/v1/app/admin/work_units", params: { q: q, sort: "state", direction: "asc" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("pagination", "total")).to eq(2)
    expect(body.fetch("intents").map { |intent| intent["id"] }).to contain_exactly(
      matching.fetch(:intent).id,
      WorkIntent.find_by!(kind: "ci_failure", repository: other_repo).id
    )
  end

  def work_unit_fixture(user:, repository:, issue_number:, kind:)
    job = Factories.job_with_run(user:, repository:, issue_number:, issue_title: "Do #{kind}",
      workflow_attrs: { trigger_kind: kind, state: "running", agent_provider: "claude", started_at: Time.current })
    workflow = job.workflows.sole
    unit = attach_work_unit(workflow, kind:)
    intent = unit.work_intent
    { job: job, workflow: workflow, intent: intent, unit: unit }
  end
end
