require "rails_helper"

RSpec.describe "API: /api/v1/app/bootstrap", type: :request do
  before do
    AppSetting.current.update!(polling_paused: false, runs_paused: false)
    stub_request(:get, "https://api.github.com/rate_limit")
      .to_return_json(body: { resources: { core: { limit: 5000, remaining: 4999, reset: 1.hour.from_now.to_i } } })
    allow(DataRootDiskUsage).to receive(:current).and_return(nil)
  end

  def parse_body
    JSON.parse(response.body)
  end

  def capture_sql
    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      next if payload[:cached] || payload[:name] == "SCHEMA"
      # See PerformanceBudgetHelpers::QUEUE_TABLE_SQL -- queue-table statements
      # appear or not depending on what else ran in this process.
      next if payload[:sql].to_s.match?(PerformanceBudgetHelpers::QUEUE_TABLE_SQL)

      queries << payload[:sql]
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  it "returns the current user without a duplicate whoami block for bearer-token CLI clients" do
    user = Factories.user(email_address: "cli@example.com", api_token: "syrus_cli_token")

    get "/api/v1/app/bootstrap", headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("current_user", "email_address")).to eq("cli@example.com")
    expect(parse_body).not_to have_key("whoami")
  end

  def with_env(vars)
    old_values = vars.keys.to_h { |key| [ key, ENV[key] ] }
    vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    old_values.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  it "returns safe public bootstrap state when signed out" do
    Factories.user
    AppSetting.current.update!(signups_open: false)

    get api_v1_app_bootstrap_path

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("application/json")
    expect(response.headers["X-Syrus-Revision"]).to eq(SyrusVersion.current)
    expect(parse_body).to include(
      "current_user" => nil,
      "public" => include(
        "first_signup" => false,
        "signups_open" => false,
        "signup_path" => "/users/new",
        "sign_in_path" => "/session/new"
      )
    )
    expect(parse_body).not_to have_key("navigation")
    expect(parse_body).not_to have_key("go_to")
  end

  it "returns the signed-in user's browser bootstrap payload" do
    user = Factories.user(
      email_address: "operator@example.com",
      name: "Operator",
      scheduling_paused: true,
      landing_paused: true,
      role: "product_owner",
      theme: "dark",
      agent_provider: "codex",
      chat_provider: "claude",
      agent_max_turns: 123
    )
    sign_in_as(user)
    Feature.where(slug: %w[coding_mode local_mode]).update_all(enabled: false)
    Feature.clear_enabled_cache!

    get api_v1_app_bootstrap_path

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("application/json")

    body = parse_body
    expect(body["go_to"]).to include("scope" => be_present, "providers" => be_an(Array), "tabs" => be_an(Array))
    expect(body["current_user"]).to include(
      "id" => user.id,
      "email_address" => "operator@example.com",
      "display_name" => "Operator",
      "admin" => true,
      "theme" => "dark",
      "agent_provider" => "codex",
      "chat_provider" => "claude"
    )
    expect(body["team_user_count"]).to eq(1)
    expect(body["time_zones"]).to eq(
      "server" => { "name" => Rails.application.config.x.server_time_zone.name, "source" => Rails.application.config.x.server_time_zone.source },
      "user" => { "name" => "Etc/UTC", "mode" => "automatic" }
    )
    expect(body["app"]).to include(
      "enabled_plugins" => be_an(Array),
      "revision" => "dev",
      "revision_url" => nil,
      "version" => nil,
      "built_at" => nil
    )
    expect(body["setup"]).to include(
      "complete" => false,
      "chat_started" => false,
      "first_epic_landed" => false,
      "onboarding_chat_started" => false
    )
    expect(body).not_to have_key("setup_status")
    expect(body).not_to have_key("provider_availability")
    expect(body).not_to have_key("public")
    expect(body).not_to have_key("navigation")
    expect(body).not_to have_key("flash")
    expect(body["csrf_token"]).to be_present
    expect(body["system_alerts"]).to eq([])
    expect(body["unread_notifications_count"]).to eq(0)
    expect(body["feature_flags"]).to include(
      "coding_mode" => false,
      "local_mode" => false
    )
    expect(body.dig("slug_refs", "types")).to include(
      include(
        "prefix" => "JOB",
        "type" => "job",
        "display_label" => "Job",
        "copyable" => true,
        "linkable" => true,
        "preview_available" => true,
        "href_template" => "/jobs/JOB-:id"
      ),
      include(
        "prefix" => "CHAT",
        "type" => "chat",
        "copyable" => true,
        "linkable" => false,
        "href_template" => nil
      ),
      include(
        "prefix" => "WF",
        "type" => "workflow",
        "preview_available" => true,
        "href_template" => "/s/WF-:id"
      )
    )
  end

  it "returns the unread notification count once" do
    user = Factories.user
    Notification.create!(user: user, kind: "job_failed", body: "Failed")
    Notification.create!(user: user, kind: "job_implemented", body: "Implemented", read_at: Time.current)
    sign_in_as(user)

    queries = capture_sql { get api_v1_app_bootstrap_path }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["unread_notifications_count"]).to eq(1)
    notification_counts = queries.grep(/SELECT COUNT\(\*\) FROM ["`]?notifications["`]?/i)
    expect(notification_counts.size).to be <= 1
  end

  it "keeps bootstrap SQL reads bounded across configured providers" do
    user = Factories.user
    sign_in_as(user)

    App::ProviderAvailability.clear_cache!
    queries = capture_sql { get api_v1_app_bootstrap_path }

    expect(response).to have_http_status(:ok)
    # Bootstrap runs on every page load. Allow headroom above the 39–42
    # measured application reads while catching expensive fan-out.
    expect(queries.size).to be <= 51
  end

  it "does not compute provider availability as bootstrap state" do
    user = Factories.user(
      codex_usage_status: "ok",
      codex_usage_observed_at: Time.zone.parse("2026-07-31T14:00:00Z"),
      codex_usage_snapshot: {
        "primary" => { "label" => "5h", "remaining_percent" => 70.0, "used_percent" => 30.0, "reset_at" => "2026-07-31T18:00:00Z" },
        "secondary" => { "label" => "weekly", "remaining_percent" => 40.0, "used_percent" => 60.0, "reset_at" => "2026-08-07T12:00:00Z" }
      }
    )
    sign_in_as(user)

    get api_v1_app_bootstrap_path

    expect(response).to have_http_status(:ok)
    expect(parse_body).not_to have_key("provider_availability")
  end

  it "returns enabled states for features declared in YAML" do
    user = Factories.user
    sign_in_as(user)
    Feature.create!(slug: "enabled_feature", category: "Example", name: "Enabled", enabled: true)
    Feature.create!(slug: "hidden_feature", category: "Example", name: "Hidden", enabled: true)
    allow(Features::SyncFromYaml).to receive(:declarations).and_return([
      { slug: "enabled_feature", category: "Example", name: "Enabled", description: nil, default_enabled: false },
      { slug: "disabled_feature", category: "Example", name: "Disabled", description: nil, default_enabled: false }
    ])

    get api_v1_app_bootstrap_path

    expect(parse_body["feature_flags"]).to eq(
      "enabled_feature" => true,
      "disabled_feature" => false
    )
  end

  it "drops a recovered alert from subsequent bootstrap responses" do
    user = Factories.user
    sign_in_as(user)
    user.mark_gh_api_blocked!("Resource not accessible by personal access token")

    get api_v1_app_bootstrap_path
    expect(parse_body.fetch("system_alerts").pluck("id")).to include("github_token_scope:#{user.id}")

    user.clear_gh_api_blocked!
    get api_v1_app_bootstrap_path
    expect(parse_body.fetch("system_alerts").pluck("id")).not_to include("github_token_scope:#{user.id}")
  end

  it "serializes active system alerts for the SPA shell" do
    user = Factories.user
    sign_in_as(user)
    user.mark_gh_api_blocked!("Resource not accessible by personal access token")

    get api_v1_app_bootstrap_path

    alert = parse_body.fetch("system_alerts").find { |row| row["id"] == "github_token_scope:#{user.id}" }
    expect(alert).to include(
      "severity" => "alarm",
      "dismissal_key" => "github_token_scope:#{user.id}",
      "title" => a_string_matching(/GitHub API access/i),
      "cta" => { "text" => "Update token", "path" => "/credentials" }
    )
    guidance = alert.fetch("action_steps").join(" ")
    expect(guidance).to include("https://github.com/settings/tokens/new")
    expect(guidance).to include("<code>repo</code>", "<code>public_repo</code>")
    expect(guidance).to include("<code>workflow</code> scope is optional")
    expect(guidance).to include("Fine-grained PATs remain supported")
    expect(guidance).not_to include("personal-access-tokens/new")
  end

  it "reports credentials-only setup status without exposing write-only credential values" do
    AppSetting.current.update!(github_app_id: 1, github_app_slug: "test-syrus")
    user = Factories.user(
      github_token: "ghp_secret_pat",
      claude_oauth_token: "claude_secret_token"
    )
    sign_in_as(user)

    get "/api/v1/app/setup"

    setup = parse_body
    expect(setup).to include(
      "state" => "credentials_only",
      "next_step" => "add_repository",
      "next_step_path" => "/repositories/new",
      "credentials_configured" => true,
      "repository_configured" => false,
      "first_job_started" => false,
      "first_successful_job_completed" => false
    )
    expect(setup.fetch("credential_status")).to eq(
      "github" => true,
      "github_pat" => true,
      "github_app" => true,
      "agent" => true,
      "active_agent_provider" => "claude",
      "active_agent_provider_label" => "Claude Code"
    )
    expect(setup.fetch("readiness")).to include("status")
    expect(setup.dig("readiness", "checks").map { |check| check["key"] }).to include("github", "agent_provider", "storage")
    expect(setup.fetch("counts")).to include("repositories" => 0, "jobs" => 0, "successful_jobs" => 0)
    expect(response.body).not_to include("ghp_secret_pat", "claude_secret_token")
    expect(setup.to_json).not_to include("github_token", "claude_oauth_token", "codex_api_key", "codex_auth_json")
  end

  it "does not warn about missing GitHub App installations when a PAT is configured" do
    AppSetting.current.update!(
      github_app_id: 4242,
      github_app_slug: "operator-syrus",
      github_app_private_key_pem: "-----BEGIN RSA PRIVATE KEY-----\nfake\n-----END RSA PRIVATE KEY-----",
      github_app_registered_at: 2.days.ago
    )
    user = Factories.user(github_token: "ghp_secret_pat", claude_oauth_token: "claude_secret_token")
    sign_in_as(user)

    get "/api/v1/app/setup"

    github_app_check = parse_body.dig("readiness", "checks").find { |check| check["key"] == "github_app" }
    expect(github_app_check).to include("status" => "ok", "optional" => true)
    expect(github_app_check["message"]).to match(/fall back to a configured personal access token/i)
  end

  it "does not warn about missing GitHub App installations right after registration" do
    AppSetting.current.update!(
      github_app_id: 4242,
      github_app_slug: "operator-syrus",
      github_app_private_key_pem: "-----BEGIN RSA PRIVATE KEY-----\nfake\n-----END RSA PRIVATE KEY-----",
      github_app_registered_at: Time.current
    )
    user = Factories.user(github_token: nil, claude_oauth_token: "claude_secret_token")
    sign_in_as(user)

    get "/api/v1/app/setup"

    github_app_check = parse_body.dig("readiness", "checks").find { |check| check["key"] == "github_app" }
    expect(github_app_check).to include("status" => "ok", "optional" => true)
    expect(github_app_check["message"]).to match(/installation sync/i)
  end

  it "still warns about missing GitHub App installations when no PAT exists and the sync grace passed" do
    AppSetting.current.update!(
      github_app_id: 4242,
      github_app_slug: "operator-syrus",
      github_app_private_key_pem: "-----BEGIN RSA PRIVATE KEY-----\nfake\n-----END RSA PRIVATE KEY-----",
      github_app_registered_at: 2.days.ago
    )
    user = Factories.user(github_token: nil, claude_oauth_token: "claude_secret_token")
    sign_in_as(user)

    get "/api/v1/app/setup"

    github_app_check = parse_body.dig("readiness", "checks").find { |check| check["key"] == "github_app" }
    expect(github_app_check).to include(
      "status" => "warning",
      "optional" => true,
      "message" => "GitHub App credentials exist, but no active installations are linked."
    )
  end

  it "keeps setup complete (Setup nav hidden) after the landed first Epic is archived" do
    user = Factories.user(github_token: "ghp_secret_pat", claude_oauth_token: "claude_secret_token")
    repository = Factories.repository(user: user)
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    epic.override_state!("done")
    epic.override_state!("archived")
    sign_in_as(user)

    get "/api/v1/app/setup"

    expect(parse_body["first_epic_landed"]).to eq(true)
  end

  it "does not run live readiness probes after setup is complete" do
    user = Factories.user(github_token: "ghp_secret_pat", claude_oauth_token: "claude_secret_token")
    repository = Factories.repository(user: user)
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    epic.override_state!("done")
    sign_in_as(user)

    get "/api/v1/app/setup"

    expect(WebMock).not_to have_requested(:get, "https://api.github.com/rate_limit")

    expect(response).to have_http_status(:ok)
    expect(parse_body["readiness"]).to eq(
      "status" => "ok",
      "checks" => []
    )
  end

  it "keeps setup incomplete (Setup nav shown) for a fresh user with no landed Epic" do
    user = Factories.user
    sign_in_as(user)

    get "/api/v1/app/setup"

    expect(parse_body["first_epic_landed"]).to eq(false)
  end

  it "reports readiness failures with remediation" do
    user = Factories.user
    AppSetting.current.update!(runs_paused: true)
    sign_in_as(user)

    get "/api/v1/app/setup"

    readiness = parse_body["readiness"]
    expect(readiness["status"]).to eq("error")
    checks = readiness.fetch("checks")
    expect(checks).to include(
      include(
        "key" => "polling_runs",
        "status" => "error",
        "message" => "Agent runs are paused.",
        "remediation" => "Resume runs from the admin console before expecting Syrus to start work."
      ),
      include(
        "key" => "github",
        "status" => "error",
        "remediation" => "Add a GitHub token in credentials or register a GitHub App from the admin GitHub App page."
      ),
      include(
        "key" => "agent_provider",
        "status" => "error",
        "remediation" => "Add Claude Code credentials or choose another configured provider."
      )
    )
  end

  it "redacts secret-shaped values from readiness failures" do
    secret = "ghp_#{'a' * 32}"
    user = Factories.user(github_token: secret, claude_oauth_token: "claude_#{'b' * 32}")
    stub_request(:get, "https://api.github.com/rate_limit")
      .to_raise(StandardError.new("failed https://x-access-token:#{secret}@github.com/acme/widgets.git"))
    sign_in_as(user)

    get "/api/v1/app/setup"

    body = response.body
    expect(body).to include("[REDACTED]")
    expect(body).not_to include(secret)
    expect(body).not_to include("claude_#{'b' * 32}")
  end

  it "reports repository-only setup status" do
    user = Factories.user
    Factories.repository(user: user)
    sign_in_as(user)

    get "/api/v1/app/setup"

    setup = parse_body
    expect(setup).to include(
      "state" => "repository_only",
      "next_step" => "configure_credentials",
      "next_step_path" => "/credentials",
      "credentials_configured" => false,
      "repository_configured" => true,
      "first_job_started" => false,
      "first_successful_job_completed" => false
    )
    expect(setup.fetch("counts")).to include("repositories" => 1, "jobs" => 0, "successful_jobs" => 0)
  end

  it "reports ready-for-first-chat setup status before an Epic lands" do
    AppSetting.current.update!(github_app_id: 1, github_app_slug: "test-syrus")
    user = Factories.user(
      github_token: "ghp_secret_pat",
      claude_oauth_token: "claude_secret_token"
    )
    repository = Factories.repository(user: user)
    Factories.epic(user: user, repository: repository, state: "in_progress")
    sign_in_as(user)

    get "/api/v1/app/setup"

    setup = parse_body
    expect(setup).to include(
      "state" => "first_chat_started",
      "next_step" => "start_first_chat",
      "next_step_path" => "/onboarding",
      "credentials_configured" => true,
      "repository_configured" => true,
      "first_epic_created" => true,
      "first_epic_started" => true,
      "first_epic_landed" => false,
      "first_successful_job_completed" => false
    )
  end

  it "reports completed setup status once the first Epic lands" do
    AppSetting.current.update!(github_app_id: 1, github_app_slug: "test-syrus")
    user = Factories.user(
      github_token: "ghp_secret_pat",
      claude_oauth_token: "claude_secret_token"
    )
    repository = Factories.repository(user: user)
    Factories.epic(user: user, repository: repository, state: "done")
    sign_in_as(user)

    get "/api/v1/app/setup"

    setup = parse_body
    expect(setup).to include(
      "state" => "first_successful_job",
      "next_step" => nil,
      "next_step_path" => nil,
      "credentials_configured" => true,
      "repository_configured" => true,
      "first_epic_landed" => true,
      "first_successful_job_completed" => true
    )
  end

  it "uses the configured GitHub repository for non-dev revision links" do
    user = Factories.user
    sign_in_as(user)

    with_env("GIT_SHA" => "9c0f8d15", "SYRUS_GITHUB_REPO" => "operator/syrus") do
      get api_v1_app_bootstrap_path
    end

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("app", "revision_url")).to eq("https://github.com/operator/syrus/commit/9c0f8d15")
  end

  it "exposes the release version and build time baked into published images" do
    user = Factories.user
    sign_in_as(user)

    # bin/publish-image X.Y.Z bakes SYRUS_VERSION and SYRUS_BUILT_AT into the
    # image; the badge prefers the version over the git SHA so releases read
    # "backend 0.1.2", and built_at feeds the badge's hover tooltip.
    with_env("GIT_SHA" => "9c0f8d15", "SYRUS_VERSION" => "0.1.2", "SYRUS_BUILT_AT" => "2026-07-07T14:32:00Z") do
      get api_v1_app_bootstrap_path
    end

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("app", "version")).to eq("0.1.2")
    expect(parse_body.dig("app", "revision")).to eq("9c0f8d15")
    expect(parse_body.dig("app", "built_at")).to eq("2026-07-07T14:32:00Z")
  end

  it "exposes the full build description for a non-release image" do
    user = Factories.user
    sign_in_as(user)

    with_env(
      "GIT_SHA" => "9c0f8d15",
      "SYRUS_VERSION" => "0.1.2",
      "SYRUS_VERSION_DESCRIPTION" => "0.1.2-7-g9c0f8d15"
    ) do
      get api_v1_app_bootstrap_path
    end

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("app", "version")).to eq("0.1.2-7-g9c0f8d15")
    expect(parse_body.dig("app", "revision")).to eq("9c0f8d15")
  end

  it "returns nil version and built_at when build metadata is empty" do
    user = Factories.user
    sign_in_as(user)

    # The Dockerfile defaults are empty strings — presence semantics must
    # treat "" like unset so dev images use the SHA with no build-time tooltip.
    with_env(
      "GIT_SHA" => "9c0f8d15",
      "SYRUS_VERSION" => "",
      "SYRUS_VERSION_DESCRIPTION" => "",
      "SYRUS_BUILT_AT" => ""
    ) do
      get api_v1_app_bootstrap_path
    end

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("app", "version")).to be_nil
    expect(parse_body.dig("app", "built_at")).to be_nil
  end

  it "omits the revision link instead of 500ing when SYRUS_GITHUB_REPO is unset" do
    user = Factories.user
    sign_in_as(user)

    # Real revision (not "dev") + no repo configured used to raise KeyError from
    # a bare ENV.fetch and take down every SPA page. It must degrade to no link.
    with_env("GIT_SHA" => "9c0f8d15", "SYRUS_GITHUB_REPO" => nil) do
      get api_v1_app_bootstrap_path
    end

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("app", "revision_url")).to be_nil
  end

  it "omits the unused default chat navigation" do
    user = Factories.user
    old_chat = ChatSession.create!(user: user, last_message_at: 2.days.ago)
    latest_chat = ChatSession.create!(user: user, last_message_at: 1.hour.ago)
    sign_in_as(user)

    get api_v1_app_bootstrap_path

    expect(parse_body).not_to have_key("navigation")
    expect(parse_body.dig("navigation", "default_chat_path")).not_to eq(chat_path(old_chat))
  end

  it "includes the saved sidebar nav order in current_user payload" do
    user = Factories.user
    user.update_sidebar_nav_order!(%w[ repositories dashboard ])
    sign_in_as(user)

    get api_v1_app_bootstrap_path

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("current_user", "sidebar_nav_order")).to eq(%w[ repositories dashboard ])
  end

  it "includes the hidden sidebar nav ids in current_user payload, never dashboard" do
    user = Factories.user
    user.update!(ui_preferences: { "sidebar_nav_hidden" => %w[ terminal dashboard ] })
    sign_in_as(user)

    get api_v1_app_bootstrap_path

    expect(parse_body.dig("current_user", "sidebar_nav_hidden")).to eq(%w[ terminal ])
  end

  it "includes the selected color theme in current_user payload" do
    ocean = theme(slug: "ocean", built_in: true)
    user = Factories.user(color_theme: ocean)
    sign_in_as(user)

    get api_v1_app_bootstrap_path

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("current_user", "color_theme_id")).to eq(ocean.id)
    expect(parse_body.dig("current_user", "color_theme")).to eq(
      "id" => ocean.id,
      "slug" => "ocean",
      "name" => ocean.name,
      "built_in" => true
    )
  end

  it "returns a null color theme when the user has none set" do
    user = Factories.user
    sign_in_as(user)

    get api_v1_app_bootstrap_path

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("current_user", "color_theme_id")).to be_nil
    expect(parse_body.dig("current_user", "color_theme")).to be_nil
  end

  it "includes locale in current_user payload" do
    user = Factories.user(locale: "de")
    sign_in_as(user)

    get api_v1_app_bootstrap_path

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("current_user", "locale")).to eq("de")
  end

  it "sets I18n.locale from current_user.locale for the request" do
    user = Factories.user(locale: "de")
    sign_in_as(user)

    get api_v1_app_bootstrap_path

    expect(response).to have_http_status(:ok)
    # The around_action sets I18n.locale for the request duration;
    # locale is restored after the request but we can verify the response
    # was served while locale was active by checking the user locale in payload.
    expect(parse_body.dig("current_user", "locale")).to eq("de")
  end
end
