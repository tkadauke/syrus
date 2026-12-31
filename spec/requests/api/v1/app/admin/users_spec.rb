require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/users", type: :request do
  let!(:admin) { Factories.user }
  let(:non_admin) { Factories.user }

  def parse_body
    JSON.parse(response.body)
  end

  def blocked_provider_work(user:, provider:)
    repo = Factories.repository(user: user)
    job = Factories.job_with_run(user:, repository: repo, workflow_attrs: { agent_provider: provider })
    unit = attach_work_unit(job.initial_run.workflow, state: "blocked", blocked_reason: WorkUnits::Gates::ProviderAvailability::REASON)
    unit.update!(blocked_at: 7.hours.ago)
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/admin/users"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "403s with a JSON error for non-admin users" do
    sign_in_as(non_admin)

    get "/api/v1/app/admin/users"

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "returns filtered user rows without plaintext tokens" do
    sign_in_as(admin)
    low = Factories.user(email_address: "low@example.com",
                         github_token: "ghp_secret",
                         gh_rate_limit_remaining: 5,
                         gh_rate_limit_limit: 5_000)
    Factories.user(email_address: "ok@example.com",
                   gh_rate_limit_remaining: 4_500,
                   gh_rate_limit_limit: 5_000)

    get "/api/v1/app/admin/users", params: { gh_rate: "low" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["users"].map { |user| user["id"] }).to include(low.id)
    expect(body["users"].map { |user| user["email_address"] }).not_to include("ok@example.com")
    expect(body["filters"]).to eq("gh_rate" => "low")
    expect(body["filter"]).to eq(
      "and" => [
        { "field" => "gh_rate", "op" => "is", "value" => "low" }
      ]
    )
    expect(body.dig("controls", "filter_schema").map { |field| field["field"] }).to include(
      "email",
      "role",
      "scheduling_paused",
      "agent_provider",
      "chat_provider",
      "codex_auth_mode",
      "has_api_token",
      "has_claude_token",
      "has_codex_token",
      "has_muse_token",
      "github_api_blocked",
      "github_api_blocked_at",
      "github_api_blocked_reason",
      "created_at",
      "updated_at",
      "gh_rate"
    )
    rate_folder = body["smart_folders"].find { |folder| folder["name"] == "Rate limit low" }
    expect(rate_folder).to include(
      "subject_type" => "admin_user",
      "count" => 1,
      "count_capped" => false,
      "filter" => {
        "and" => [
          { "field" => "gh_rate", "op" => "is", "value" => "low" }
        ]
      },
      "path" => a_string_matching(%r{\A/admin/users\?smart_folder_id=})
    )
    expect(response.body).not_to include("ghp_secret")
  end

  it "reports active API tokens per row with api_tokens queries that do not grow with the page" do
    sign_in_as(admin)
    with_token = Factories.user
    with_token.generate_api_token!
    revoked_only = Factories.user
    revoked_only.generate_api_token!
    revoked_only.revoke_api_token!

    count_token_queries = lambda do
      statements = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        statements << payload[:sql] if payload[:sql].match?(/FROM [`"]api_tokens[`"]/)
      end
      get "/api/v1/app/admin/users"
      ActiveSupport::Notifications.unsubscribe(subscriber)
      statements.size
    end

    baseline = count_token_queries.call
    rows = parse_body["users"].index_by { |row| row["id"] }
    expect(rows.fetch(with_token.id)["has_api_token"]).to be(true)
    expect(rows.fetch(revoked_only.id)["has_api_token"]).to be(false)

    5.times { Factories.user.generate_api_token! }
    expect(count_token_queries.call).to eq(baseline)
  end

  it "omits detail-only provider availability from list rows" do
    sign_in_as(admin)
    healthy = Factories.user(email_address: "healthy@example.com", claude_oauth_token: "claude-ok")
    broken = Factories.user(email_address: "broken@example.com", claude_oauth_token: "claude-broken")
    ProviderAvailabilityEvidence.create!(
      user: healthy,
      provider: "claude",
      status: "available",
      source: "usage_probe",
      observed_at: 10.minutes.ago,
      details: { message: "ok" }
    )
    ProviderAvailabilityEvidence.create!(
      user: broken,
      provider: "claude",
      status: "auth_error",
      source: "usage_probe",
      observed_at: 10.minutes.ago,
      http_status: 401,
      details: { message: "expired" }
    )
    App::ProviderAvailability.clear_cache!

    get "/api/v1/app/admin/users", params: { q: Filters::QueryParam.encode("and" => [ { "field" => "email", "op" => "contains", "value" => "example.com" } ]) }

    expect(response).to have_http_status(:ok)
    rows = parse_body.fetch("users").index_by { |user| user.fetch("email_address") }
    expect(rows.fetch("healthy@example.com")).not_to have_key("provider_availability")
    expect(rows.fetch("broken@example.com")).not_to have_key("credential_attention")
  end

  it "batches provider availability evidence and blocked-work counts for the users page" do
    sign_in_as(admin)
    load_users = lambda do
      App::ProviderAvailability.clear_cache!
      metrics = capture_performance_budget do
        get "/api/v1/app/admin/users", params: { q: Filters::QueryParam.encode("and" => [ { "field" => "email", "op" => "contains", "value" => "batch-" } ]) }
      end
      expect(response).to have_http_status(:ok)
      metrics.fetch(:queries)
    end
    baseline = nil
    emails = Array.new(6) { |index| "batch-#{index}@example.com" }
    emails.each_with_index do |email, index|
      user = Factories.user(email_address: email, claude_oauth_token: "claude-#{index}")
      blocked_provider_work(user: user, provider: "claude")
      ProviderAvailabilityEvidence.create!(
        user: user,
        provider: "claude",
        status: index.even? ? "auth_error" : "available",
        source: "usage_probe",
        observed_at: 7.hours.ago,
        details: { message: "batch" }
      )
      baseline = load_users.call if index == 1
    end

    queries = load_users.call
    rows = parse_body.fetch("users")
    expect(rows.pluck("email_address")).to match_array(emails)
    expect(rows.select { |row| row["needs_attention"] }.pluck("email_address")).to match_array(emails.each_slice(2).map(&:first))
    {
      evidence: /FROM ["\x60]?provider_availability_evidences\b/i,
      recovery: /recovered_credential_generation.*FROM ["\x60]?provider_accounts\b/i,
      blocked_work: /FROM ["\x60]?work_units\b/i
    }.each do |name, pattern|
      expect(queries.grep(pattern).size).to be <= baseline.grep(pattern).size, "#{name} reads grew with the user list"
    end
  end

  it "raises attention for a stale provider auth error with blocked work" do
    sign_in_as(admin)
    user = Factories.user(email_address: "stale@example.com", claude_oauth_token: "claude-broken")
    blocked_provider_work(user: user, provider: "claude")
    ProviderAvailabilityEvidence.create!(
      user: user,
      provider: "claude",
      status: "auth_error",
      source: "usage_probe",
      observed_at: Admin::ProviderCredentialAttention::STALE_AUTH_ERROR_THRESHOLD.ago - 1.minute,
      http_status: 401,
      details: { message: "expired" }
    )
    App::ProviderAvailability.clear_cache!

    get "/api/v1/app/admin/users", params: { q: Filters::QueryParam.encode("and" => [ { "field" => "email", "op" => "contains", "value" => "stale@example.com" } ]) }

    row = parse_body.fetch("users").sole
    expect(row).to include(
      "needs_attention" => true
    )
    expect(row).not_to include("needs_attention_reason", "credential_attention")
  end

  it "does not raise attention for a fresh provider auth error" do
    sign_in_as(admin)
    user = Factories.user(email_address: "fresh@example.com", claude_oauth_token: "claude-broken")
    blocked_provider_work(user: user, provider: "claude")
    ProviderAvailabilityEvidence.create!(
      user: user,
      provider: "claude",
      status: "auth_error",
      source: "usage_probe",
      observed_at: 30.minutes.ago,
      http_status: 401,
      details: { message: "refreshing" }
    )
    App::ProviderAvailability.clear_cache!

    get "/api/v1/app/admin/users", params: { q: Filters::QueryParam.encode("and" => [ { "field" => "email", "op" => "contains", "value" => "fresh@example.com" } ]) }

    row = parse_body.fetch("users").sole
    expect(row).to include(
      "needs_attention" => false
    )
    expect(row).not_to include("needs_attention_reason", "credential_attention")
  end

  it "reports an unconfigured provider distinctly" do
    sign_in_as(admin)
    Factories.user(email_address: "missing-provider@example.com", claude_oauth_token: nil)

    get "/api/v1/app/admin/users", params: { q: Filters::QueryParam.encode("and" => [ { "field" => "email", "op" => "contains", "value" => "missing-provider@example.com" } ]) }

    row = parse_body.fetch("users").sole
    expect(row).not_to have_key("provider_availability")
  end

  it "filters and sorts by newly exposed admin user fields" do
    sign_in_as(admin)
    blocked = Factories.user(email_address: "blocked@example.com",
                             role: "product_owner",
                             scheduling_paused: true,
                             gh_api_blocked_at: 5.minutes.ago,
                             gh_api_blocked_reason: "rate limited")
    Factories.user(email_address: "plain@example.com", role: "developer")
    tree = {
      "and" => [
        { "field" => "role", "op" => "is", "value" => "product_owner" },
        { "field" => "scheduling_paused", "op" => "is", "value" => "true" },
        { "field" => "github_api_blocked", "op" => "is", "value" => "true" }
      ]
    }

    get "/api/v1/app/admin/users", params: { q: Filters::QueryParam.encode(tree), sort: "updated_at", direction: "desc" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["users"].map { |user| user["id"] }).to include(blocked.id)
    expect(body["users"].map { |user| user["github_api_blocked_reason"] }).to include("rate limited")
    expect(body["sort"]).to eq("column" => "updated_at", "direction" => "desc")
  end

  it "marks the Rate limit low SmartFolder's count as capped once the true count meets the configured cap" do
    stub_const("SmartFolder::COUNT_CAP", 1)
    sign_in_as(admin)
    Factories.user(email_address: "low1@example.com", gh_rate_limit_remaining: 5, gh_rate_limit_limit: 5_000)
    Factories.user(email_address: "low2@example.com", gh_rate_limit_remaining: 5, gh_rate_limit_limit: 5_000)

    get "/api/v1/app/admin/users", params: { gh_rate: "low" }

    body = parse_body
    rate_folder = body["smart_folders"].find { |folder| folder["name"] == "Rate limit low" }
    expect(rate_folder).to include("count" => 1, "count_capped" => true)
  end

  it "applies admin user smart folders" do
    sign_in_as(admin)
    SmartFolder.ensure_admin_user_builtins!
    missing_token = Factories.user(email_address: "missing@example.com", github_token: nil)
    Factories.user(email_address: "token@example.com", github_token: "ghp_secret")
    folder = SmartFolder.for_subject(:admin_user).find_by!(name: "Missing GitHub token")

    get "/api/v1/app/admin/users", params: { smart_folder_id: folder.id }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["active_smart_folder_id"]).to eq(folder.id)
    expect(body["users"].map { |user| user["id"] }).to include(missing_token.id)
    expect(body["users"].map { |user| user["email_address"] }).not_to include("token@example.com")
    active_folder = body["smart_folders"].find { |row| row["id"] == folder.id }
    expect(active_folder).to include("active" => true, "count" => be >= 1)
  end

  it "exposes a built-in folder as editable filter state and honors last-chip removal" do
    sign_in_as(admin)
    SmartFolder.ensure_admin_user_builtins!
    folder = SmartFolder.for_subject(:admin_user).find_by!(name: "Missing GitHub token")

    get "/api/v1/app/admin/users", params: { smart_folder_id: folder.id }
    expect(parse_body["filter"]).to eq(Filters::SmartFolderResolution.preset_tree(folder.builtin_key))

    added = { "and" => [
      { "field" => "smart_folder_preset", "op" => "is", "value" => folder.builtin_key },
      { "field" => "email", "op" => "contains", "value" => "example" }
    ] }
    edited = { "and" => [ { "field" => "email", "op" => "contains", "value" => "admin" } ] }
    contradictory = { "and" => [ { "field" => "has_github_token", "op" => "is", "value" => "true" } ] }

    [ added, edited, contradictory ].each do |tree|
      get "/api/v1/app/admin/users", params: { smart_folder_id: folder.id, q: Filters::QueryParam.encode(tree) }
      expect(parse_body["filter"]).to eq(tree)
    end

    get "/api/v1/app/admin/users", params: {
      smart_folder_id: folder.id,
      q: Filters::QueryParam.encode("and" => [])
    }
    expect(parse_body["filter"]).to eq("and" => [])
  end

  it "returns the active user-defined folder filter when no URL filter is present" do
    sign_in_as(admin)
    folder_tree = {
      "and" => [
        { "field" => "email", "op" => "contains", "value" => "folder" }
      ]
    }
    folder = admin.smart_folders.create!(
      name: "Folder users",
      kind: "user_defined",
      subject_type: "admin_user",
      filter: folder_tree,
      position: 0
    )
    folder_user = Factories.user(email_address: "folder@example.com")
    Factories.user(email_address: "other@example.com")

    get "/api/v1/app/admin/users", params: { smart_folder_id: folder.id }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["filter"]).to eq(folder_tree)
    expect(body["users"].map { |user| user["id"] }).to include(folder_user.id)
  end

  it "returns only the URL filter when a user-defined folder also has q" do
    sign_in_as(admin)
    folder_tree = {
      "and" => [
        { "field" => "email", "op" => "contains", "value" => "folder" }
      ]
    }
    url_tree = {
      "and" => [
        { "field" => "email", "op" => "contains", "value" => "url" }
      ]
    }
    folder = admin.smart_folders.create!(
      name: "Folder users",
      kind: "user_defined",
      subject_type: "admin_user",
      filter: folder_tree,
      position: 0
    )
    Factories.user(email_address: "folder@example.com")
    url_user = Factories.user(email_address: "url@example.com")

    get "/api/v1/app/admin/users", params: { smart_folder_id: folder.id, q: Filters::QueryParam.encode(url_tree) }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["filter"]).to eq(url_tree)
    expect(body["users"].map { |user| user["id"] }).to include(url_user.id)
  end

  it "returns user detail" do
    sign_in_as(admin)
    target = Factories.user(email_address: "target@example.com",
                            name: "Target User",
                            gh_rate_limit_remaining: 100,
                            gh_rate_limit_limit: 5_000,
                            gh_rate_limit_resource: "core")

    get "/api/v1/app/admin/users/#{target.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "id" => target.id,
      "display_name" => "Target User",
      "email_address" => "target@example.com",
      "role" => "developer",
      "scheduling_paused" => false
    )
    expect(parse_body["github_rate_limit"]).to include(
      "remaining" => 100,
      "limit" => 5_000,
      "resource" => "core"
    )
  end

  it "does not expose private chat or whiteboard records on user detail" do
    sign_in_as(admin)
    target = Factories.user(email_address: "target@example.com")
    chat = ChatSession.create!(user: target, title: "Private planning chat")
    chat.messages.create!(role: "user", content: { "text" => "Private transcript text" })
    Whiteboard::Board.create!(chat_session: chat,
      scene_json: { "elements" => [ { "id" => "private-whiteboard-box" } ], "appState" => {}, "files" => {} },
      version: 2
    )

    get "/api/v1/app/admin/users/#{target.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.keys).not_to include("chat_sessions", "chats", "whiteboards")
    expect(response.body).not_to include("Private planning chat")
    expect(response.body).not_to include("Private transcript text")
    expect(response.body).not_to include("private-whiteboard-box")
  end

  it "pauses and resumes scheduling for a user" do
    sign_in_as(admin)
    target = Factories.user(email_address: "target@example.com")

    expect {
      post "/api/v1/app/admin/users/#{target.id}/pause_scheduling"
    }.to change { target.reload.scheduling_paused }.from(false).to(true)
    expect(response).to have_http_status(:ok)
    expect(parse_body["scheduling_paused"]).to be true
    expect(AdminAction.where(action: "pause_user_scheduling").count).to eq(1)

    expect {
      post "/api/v1/app/admin/users/#{target.id}/unpause_scheduling"
    }.to change { target.reload.scheduling_paused }.from(true).to(false)
    expect(response).to have_http_status(:ok)
    expect(parse_body["scheduling_paused"]).to be false
    expect(AdminAction.where(action: "unpause_user_scheduling").count).to eq(1)
  end

  it "updates a user's role" do
    sign_in_as(admin)
    target = Factories.user(email_address: "target@example.com")

    expect {
      patch "/api/v1/app/admin/users/#{target.id}", params: { user: { role: "product_owner" } }
    }.to change { target.reload.role }.from("developer").to("product_owner")

    expect(response).to have_http_status(:ok)
    expect(parse_body["role"]).to eq("product_owner")
    expect(AdminAction.where(action: "update_user_role").count).to eq(1)
  end

  it "returns a validation error for an invalid role" do
    sign_in_as(admin)
    target = Factories.user(email_address: "target@example.com")

    expect {
      patch "/api/v1/app/admin/users/#{target.id}", params: { user: { role: "typo" } }
    }.not_to change { target.reload.role }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body).to match(
      "v" => 1,
      "error" => {
        "code" => "validation_failed",
        "message" => a_string_including(*User::ROLES)
      }
    )
    expect(AdminAction.where(action: "update_user_role").count).to eq(0)
  end
end
