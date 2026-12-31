require "rails_helper"

RSpec.describe "API: /api/v1/app/filters", type: :request do
  def parse_body
    JSON.parse(response.body)
  end

  it "serves filter schemas with a private five-minute validator" do
    sign_in_as(Factories.user)

    get "/api/v1/app/filters/schema", params: { subject: "job" }
    etag = response.headers.fetch("ETag")
    expect(response.headers.fetch("Cache-Control")).to include("private", "max-age=300")

    get "/api/v1/app/filters/schema", params: { subject: "job" }, headers: { "If-None-Match" => etag }
    expect(response).to have_http_status(:not_modified)
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/filters/fk_options", params: { field: "job_id" }

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "localizes unknown filter fields in Latin" do
    user = Factories.user(locale: "la")
    sign_in_as(user)

    get "/api/v1/app/filters/fk_options", params: { field: "unknown" }

    expect(response).to have_http_status(:bad_request)
    expect(parse_body.dig("error", "code")).to eq("unknown_field")
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.filters.unknown_field", locale: :la))
  end

  it "returns normalized FK option payloads scoped to the current user" do
    user = Factories.user
    repo = Factories.repository(user: user)
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user)
    own = Factories.job_record(user: user, repository: repo, issue_number: 42, issue_title: "Find me")
    Factories.job_record(user: other_user, repository: other_repo, issue_number: 43, issue_title: "Find me elsewhere")
    sign_in_as(user)

    get "/api/v1/app/filters/fk_options", params: { field: "job_id", q: "Find me" }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to eq(
      "v" => 1,
      "options" => [
        { "value" => own.id, "label" => "#{own.slug} - Find me" }
      ]
    )
  end

  it "resolves explicit ids in bulk" do
    user = Factories.user
    repo = Factories.repository(user: user)
    old = Factories.job_record(user: user, repository: repo, issue_number: 7, issue_title: "Ancient task", created_at: 3.years.ago)
    recent = Factories.job_record(user: user, repository: repo, issue_number: 8, issue_title: "Recent task")
    sign_in_as(user)

    get "/api/v1/app/filters/fk_options", params: { field: "job_id", ids: [ old.id, recent.id ] }

    expect(response).to have_http_status(:ok)
    expect(parse_body["options"]).to contain_exactly(
      { "value" => old.id, "label" => "#{old.slug} - Ancient task" },
      { "value" => recent.id, "label" => "#{recent.slug} - Recent task" }
    )
  end

  it "searches jobs by title but not by issue number or branch name" do
    user = Factories.user
    repo = Factories.repository(user:)
    by_title = Factories.job_record(user:, repository: repo, issue_number: 10, issue_title: "Add typeahead")
    by_number = Factories.job_record(user:, repository: repo, issue_number: 99, issue_title: "Unrelated")
    by_branch = Factories.job_record(user:, repository: repo, issue_number: 11, issue_title: "Branch match", branch_name: "syrus/fk-options")
    Factories.job_record(user:, repository: repo, issue_number: 100, issue_title: "99 bottles")
    sign_in_as(user)

    get "/api/v1/app/filters/fk_options", params: { field: "job_id", q: "typeahead" }
    expect(parse_body["options"].map { |row| row["value"] }).to eq([ by_title.id ])

    get "/api/v1/app/filters/fk_options", params: { field: "job_id", q: "99" }
    expect(parse_body["options"].map { |row| row["value"] }).not_to include(by_number.id)

    get "/api/v1/app/filters/fk_options", params: { field: "job_id", q: "fk-options" }
    expect(parse_body["options"].map { |row| row["value"] }).not_to include(by_branch.id)
  end

  it "searches jobs and epics by slug" do
    user = Factories.user
    repo = Factories.repository(user:)
    job = Factories.job_record(user:, repository: repo, issue_number: 10, issue_title: "Unrelated title")
    epic = Factories.epic(user:, repository: repo, title: "Unrelated epic")
    sign_in_as(user)

    get "/api/v1/app/filters/fk_options", params: { field: "job_id", q: job.slug }
    expect(parse_body["options"].map { |row| row["value"] }).to include(job.id)

    get "/api/v1/app/filters/fk_options", params: { field: "job_id", q: job.id.to_s }
    expect(parse_body["options"].map { |row| row["value"] }).to include(job.id)

    get "/api/v1/app/filters/fk_options", params: { field: "epic_id", q: "EPIC-#{epic.number}" }
    expect(parse_body["options"].map { |row| row["value"] }).to include(epic.id)

    get "/api/v1/app/filters/fk_options", params: { field: "epic_id", q: epic.number.to_s }
    expect(parse_body["options"].map { |row| row["value"] }).to include(epic.id)
  end

  it "caps search responses at 50 results" do
    user = Factories.user
    repo = Factories.repository(user:)
    60.times do |i|
      Factories.job_record(user:, repository: repo, issue_number: i + 1, issue_title: "Bulk searchable #{i}")
    end
    sign_in_as(user)

    get "/api/v1/app/filters/fk_options", params: { field: "job_id", q: "Bulk searchable" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["options"].size).to eq(50)
  end

  it "searches repositories, epics, tags, and hostnames through their label columns" do
    user = Factories.user(admin: true)
    repo = Factories.repository(user:, owner: "acme", name: "widgets")
    epic = Factories.epic(user:, repository: repo, title: "Typeahead migration")
    tag = Factories.tag(user:, name: "backend")
    SpawnedProcess.create!(
      kind: "agent",
      command: "claude --print",
      hostname: "syrus-worker-alpha",
      started_at: 1.minute.ago
    )
    sign_in_as(user)

    get "/api/v1/app/filters/fk_options", params: { field: "repository_id", q: "widg" }
    expect(parse_body["options"]).to eq([{ "value" => repo.id, "label" => "acme/widgets" }])

    get "/api/v1/app/filters/fk_options", params: { field: "repository_id", q: "acme" }
    expect(parse_body["options"]).to eq([])

    get "/api/v1/app/filters/fk_options", params: { field: "epic_id", q: "migration" }
    expect(parse_body["options"]).to eq([{ "value" => epic.id, "label" => "#{epic.slug} Typeahead migration" }])

    get "/api/v1/app/filters/fk_options", params: { field: "tags", q: "back" }
    expect(parse_body["options"]).to eq([{ "value" => tag.id, "label" => "backend" }])

    get "/api/v1/app/filters/fk_options", params: { field: "hostname", q: "alpha" }
    expect(parse_body["options"]).to eq([{ "value" => "syrus-worker-alpha", "label" => "syrus-worker-alpha" }])
  end

  it "scopes repository_id/epic_id typeahead to the current user's own repositories/epics for non-admins" do
    # The first User created in the process is auto-promoted to admin
    # (User#promote_first_user_to_admin) -- create other_user first so
    # `user` below is guaranteed non-admin regardless of reference order.
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "other", name: "widgets")
    Factories.epic(user: other_user, repository: other_repo, title: "Typeahead migration elsewhere")
    user = Factories.user
    repo = Factories.repository(user:, owner: "acme", name: "widgets")
    epic = Factories.epic(user:, repository: repo, title: "Typeahead migration")
    sign_in_as(user)

    get "/api/v1/app/filters/fk_options", params: { field: "repository_id", q: "widg" }
    expect(parse_body["options"].map { |row| row["value"] }).to eq([ repo.id ])

    get "/api/v1/app/filters/fk_options", params: { field: "epic_id", q: "migration" }
    expect(parse_body["options"].map { |row| row["value"] }).to eq([ epic.id ])
  end

  it "includes repositories, epics, and jobs visible through repository membership" do
    owner = Factories.user
    repo = Factories.repository(user: owner, owner: "shared", name: "widgets")
    epic = Factories.epic(user: owner, repository: repo, title: "Shared migration")
    job = Factories.job_record(user: owner, repository: repo, issue_number: 42, issue_title: "Shared repair", branch_name: "shared-repair")
    member = Factories.user
    repo.repository_memberships.create!(user: member, role: "read")
    sign_in_as(member)

    {
      "repository_id" => repo.id,
      "epic_id" => epic.id,
      "job_id" => job.id,
      "parent_job_id" => job.id
    }.each do |field, expected_id|
      get "/api/v1/app/filters/fk_options", params: { field: field, ids: [ expected_id ] }
      expect(parse_body["options"].map { |row| row["value"] }).to eq([ expected_id ])
    end
  end

  it "only returns worker hostnames to admins" do
    SpawnedProcess.create!(kind: "agent", command: "codex", hostname: "worker-private", started_at: 1.minute.ago)
    Factories.user
    member = Factories.user
    sign_in_as(member)

    get "/api/v1/app/filters/fk_options", params: { field: "hostname", q: "private" }
    expect(parse_body["options"]).to eq([])

    admin = Factories.user(admin: true)
    sign_in_as(admin)
    get "/api/v1/app/filters/fk_options", params: { field: "hostname", q: "private" }
    expect(parse_body["options"]).to eq([{ "value" => "worker-private", "label" => "worker-private" }])
  end

  it "widens repository_id/epic_id typeahead to every repository/epic in the instance for admins" do
    admin = Factories.user(admin: true)
    owned_repo = Factories.repository(user: admin, owner: "acme", name: "admin-scope-widgets")
    owned_epic = Factories.epic(user: admin, repository: owned_repo, title: "Admin scope migration")
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "other", name: "admin-scope-widgets")
    other_epic = Factories.epic(user: other_user, repository: other_repo, title: "Admin scope migration elsewhere")
    sign_in_as(admin)

    get "/api/v1/app/filters/fk_options", params: { field: "repository_id", q: "admin-scope" }
    expect(parse_body["options"].map { |row| row["value"] }).to contain_exactly(owned_repo.id, other_repo.id)

    get "/api/v1/app/filters/fk_options", params: { field: "epic_id", q: "Admin scope" }
    expect(parse_body["options"].map { |row| row["value"] }).to contain_exactly(owned_epic.id, other_epic.id)
  end

  it "scopes user_id typeahead to the current user for non-admins" do
    other_user = Factories.user(email_address: "other@example.com")
    user = Factories.user(email_address: "operator@example.com")
    sign_in_as(user)

    get "/api/v1/app/filters/fk_options", params: { field: "user_id", q: "example" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["options"]).to contain_exactly(
      { "value" => user.id, "label" => user.display_name }
    )
    expect(parse_body["options"].map { |row| row["value"] }).not_to include(other_user.id)
  end

  it "widens user_id typeahead to every user in the instance for admins" do
    admin = Factories.user(admin: true, email_address: "admin@example.com")
    other_user = Factories.user(email_address: "other@example.com")
    sign_in_as(admin)

    get "/api/v1/app/filters/fk_options", params: { field: "user_id", q: "example" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["options"].map { |row| row["value"] }).to include(admin.id, other_user.id)
  end

  it "returns a structured error for unknown fields" do
    sign_in_as(Factories.user)

    get "/api/v1/app/filters/fk_options", params: { field: "made_up_id" }

    expect(response).to have_http_status(:bad_request)
    expect(parse_body.dig("error", "code")).to eq("unknown_field")
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.filters.unknown_field"))
  end

  it "records filter usage through the explicit usage endpoint" do
    user = Factories.user
    repo = Factories.repository(user:, owner: "acme", name: "widgets")
    sign_in_as(user)
    state_tree = {
      "and" => [
        { "field" => "state", "op" => "is", "value" => "running" }
      ]
    }
    repository_tree = {
      "and" => [
        { "field" => "repository_id", "op" => "is", "value" => repo.id.to_s }
      ]
    }

    2.times do
      post "/api/v1/app/filters/usage", params: { surface: "dashboard", subject: "job", filter: state_tree }
      expect(response).to have_http_status(:ok)
      expect(parse_body).to eq("v" => 1, "recorded" => true)
    end
    post "/api/v1/app/filters/usage", params: { surface: "dashboard", subject: "job", filter: repository_tree }

    expect(response).to have_http_status(:ok)
    expect(FilterUsage.find_by!(user:, surface: "dashboard", subject: "job", label: "State is Running").use_count).to eq(2)
    expect(FilterUsage.find_by!(user:, surface: "dashboard", subject: "job", label: "Repository is acme/widgets").use_count).to eq(1)
  end

  it "does not record incomplete value filters" do
    user = Factories.user
    sign_in_as(user)

    post "/api/v1/app/filters/usage",
         params: {
           surface: "dashboard",
           subject: "job",
           filter: {
             "and" => [
               { "field" => "repository_id", "op" => "is", "value" => "" },
               { "field" => "state", "op" => "is_none_of", "value" => [] },
               { "field" => "has_parent_job", "op" => "is_true", "value" => nil }
             ]
           }
         }

    expect(response).to have_http_status(:ok)
    expect(FilterUsage.pluck(:label)).to eq([ "Has parent is true" ])
  end

  it "does not fail the usage endpoint when recording hits a lock timeout" do
    user = Factories.user
    sign_in_as(user)
    allow(FilterUsage.connection).to receive(:exec_insert).and_wrap_original do |insert, sql, *args, **kwargs|
      raise ActiveRecord::LockWaitTimeout if sql.to_s.include?("filter_usages")

      insert.call(sql, *args, **kwargs)
    end

    post "/api/v1/app/filters/usage",
         params: {
           surface: "dashboard",
           subject: "job",
           filter: { "and" => [{ "field" => "state", "op" => "is", "value" => "running" }] }
         }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to eq("v" => 1, "recorded" => false)
  end

  it "suggests complete filters from FK value matches" do
    # The first User created in the process is auto-promoted to admin
    # (User#promote_first_user_to_admin, which then sees every repository
    # via Filters::FkOptionsResolver) -- create other_repo's owner first so
    # `user` below is guaranteed a non-admin, still-scoped-to-its-own-repos
    # signed-in user regardless of reference order.
    other_repo = Factories.repository(user: Factories.user, owner: "tkadauke", name: "syrus-private")
    user = Factories.user
    repo = Factories.repository(user:, owner: "tkadauke", name: "syrus")
    sign_in_as(user)

    get "/api/v1/app/filters/suggestions", params: { surface: "dashboard", subject: "job", q: "sy" }

    expect(response).to have_http_status(:ok)
    suggestions = parse_body.fetch("suggestions")
    expect(suggestions).to include(
      include(
        "label" => "Repository is tkadauke/syrus",
        "filter" => { "field" => "repository_id", "op" => "is", "value" => repo.id },
        "source" => "value"
      )
    )
    expect(suggestions.map { |suggestion| suggestion.dig("filter", "value") }).not_to include(other_repo.id)
  end

  it "suggests repository filters for chat messages" do
    other_repo = Factories.repository(user: Factories.user, owner: "tkadauke", name: "syrus-private")
    user = Factories.user
    repo = Factories.repository(user:, owner: "tkadauke", name: "syrus")
    sign_in_as(user)

    get "/api/v1/app/filters/suggestions", params: { surface: "dashboard", subject: "chat_message", q: "syrus" }

    expect(response).to have_http_status(:ok)
    suggestions = parse_body.fetch("suggestions")
    expect(suggestions).to include(
      include(
        "label" => "Repository is tkadauke/syrus",
        "filter" => { "field" => "repository_id", "op" => "is", "value" => repo.id },
        "source" => "value"
      )
    )
    expect(suggestions.map { |suggestion| suggestion.dig("filter", "value") }).not_to include(other_repo.id)
  end

  it "ranks learned matching filters ahead of generated value suggestions" do
    user = Factories.user
    sign_in_as(user)
    filter = { "field" => "state", "op" => "is", "value" => "running" }
    FilterUsage.create!(
      user: user,
      surface: "dashboard",
      subject: "job",
      fingerprint: "state-running",
      label: "State is Running",
      filter_node: filter,
      use_count: 3,
      last_used_at: Time.current
    )

    get "/api/v1/app/filters/suggestions", params: { surface: "dashboard", subject: "job", q: "run" }

    expect(response).to have_http_status(:ok)
    suggestions = parse_body.fetch("suggestions")
    expect(suggestions.first).to include(
      "label" => "State is Running",
      "filter" => filter,
      "source" => "frequent"
    )
    expect(suggestions.count { |suggestion| suggestion.fetch("label") == "State is Running" }).to eq(1)
  end

  it "does not suggest filters that are already active" do
    user = Factories.user
    repo = Factories.repository(user:, owner: "tkadauke", name: "syrus")
    sign_in_as(user)
    active_tree = {
      "and" => [
        { "field" => "repository_id", "op" => "is", "value" => repo.id }
      ]
    }

    get "/api/v1/app/filters/suggestions",
        params: {
          surface: "dashboard",
          subject: "job",
          q: "sy",
          active_q: Filters::QueryParam.encode(active_tree)
        }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("suggestions").map { |suggestion| suggestion.fetch("label") }).not_to include("Repository is tkadauke/syrus")
  end
end
