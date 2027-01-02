require "rails_helper"

module CredentialsSpec
  class CascadingProvider
    include Syrus::Plugin::AgentProvider

    def self.provider_key = "cascading"
    def self.display_name = "Cascading"
  end

  class BetaBlockedProvider
    include Syrus::Plugin::AgentProvider

    def self.provider_key = "beta_blocked"
    def self.display_name = "Beta Blocked"
  end
end

RSpec.describe "API: /api/v1/app/credentials", type: :request do
  before do
    PluginRecord.find_or_create_by!(name: "muse_agent").update!(enabled: true, default_enabled: false, disableable: true)
  end

  let(:user) do
    Factories.user(
      claude_oauth_token: "sk-existing",
      codex_api_key: "sk-codex-existing",
      codex_auth_json: Factories.codex_auth_json(access_token: "codex-access-existing"),
      muse_api_key: "muse-existing",
      github_token: "ghp_existing"
    )
  end

  def parse_body
    JSON.parse(response.body)
  end

  def blocked_workflow(provider)
    job = Factories.job_record(user: user, state: "queued", agent_provider: provider)
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job, agent_provider: provider)
    workflow.work_unit.block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)
    workflow
  end

  def stub_successful_cli(executable)
    allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **options|
      runner = original.call(**options)
      if Array(options[:command]).first == executable
        allow(runner).to receive(:run).and_return(ProcessRunner::Result.new(
          exit_status: 0, timed_out: false, stopped: false, silent_timed_out: false,
          operator_killed: false, aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
        ))
      end
      runner
    end
  end

  def upload_file(name: "notes.txt", content_type: "text/plain", content: "notes")
    file = Tempfile.new([ "document", File.extname(name) ])
    file.binmode
    file.write(content)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, content_type, original_filename: name)
  end

  def create_personal_document(name:, **attrs)
    document = user.documents.build({ kind: "file", user: user }.merge(attrs))
    document.file.attach(upload_file(name: name, content: name))
    document.save!
    document
  end

  it "401s with a JSON error when signed out" do
    user
    get "/api/v1/app/credentials"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "shows credential status without echoing encrypted secret values" do
    sign_in_as(user)

    get "/api/v1/app/credentials"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("user", "email_address")).to eq(user.email_address)
    expect(body.dig("user", "chat_provider")).to be_nil
    expect(body.dig("user", "role")).to eq("developer")
    expect(body.dig("user", "recent_chats_group_size")).to eq(10)
    expect(body["credential_status"]).to include(
      "claude_oauth_token" => true,
      "codex_api_key" => true,
      "codex_auth_json" => true,
      "muse_api_key" => true,
      "github_token" => true
    )
    expect(body).not_to have_key("options")
    expect(body).not_to have_key("provider_routing_rules")

    get "/api/v1/app/credentials/options"
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("private")
    expect(response.headers["Cache-Control"]).not_to include("max-age=86400")
    etag = response.headers.fetch("ETag")
    body = parse_body
    providers = body.dig("options", "chat_providers")
    expect(providers).to include("claude", "codex", "muse")
    providers.each do |provider|
      expect(user).to be_chat_provider_configured(provider)
      expect(body.dig("options", "chat_provider_labels", provider)).to be_present
    end
    expect(body.dig("options", "agent_provider_labels")).to include(
      "claude" => "Claude Code",
      "codex" => "Codex",
      "muse" => "Muse Code"
    )
    expect(body.dig("options", "chat_provider_labels")).to include(
      "claude" => "Claude",
      "codex" => "Codex",
      "muse" => "Muse Code"
    )
    expect(body.dig("options", "roles")).to eq(User::ROLES)
    expect(body.dig("options", "recent_chats_group_size")).to eq("min" => 1, "max" => 50)
    expect(body["options"]).not_to have_key("agent_provider_failover_causes")
    expect(response.body).not_to include("sk-existing")
    expect(response.body).not_to include("sk-codex-existing")
    expect(response.body).not_to include("codex-access-existing")
    expect(response.body).not_to include("muse-existing")
    expect(response.body).not_to include("ghp_existing")

    get "/api/v1/app/credentials/options", headers: { "If-None-Match" => etag }
    expect(response).to have_http_status(:not_modified)
  end

  it "reports editable subscriptions even when none are enabled for routing" do
    sign_in_as(user)
    ProviderAccount.create!(user: user, provider_key: "claude", authentication_kind: "api_key",
      enabled: false, label: "Private subscription", position: 1,
      credential_payload: { "claude_auth_mode" => "api_key", "claude_api_key" => "fixture-key" })

    get "/api/v1/app/credentials/options"
    expect(parse_body.dig("options", "has_provider_accounts")).to be(true)
    expect(response.body).not_to include("Private subscription")
  end

  it "refreshes the options ETag when a provider account is renamed" do
    sign_in_as(user)
    account = ProviderAccount.create!(
      user: user, provider_key: "claude", authentication_kind: "api_key", label: "Claude - Subscription 2",
      credential_payload: { "claude_auth_mode" => "api_key", "claude_api_key" => "sk-rename" }, position: 1
    )
    get "/api/v1/app/credentials/options"
    etag = response.headers.fetch("ETag")

    travel 1.minute do
      account.update!(label: "Work Max")
    end

    get "/api/v1/app/credentials/options", headers: { "If-None-Match" => etag }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Work Max")
  end

  it "lists personal documents separately from credentials" do
    sign_in_as(user)
    document = create_personal_document(name: "user-notes.txt", source_url: "https://example.test/user-notes")

    get "/api/v1/app/credentials/documents"

    expect(response).to have_http_status(:ok)
    document.reload
    expect(parse_body.dig("documents", 0)).to include(
      "id" => document.id,
      "filename" => "user-notes.txt",
      "source_url" => "https://example.test/user-notes",
      "created_at" => document.created_at.iso8601,
      "updated_at" => document.updated_at.iso8601
    )
    expect(parse_body["pagination"]).to include("page" => 1, "per_page" => 25, "total" => 1, "total_pages" => 1)
    expect(parse_body.dig("documents", 0, "origin")).to eq("kind" => "personal", "chat" => nil)
  end

  it "filters and sorts the full personal document collection before paginating" do
    sign_in_as(user)
    26.times do |index|
      create_personal_document(name: "doc-#{index}.txt")
    end
    matching = create_personal_document(name: "needle.txt")
    q = Filters::QueryParam.encode(and: [ { field: "title", op: "contains", value: "needle" } ])

    get "/api/v1/app/credentials/documents", params: { q:, sort: "title", direction: "ascending", page: 2 }

    expect(response).to have_http_status(:ok)
    expect(parse_body["documents"].pluck("id")).to eq([ matching.id ])
    expect(parse_body["pagination"]).to include("page" => 1, "total" => 1, "total_pages" => 1, "first_item" => 1, "last_item" => 1)
  end

  it "paginates personal documents at the bounded default page size" do
    sign_in_as(user)
    26.times do |index|
      document = create_personal_document(name: "page-#{index}.txt")
      document.update_column(:created_at, Time.zone.parse("2026-01-01") + index.minutes)
    end

    get "/api/v1/app/credentials/documents", params: { page: 2 }

    expect(parse_body["documents"].length).to eq(1)
    expect(parse_body["pagination"]).to include("page" => 2, "per_page" => 25, "total" => 26, "total_pages" => 2, "first_item" => 26, "last_item" => 26)
  end

  it "clamps a now-invalid personal documents page after deletion" do
    sign_in_as(user)
    documents = 26.times.map do |index|
      create_personal_document(name: "delete-page-#{index}.txt")
    end

    delete "/api/v1/app/credentials/documents/#{documents.last.id}", params: { page: 2 }

    expect(response).to have_http_status(:ok)
    expect(parse_body["pagination"]).to include("page" => 1, "total" => 25, "total_pages" => 1, "first_item" => 1, "last_item" => 25)
  end

  it "explains chat image origins and only links chats owned by the current user" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, title: "Source chat")
    upload = user.documents.build(kind: "file", user: user, source_url: "chat-message-image://#{chat.id}/123/0")
    upload.file.attach(upload_file(name: "upload.png", content_type: "image/png"))
    upload.save!
    capture = user.documents.build(kind: "file", user: user, source_url: "chat-captured-image://#{chat.id}/capture")
    capture.file.attach(upload_file(name: "capture.png", content_type: "image/png"))
    capture.save!

    get "/api/v1/app/credentials/documents"

    origins = parse_body["documents"].to_h { |document| [ document["id"], document["origin"] ] }
    expect(origins.fetch(upload.id)).to eq("kind" => "chat_upload", "chat" => { "id" => chat.id, "label" => "CHAT-#{chat.id}", "path" => "/chats/#{chat.id}" })
    expect(origins.fetch(capture.id)).to eq("kind" => "chat_capture", "chat" => { "id" => chat.id, "label" => "CHAT-#{chat.id}", "path" => "/chats/#{chat.id}" })
  end

  it "updates write-only credentials while preserving blank secrets and false booleans" do
    sign_in_as(user)
    user.update!(scheduling_paused: true)
    allow(AgentProviders::Claude).to receive(:refresh_usage!).and_return(nil)
    workflow = blocked_workflow("claude")

    patch "/api/v1/app/credentials", params: {
      user: {
        claude_oauth_token: "sk-new",
        codex_api_key: "",
        codex_auth_json: "",
        muse_api_key: "",
        github_token: "",
        scheduling_paused: false,
        agent_max_turns: "500",
        recent_chats_group_size: "20",
        role: "product_owner"
      }
    }

    expect(response).to have_http_status(:ok)
    user.reload
    expect(user.claude_oauth_token).to eq("sk-new")
    expect(user.codex_api_key).to eq("sk-codex-existing")
    expect(user.codex_auth_json).to include("codex-access-existing")
    expect(user.muse_api_key).to eq("muse-existing")
    expect(user.github_token).to eq("ghp_existing")
    expect(user.scheduling_paused).to be false
    expect(user.agent_max_turns).to eq(500)
    expect(user.recent_chats_group_size).to eq(20)
    expect(user.role).to eq("product_owner")
    expect(parse_body["message"]).to eq(I18n.t("api.credentials.updated"))
    expect(parse_body).not_to have_key("options")
    expect(parse_body).not_to have_key("provider_routing_rules")
    expect(parse_body).not_to have_key("provider_availability")
    expect(AgentProviders::Claude).to have_received(:refresh_usage!).with(hash_including(user: user, force: true))
    expect(WorkflowPhaseAdmissionJob).to have_been_enqueued.with(workflow.id).at_least(:once)
  end

  it "saves Muse API keys without echoing the secret" do
    sign_in_as(user)
    allow(AgentProviders::Muse).to receive(:refresh_usage!).and_return(nil)
    workflow = blocked_workflow("muse")

    patch "/api/v1/app/credentials", params: {
      user: {
        muse_api_key: "muse-new-secret"
      }
    }

    expect(response).to have_http_status(:ok)
    expect(user.reload.muse_api_key).to eq("muse-new-secret")
    expect(parse_body.dig("credential_status", "muse_api_key")).to be true
    expect(response.body).not_to include("muse-new-secret")
    expect(AgentProviders::Muse).to have_received(:refresh_usage!).with(hash_including(user: user, force: true))
    expect(WorkflowPhaseAdmissionJob).to have_been_enqueued.with(workflow.id).at_least(:once)
  end

  it "refreshes each provider affected by a changed shared credential only once" do
    sign_in_as(user)
    stub_successful_cli("agy")
    allow(AgentProviders::Agy).to receive(:refresh_usage!).and_call_original
    workflow = blocked_workflow("agy")

    2.times do
      patch "/api/v1/app/credentials", params: { user: { gemini_api_key: "gemini-new-secret" } }
      expect(response).to have_http_status(:ok)
    end

    expect(AgentProviders::Agy).to have_received(:refresh_usage!).with(hash_including(user: user, force: true)).once
    expect(ProviderAvailabilityEvidence.where(user: user, provider: "agy", source: "usage_probe").count).to eq(1)
    expect(WorkflowPhaseAdmissionJob).to have_been_enqueued.with(workflow.id).at_least(:once)
  end

  it "refreshes Codex when its auth mode switches to an already-saved credential" do
    sign_in_as(user)
    allow(AgentProviders::Codex).to receive(:refresh_usage!).and_return(nil)
    workflow = blocked_workflow("codex")

    patch "/api/v1/app/credentials", params: { user: { codex_auth_mode: "chatgpt_login" } }

    expect(response).to have_http_status(:ok)
    expect(AgentProviders::Codex).to have_received(:refresh_usage!).with(hash_including(user: user, force: true))
    expect(WorkflowPhaseAdmissionJob).to have_been_enqueued.with(workflow.id).at_least(:once)
  end

  it "shows and updates per-provider availability pause thresholds" do
    sign_in_as(user)

    get "/api/v1/app/credentials"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("user", "provider_availability_pause_thresholds")).to include(
      "claude" => 10,
      "codex" => 10,
      "muse" => 10,
      "agy" => 10
    )

    patch "/api/v1/app/credentials", params: {
      user: {
        provider_availability_pause_thresholds: {
          claude: 0,
          codex: 15,
          muse: 20,
          agy: 25
        }
      }
    }

    expect(response).to have_http_status(:ok)
    expect(user.reload.provider_availability_pause_threshold_for("claude")).to eq(0)
    expect(user.provider_availability_pause_threshold_for("codex")).to eq(15)
    expect(user.provider_availability_pause_threshold_for("muse")).to eq(20)
    expect(user.provider_availability_pause_threshold_for("agy")).to eq(25)
  end

  it "forces a Codex usage recheck and wakes provider-paused workflows" do
    sign_in_as(user)
    workflow = blocked_workflow("codex")
    result = CodexUsageProbe::Result.new(status: "ok", snapshot: { "remaining_percent" => 50.0 }, message: "Codex usage has 50% remaining.")
    allow(CodexUsageProbe).to receive(:refresh_for).and_return(result)

    expect {
      post "/api/v1/app/credentials/recheck_provider_availability", params: { provider: "codex" }
    }.to have_enqueued_job(WorkflowPhaseAdmissionJob).with(workflow.id)

    expect(response).to have_http_status(:ok)
    expect(CodexUsageProbe).to have_received(:refresh_for).with(hash_including(user: user, force: true))
    expect(parse_body["message"]).to eq(result.message)
  end

  it "forces a Claude usage recheck and returns depleted availability" do
    sign_in_as(user)
    result = ClaudeUsageProbe::Result.new(
      status: "exhausted",
      snapshot: { "session_pct" => 100.0, "session_reset_minutes" => 60 },
      message: "Claude usage limit has been reached."
    )
    allow(ClaudeUsageProbe).to receive(:refresh_for) do |user:, **|
      ProviderAvailabilityEvidence.record_claude_probe!(
        user: user,
        status: "exhausted",
        snapshot: result.snapshot,
        message: result.message,
        observed_at: Time.current
      )
      result
    end

    post "/api/v1/app/credentials/recheck_provider_availability", params: { provider: "claude" }

    expect(response).to have_http_status(:ok)
    expect(ClaudeUsageProbe).to have_received(:refresh_for).with(hash_including(user: user, force: true))
    expect(parse_body["message"]).to eq(result.message)
    expect(parse_body["provider"]).to eq("claude")
    expect(parse_body["availability"]).to include(
      "state" => "exhausted",
      "usage_exhausted" => true
    )
    expect(parse_body.dig("availability", "usage", "remaining_percent")).to eq(0.0)
  end

  it "forces an Antigravity readiness recheck through the plugin probe" do
    user.update!(gemini_api_key: "AIza-test")
    sign_in_as(user)
    stub_successful_cli("agy")
    allow(AgyCredentialProbe).to receive(:refresh_for).and_call_original

    post "/api/v1/app/credentials/recheck_provider_availability", params: { provider: "agy" }

    expect(response).to have_http_status(:ok)
    expect(AgyCredentialProbe).to have_received(:refresh_for).with(hash_including(user: user, force: true))
    expect(ProviderAvailabilityEvidence.where(user: user, provider: "agy", source: "usage_probe")).to exist
    expect(parse_body["message"]).to be_present
    expect(parse_body.dig("availability", "state")).to eq("available")
  end

  it "records a provider availability override and wakes provider-paused workflows" do
    sign_in_as(user)
    workflow = blocked_workflow("codex")

    expect {
      post "/api/v1/app/credentials/override_provider_availability", params: { provider: "codex" }
    }.to have_enqueued_job(WorkflowPhaseAdmissionJob).with(workflow.id)

    expect(response).to have_http_status(:ok)
    expect(user.reload.provider_availability_overridden?("codex")).to be(true)
    expect(parse_body.dig("user", "provider_availability_overrides", "codex")).to be_present
  end

  it "updates the selected chat provider" do
    sign_in_as(user)

    patch "/api/v1/app/credentials", params: {
      user: { chat_provider: "codex" }
    }

    expect(response).to have_http_status(:ok)
    expect(user.reload.chat_provider).to eq("codex")
    expect(parse_body.dig("user", "chat_provider")).to eq("codex")
  end

  it "only lists configured chat providers" do
    user.update!(codex_auth_mode: "api_key", codex_api_key: nil, codex_auth_json: nil)
    sign_in_as(user)

    get "/api/v1/app/credentials/options"

    expect(response).to have_http_status(:ok)
    providers = parse_body.dig("options", "chat_providers")
    expect(providers).to include("claude", "muse")
    expect(providers).not_to include("codex")
    providers.each { |provider| expect(user).to be_chat_provider_configured(provider) }
  end

  it "lists Antigravity as a configured chat provider when the shared Gemini key is saved" do
    user.update!(gemini_api_key: "AIza-test")
    sign_in_as(user)

    get "/api/v1/app/credentials/options"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("options", "chat_providers")).to include("agy")
  end

  it "updates team-visible profile fields" do
    sign_in_as(user)

    patch "/api/v1/app/credentials", params: {
      user: {
        name: "",
        first_name: "Ada",
        last_name: "Lovelace",
        github_handle: "@ada",
        profile_bio: "Keeps the machines honest.",
        profile_location: " London ",
        profile_company: " Analytical Engines Ltd ",
        profile_website: "https://example.com/ada",
        avatar_url: "https://example.com/ada.png"
      }
    }

    expect(response).to have_http_status(:ok)
    user.reload
    expect(user.display_name).to eq("Ada Lovelace")
    expect(user.github_handle).to eq("ada")
    expect(user.profile_bio).to eq("Keeps the machines honest.")
    expect(user.profile_location).to eq("London")
    expect(user.profile_company).to eq("Analytical Engines Ltd")
    expect(user.profile_website).to eq("https://example.com/ada")
    expect(parse_body["user"]).to include(
      "first_name" => "Ada",
      "last_name" => "Lovelace",
      "display_name" => "Ada Lovelace",
      "github_handle" => "ada",
      "profile_location" => "London",
      "profile_company" => "Analytical Engines Ltd",
      "profile_website" => "https://example.com/ada",
      "profile_bio" => "Keeps the machines honest.",
      "avatar_url" => "https://example.com/ada.png"
    )
  end

  it "renames the profile handle through the shared registry and reports uniqueness errors" do
    other = Factories.user(email_address: "claimed@example.com")
    sign_in_as(user)

    patch "/api/v1/app/credentials", params: { user: { handle: "ada-lovelace" } }
    expect(response).to have_http_status(:ok)
    expect(user.reload.handle).to eq("ada-lovelace")
    expect(parse_body.dig("user", "handle")).to eq("ada-lovelace")

    patch "/api/v1/app/credentials", params: { user: { handle: other.handle } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(user.reload.handle).to eq("ada-lovelace")
  end

  it "clears blank profile fields without clearing blank write-only credentials" do
    sign_in_as(user)
    user.update!(profile_company: "Analytical Engines Ltd", profile_bio: "Notes")

    patch "/api/v1/app/credentials", params: {
      user: {
        profile_company: "",
        profile_bio: "",
        github_token: ""
      }
    }

    expect(response).to have_http_status(:ok)
    user.reload
    expect(user.profile_company).to be_nil
    expect(user.profile_bio).to be_nil
    expect(user.github_token).to eq("ghp_existing")
  end

  it "returns validation errors" do
    sign_in_as(user)

    patch "/api/v1/app/credentials", params: {
      user: { agent_provider: "oracle" }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(user.reload.agent_provider).not_to eq("oracle")
  end

  it "clears known credentials" do
    sign_in_as(user)
    allow(AgentProviders::Muse).to receive(:refresh_usage!).and_return(nil)
    workflow = blocked_workflow("muse")

    post "/api/v1/app/credentials/clear_credential", params: { credential: "muse_api_key" }

    expect(response).to have_http_status(:ok)
    expect(user.reload.muse_api_key).to be_nil
    expect(parse_body["message"]).to eq(I18n.t("api.credentials.cleared", label: I18n.t("api.credentials.labels.muse_api_key")))
    expect(parse_body.dig("credential_status", "muse_api_key")).to be false
    expect(AgentProviders::Muse).to have_received(:refresh_usage!).with(hash_including(user: user, force: true))
    expect(WorkflowPhaseAdmissionJob).to have_been_enqueued.with(workflow.id).at_least(:once)
  end

  it "localizes successful credential clearing in German and Latin" do
    sign_in_as(user)
    allow(AgentProviders::Claude).to receive(:refresh_usage!).and_return(nil)
    allow(AgentProviders::Muse).to receive(:refresh_usage!).and_return(nil)
    user.update!(locale: "de", claude_oauth_token: "claude-secret")

    post "/api/v1/app/credentials/clear_credential", params: { credential: "claude_oauth_token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Claude-OAuth-Token gelöscht.")

    user.update!(locale: "la", muse_api_key: "muse-secret")

    post "/api/v1/app/credentials/clear_credential", params: { credential: "muse_api_key" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Credentialia (clavis API Muse) deleta sunt.")
  end

  it "tests a configured Muse credential and returns the provider result" do
    sign_in_as(user)
    stub_successful_cli("muse")

    post "/api/v1/app/credentials/test_credential", params: { credential: "muse_api_key" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to be_present
    expect(parse_body["credential_test"]).to include(
      "credential" => "muse_api_key",
      "ok" => true,
      "message" => parse_body.fetch("message"),
      "details" => {}
    )
    expect(response.body).not_to include("muse-existing")
  end

  it "tests Antigravity readiness through the shared Gemini credential" do
    sign_in_as(user)
    user.update!(gemini_api_key: "AIza-test")
    stub_successful_cli("agy")

    post "/api/v1/app/credentials/test_credential", params: { credential: "agy" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("credential_test", "credential")).to eq("agy")
    expect(parse_body.dig("credential_test", "details", "shared_credential")).to eq("gemini_api_key")
    expect(response.body).not_to include("AIza-test")
  end

  it "tests Antigravity readiness through the shared Gemini credential" do
    sign_in_as(user)
    user.update!(gemini_api_key: "AIza-test")
    stub_successful_cli("agy")

    post "/api/v1/app/credentials/test_credential", params: { credential: "agy" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("credential_test", "credential")).to eq("agy")
    expect(parse_body.dig("credential_test", "details", "shared_credential")).to eq("gemini_api_key")
    expect(response.body).not_to include("AIza-test")
  end

  it "rejects unknown credential tests" do
    sign_in_as(user)

    post "/api/v1/app/credentials/test_credential", params: { credential: "api_token" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("unknown_credential")
  end

  it "localizes credential errors in German" do
    user.update!(locale: "de")
    sign_in_as(user)

    post "/api/v1/app/credentials/test_credential", params: { credential: "api_token" }

    expect(parse_body.dig("error", "code")).to eq("unknown_credential")
    expect(parse_body.dig("error", "message")).to eq("Unbekannte Anmeldedaten.")
  end

  it "tests an unsaved GitHub token with the required classic PAT repository scope" do
    sign_in_as(user)
    stub_request(:get, "https://api.github.com/user")
      .with(headers: { "Authorization" => "token ghp_pasted" })
      .to_return(
        { headers: { "Content-Type" => "application/json", "X-OAuth-Scopes" => "read:user" }, body: { login: "ada" }.to_json },
        { headers: { "Content-Type" => "application/json", "X-OAuth-Scopes" => "repo" }, body: { login: "ada" }.to_json }
      )

    params = { github_token: "ghp_pasted", probe_repository: "acme/widgets" }
    post "/api/v1/app/credentials/test_github_token", params: params
    expect(parse_body.dig("credential_test", "ok")).to be(false)
    expect(parse_body.dig("credential_test", "details", "missing_scopes")).to eq([ "repo" ])

    post "/api/v1/app/credentials/test_github_token", params: params

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("credential_test", "details")).to include("login" => "ada", "missing_scopes" => [])
    expect(parse_body.dig("credential_test", "ok")).to be true
    # The pasted token is never persisted by a test.
    expect(user.reload.github_token).to eq("ghp_existing")
  end

  it "probes the selected repository for an unsaved fine-grained GitHub token" do
    sign_in_as(user)
    json = { "Content-Type" => "application/json" }
    repo = "https://api.github.com/repos/acme/selected"
    stub_request(:get, "https://api.github.com/user")
      .with(headers: { "Authorization" => "token github_pat_unsaved" })
      .to_return(headers: json, body: { login: "ada" }.to_json)
    stub_request(:get, repo).to_return(headers: json, body: { default_branch: "main" }.to_json)
    stub_request(:get, "#{repo}/git/refs/heads/main").to_return(headers: json, body: { object: { sha: "base123" } }.to_json)
    checks = stub_request(:get, "#{repo}/commits/base123/check-runs")
      .with(headers: { "Authorization" => "token github_pat_unsaved" })
      .to_return(status: 403, headers: json, body: { message: "Forbidden" }.to_json)

    post "/api/v1/app/credentials/test_github_token", params: { github_token: "github_pat_unsaved", probe_repository: "acme/selected" }

    expect(response).to have_http_status(:ok)
    expect(checks).to have_been_requested
    expect(parse_body.fetch("credential_test")).to include(
      "ok" => false, "details" => include("probed_repository" => "acme/selected", "missing_repository_permissions" => %w[checks:read])
    )
    expect(user.reload.github_token).to eq("ghp_existing")
  end

  it "preflights whether claude already works on this machine" do
    sign_in_as(user)
    stub_successful_cli("claude")

    post "/api/v1/app/credentials/test_claude_cli"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("credential_test", "ok")).to be true
  end

  it "starts the Claude OAuth flow using the provider paste callback" do
    sign_in_as(user)

    post "/api/v1/app/credentials/claude_oauth_start"

    expect(response).to have_http_status(:ok)
    authorize_url = parse_body["authorize_url"]
    expect(authorize_url).to start_with(ClaudeOauth::AUTHORIZE_URL)
    params = Rack::Utils.parse_query(URI(authorize_url).query)
    expect(params["redirect_uri"]).to eq(ClaudeOauth::PASTE_REDIRECT_URI)
    expect(params["code_challenge_method"]).to eq("S256")
  end

  it "exchanges a pasted code, saves the token, and tests it" do
    sign_in_as(user)
    allow(AgentProviders::Claude).to receive(:refresh_usage!).and_return(nil)
    workflow = blocked_workflow("claude")
    post "/api/v1/app/credentials/claude_oauth_start"
    state = Rack::Utils.parse_query(URI(parse_body["authorize_url"]).query)["state"]

    stub_request(:post, ClaudeOauth::TOKEN_URL)
      .to_return(status: 200, body: { access_token: "sk-ant-oat01-new" }.to_json, headers: { "Content-Type" => "application/json" })
    stub_successful_cli("claude")

    post "/api/v1/app/credentials/claude_oauth_exchange", params: { code: "auth-code##{state}" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("credential_test", "ok")).to be true
    expect(user.reload.claude_oauth_token).to eq("sk-ant-oat01-new")
    expect(AgentProviders::Claude).to have_received(:refresh_usage!).with(hash_including(user: user, force: true))
    expect(WorkflowPhaseAdmissionJob).to have_been_enqueued.with(workflow.id).at_least(:once)
  end

  it "rejects an exchange that was never started" do
    sign_in_as(user)
    allow(Rails.logger).to receive(:warn)

    post "/api/v1/app/credentials/claude_oauth_exchange", params: { code: "x" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("oauth_not_started")
    expect(Rails.logger).to have_received(:warn).with(hash_including(
      event: "oauth_exchange_rejected",
      provider: "claude",
      response: "oauth_not_started",
      reason: "not_started"
    ))
  end

  it "saves a long-lived token directly when a sk-ant- value is pasted instead of an auth code" do
    sign_in_as(user)
    allow(AgentProviders::Claude).to receive(:refresh_usage!).and_return(nil)
    workflow = blocked_workflow("claude")
    post "/api/v1/app/credentials/claude_oauth_start"

    stub_successful_cli("claude")

    post "/api/v1/app/credentials/claude_oauth_exchange", params: { code: "sk-ant-oat01-direct-token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("credential_test", "ok")).to be true
    expect(user.reload.claude_oauth_token).to eq("sk-ant-oat01-direct-token")
    expect(AgentProviders::Claude).to have_received(:refresh_usage!).with(hash_including(user: user, force: true))
    expect(WorkflowPhaseAdmissionJob).to have_been_enqueued.with(workflow.id).at_least(:once)
  end

  it "saves a long-lived token directly even without a prior oauth start" do
    sign_in_as(user)
    allow(AgentProviders::Claude).to receive(:refresh_usage!).and_return(nil)
    workflow = blocked_workflow("claude")

    stub_successful_cli("claude")

    post "/api/v1/app/credentials/claude_oauth_exchange", params: { code: "sk-ant-oat01-no-flow-needed" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("credential_test", "ok")).to be(true)
    expect(user.reload.claude_oauth_token).to eq("sk-ant-oat01-no-flow-needed")
    expect(AgentProviders::Claude).to have_received(:refresh_usage!).with(hash_including(user: user, force: true))
    expect(WorkflowPhaseAdmissionJob).to have_been_enqueued.with(workflow.id).at_least(:once)
  end

  it "starts the Codex OAuth flow using the CLI paste callback" do
    sign_in_as(user)
    allow(CodexOauth).to receive(:start_callback_listener) { |user:, **| user == self.user }

    post "/api/v1/app/credentials/codex_oauth_start"

    expect(response).to have_http_status(:ok)
    expect(parse_body["listener_started"]).to be true
    authorize_url = parse_body["authorize_url"]
    expect(authorize_url).to start_with(CodexOauth::AUTHORIZE_URL)
    params = Rack::Utils.parse_query(URI(authorize_url).query)
    expect(params["redirect_uri"]).to eq(CodexOauth::PASTE_REDIRECT_URI)
    expect(params["code_challenge_method"]).to eq("S256")
    expect(params["scope"]).to eq(CodexOauth::SCOPE)
  end

  it "exchanges a pasted Codex code, saves auth.json, switches mode, and tests it" do
    sign_in_as(user)
    allow(AgentProviders::Codex).to receive(:refresh_usage!).and_return(nil)
    workflow = blocked_workflow("codex")
    workflow.update!(provider_account: user.default_provider_account("codex"))
    other_account = ProviderAccount.create!(
      user: user, provider_key: "codex", authentication_kind: "api_key", position: 1,
      credential_payload: { "codex_auth_mode" => "api_key", "codex_api_key" => "second-key" }
    )
    other_workflow = blocked_workflow("codex")
    other_workflow.update!(provider_account: other_account)
    allow(CodexOauth).to receive(:start_callback_listener).and_return(true)
    post "/api/v1/app/credentials/codex_oauth_start"
    state = Rack::Utils.parse_query(URI(parse_body["authorize_url"]).query)["state"]

    stub_request(:post, CodexOauth::TOKEN_URL)
      .to_return(
        status: 200,
        body: {
          id_token: "id-token-new",
          access_token: "access-token-new",
          refresh_token: "refresh-token-new"
        }.to_json,
        headers: { "Content-Type" => "application/json" }
      )
    stub_successful_cli("codex")

    post "/api/v1/app/credentials/codex_oauth_exchange", params: { code: "auth-code##{state}" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("credential_test", "ok")).to be true
    expect(user.reload.codex_auth_mode).to eq("chatgpt_login")
    saved = JSON.parse(user.codex_auth_json)
    expect(saved["auth_mode"]).to eq("chatgpt")
    expect(saved.dig("tokens", "access_token")).to eq("access-token-new")
    account = user.default_provider_account("codex")
    expect(account.recovered_credential_generation).to eq(account.credential_generation)
    expect(ProviderAvailabilityEvidence.find_by!(account_id: account.public_id, source: "credential_recheck").status).to eq("available")
    expect(workflow.reload.provider_account).to eq(account)
    expect(WorkflowPhaseAdmissionJob).to have_been_enqueued.with(workflow.id).at_least(:once)
    expect(WorkflowPhaseAdmissionJob).not_to have_been_enqueued.with(other_workflow.id)
  end

  it "names an OAuth-connected Codex subscription after the id_token email" do
    sign_in_as(user)
    usage_result = CodexUsageProbe::Result.new(status: "ok", snapshot: {}, message: "Codex credentials are valid.")
    allow(AgentProviders::Codex).to receive(:refresh_usage!).and_return(usage_result)
    allow(CodexOauth).to receive(:start_callback_listener).and_return(true)
    post "/api/v1/app/credentials/codex_oauth_start", params: { provider_account: true }
    state = Rack::Utils.parse_query(URI(parse_body["authorize_url"]).query)["state"]
    id_token = "h.#{Base64.urlsafe_encode64({ email: 'dev@example.com' }.to_json, padding: false)}.s"
    stub_request(:post, CodexOauth::TOKEN_URL)
      .to_return(status: 200, body: { id_token: id_token, access_token: "a", refresh_token: "r" }.to_json, headers: { "Content-Type" => "application/json" })

    post "/api/v1/app/credentials/codex_oauth_exchange", params: { code: "auth-code##{state}" }

    expect(response).to have_http_status(:ok), response.body
    expect(parse_body.dig("provider_account", "name")).to eq("Codex - dev@example.com")
    account = user.provider_accounts.find_by!(public_id: parse_body.dig("provider_account", "id"))
    expect(account.recovered_credential_generation).to eq(account.credential_generation)
  end

  it "commits recovery for a reauthenticated named Codex account" do
    sign_in_as(user)
    account = user.provider_accounts.create!(
      provider_key: "codex", position: 1, label: "Work", authentication_kind: "chatgpt_login",
      credential_payload: { "codex_auth_mode" => "chatgpt_login", "codex_auth_json" => "old" }
    )
    old_generation = account.credential_generation
    usage_result = CodexUsageProbe::Result.new(status: "ok", snapshot: {}, message: "Codex credentials are valid.")
    allow(AgentProviders::Codex).to receive(:refresh_usage!).and_return(usage_result)
    allow(CodexOauth).to receive(:start_callback_listener).and_return(true)
    post "/api/v1/app/credentials/codex_oauth_start", params: { provider_account_id: account.public_id }
    state = Rack::Utils.parse_query(URI(parse_body["authorize_url"]).query)["state"]
    stub_request(:post, CodexOauth::TOKEN_URL)
      .to_return(status: 200, body: { id_token: "i", access_token: "a", refresh_token: "r" }.to_json, headers: { "Content-Type" => "application/json" })

    post "/api/v1/app/credentials/codex_oauth_exchange", params: { code: "auth-code##{state}" }

    expect(response).to have_http_status(:ok), response.body
    account.reload
    expect(account.credential_generation).to be > old_generation
    expect(account.recovered_credential_generation).to eq(account.credential_generation)
  end

  it "names an OAuth-connected Claude subscription after the token response email, then falls back" do
    sign_in_as(user)
    allow(AgentProviders::Claude).to receive(:refresh_usage!).and_return(nil)
    [ { account: { email_address: "thomas@example.com" } }, {} ].each do |extra|
      post "/api/v1/app/credentials/claude_oauth_start", params: { provider_account: true }
      state = Rack::Utils.parse_query(URI(parse_body["authorize_url"]).query)["state"]
      stub_request(:post, ClaudeOauth::TOKEN_URL)
        .to_return(status: 200, body: { access_token: "sk-ant-oat01-#{extra.size}" }.merge(extra).to_json, headers: { "Content-Type" => "application/json" })

      post "/api/v1/app/credentials/claude_oauth_exchange", params: { code: "auth-code##{state}" }
      expect(response).to have_http_status(:ok), response.body
    end

    expect(user.provider_accounts.where(provider_key: "claude").in_position_order.pluck(:label).last(2))
      .to eq([ "Claude Code - thomas@example.com", "Claude Code - Subscription 3" ])
  end

  it "rejects a Codex exchange that was never started" do
    sign_in_as(user)

    post "/api/v1/app/credentials/codex_oauth_exchange", params: { code: "x" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("oauth_not_started")
  end

  it "logs a Codex exchange failure reason without OAuth secrets" do
    sign_in_as(user)
    allow(CodexOauth).to receive(:start_callback_listener).and_return(true)
    warnings = []
    allow(Rails.logger).to receive(:warn) { |payload| warnings << payload }
    post "/api/v1/app/credentials/codex_oauth_start"
    state = Rack::Utils.parse_query(URI(parse_body["authorize_url"]).query)["state"]
    secret_code = "ac.2.secret-authorization-code"

    post "/api/v1/app/credentials/codex_oauth_exchange", params: { code: "#{secret_code}#wrong-state" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("oauth_exchange_failed")
    expect(warnings).to include(hash_including(
      event: "oauth_exchange_rejected",
      provider: "codex",
      response: "oauth_exchange_failed",
      reason: "state_mismatch",
      message: be_present
    ))
    expect(warnings.to_json).not_to include(secret_code, state)
  end

  it "does not log secrets echoed by an upstream OAuth rejection" do
    sign_in_as(user)
    allow(CodexOauth).to receive(:start_callback_listener).and_return(true)
    warnings = []
    allow(Rails.logger).to receive(:warn) { |payload| warnings << payload }
    post "/api/v1/app/credentials/codex_oauth_start"
    state = Rack::Utils.parse_query(URI(parse_body["authorize_url"]).query)["state"]
    secret_code = "ac.2.secret-authorization-code"
    secret_token = "secret-token-from-upstream"
    stub_request(:post, CodexOauth::TOKEN_URL)
      .to_return(
        status: 400,
        body: { error_description: "Rejected code #{secret_code}, state #{state}, token #{secret_token}" }.to_json,
        headers: { "Content-Type" => "application/json" }
      )

    post "/api/v1/app/credentials/codex_oauth_exchange", params: { code: secret_code }

    expect(response).to have_http_status(:unprocessable_content)
    expect(warnings).to include(hash_including(
      event: "oauth_exchange_rejected",
      provider: "codex",
      response: "oauth_exchange_failed",
      reason: "upstream_rejected",
      message: be_present
    ))
    expect(warnings.to_json).not_to include(secret_code, state, secret_token)
  end

  it "rejects oversized and unsupported personal files without storing blobs or bytes" do
    sign_in_as(user)
    stub_const("Document::MAX_FILE_SIZE", 10)
    files = [ upload_file(content: "x" * 11), upload_file(name: "data.zip", content_type: "application/zip", content: "PK\x03\x04") ]

    expect(ActiveStorage::Blob.service).not_to receive(:upload)
    expect {
      post "/api/v1/app/credentials/documents", params: { document: { files: files } }
    }.not_to change(ActiveStorage::Blob, :count)
    expect(response).to have_http_status(:unprocessable_content)
    expect(user.documents).to be_empty
  end

  it "uploads and deletes personal documents" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/credentials/documents", params: {
        document: { files: [ upload_file ] }
      }
    }.to change(Document, :count).by(1)

    expect(response).to have_http_status(:created)
    body = parse_body
    expect(body["documents"].map { |document| document["kind"] }).to contain_exactly("file")

    file_document = body["documents"].find { |document| document["kind"] == "file" }
    expect(file_document["file_path"]).to eq("/api/v1/app/credentials/documents/#{file_document['id']}/file")
    expect(file_document).to include(
      "source_url" => nil,
      "updated_at" => be_present
    )

    document = user.documents.find_by!(kind: "file")
    delete "/api/v1/app/credentials/documents/#{document.id}"

    expect(response).to have_http_status(:ok)
    expect(Document.where(id: document.id)).not_to exist
    expect(parse_body["id"]).to eq(document.id)
    expect(parse_body["message"]).to eq(I18n.t("api.credentials.documents.removed"))
  end

  it "localizes personal document validation messages" do
    user.update!(locale: "de")
    sign_in_as(user)

    post "/api/v1/app/credentials/documents", params: { document: {} }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq("Wähle eine Datei.")
  end

  it "downloads a personal document's non-previewable raw file with restrictive browser headers" do
    sign_in_as(user)
    document = user.documents.build(kind: "file", user: user)
    document.file.attach(upload_file(name: "notes.txt", content_type: "text/plain", content: "hello world"))
    document.save!

    get "/api/v1/app/credentials/documents/#{document.id}/file"

    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Type"]).to include("text/plain")
    expect(response.headers["Content-Disposition"]).to include("attachment")
    expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
    expect(response.headers["Content-Security-Policy"]).to eq("sandbox")
    expect(response.headers["Cache-Control"]).to include("private", "max-age=31536000", "immutable")
    expect(response.body).to eq("hello world")
  end

  it "404s fetching another user's personal document file" do
    sign_in_as(user)
    other_user = Factories.user
    document = other_user.documents.build(kind: "file", user: other_user)
    document.file.attach(upload_file)
    document.save!

    get "/api/v1/app/credentials/documents/#{document.id}/file"

    expect(response).to have_http_status(:not_found)
  end

  it "keeps Default and named tokens independent across creation, rotation and revocation" do
    default = user.generate_api_token!
    headers = { "Authorization" => "Bearer #{default}" }
    path = "/api/v1/app/credentials/api_tokens"
    post path, params: { name: "  Laptop  " }, headers: headers
    expect(response).to have_http_status(:created)
    secret = parse_body.fetch("new_api_token")
    tokens = parse_body.dig("credential_status", "api_tokens")
    expect(tokens.map { |row| row.fetch("name") }).to eq(%w[Default Laptop])
    id = tokens.last.fetch("id")
    get "/api/v1/app/credentials", headers: { "Authorization" => "Bearer #{secret}" }
    expect(parse_body.dig("credential_status", "api_tokens")).to eq(tokens)
    expect(response.body).not_to include(secret)
    expect(response.body).not_to include(default)

    post "#{path}/#{id}/rotate", headers: headers
    rotated = parse_body.fetch("new_api_token")
    get "/api/v1/app/credentials", headers: { "Authorization" => "Bearer #{secret}" }
    expect(response).to have_http_status(:unauthorized)
    get "/api/v1/app/credentials", headers: { "Authorization" => "Bearer #{rotated}" }
    expect(response).to have_http_status(:ok)

    delete "#{path}/#{id}", headers: headers
    expect(parse_body.dig("credential_status", "api_tokens").pluck("name")).to eq([ "Default" ])
    get "/api/v1/app/credentials", headers: { "Authorization" => "Bearer #{rotated}" }
    expect(response).to have_http_status(:unauthorized)
    get "/api/v1/app/credentials", headers: headers
    expect(response).to have_http_status(:ok)
  end

  it "honors the owner's current admin access and revokes only the selected credential" do
    admin_token = user.user_api_tokens.build(name: "Reports").issue!
    second = user.user_api_tokens.build(name: "Build").issue!
    member_token = Factories.user.user_api_tokens.build(name: "Reports").issue!
    user.generate_api_token!
    delete "/api/v1/app/credentials/revoke_api_token", headers: { "Authorization" => "Bearer #{second}" }
    expect(parse_body.dig("credential_status", "api_tokens").pluck("name")).to contain_exactly("Reports", "Build")
    expect(user.reload.api_token).to be_nil

    job = Factories.job(user: user)
    get "/api/v1/admin/jobs/#{job.id}", headers: { "Authorization" => "Bearer #{member_token}" }
    expect(response).to have_http_status(:forbidden)
    get "/api/v1/admin/jobs/#{job.id}", headers: { "Authorization" => "Bearer #{admin_token}" }
    expect(response).to have_http_status(:ok)
  end

  it "creates Default only when absent and never overwrites it on a duplicate submission" do
    sign_in_as(user)
    path = "/api/v1/app/credentials/api_tokens"
    post path, params: { name: "Default" }
    secret = parse_body.fetch("new_api_token")
    expect(parse_body.dig("credential_status", "api_tokens")).to eq([ { "id" => nil, "name" => "Default" } ])

    post path, params: { name: "default" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(user.reload.api_token).to eq(secret)
  end

  it "rejects ambiguous names and scopes named token changes to the owner" do
    sign_in_as(user)
    path = "/api/v1/app/credentials/api_tokens"
    post path, params: { name: "Build" }
    expect(response).to have_http_status(:created)
    id = parse_body.dig("credential_status", "api_tokens").first.fetch("id")
    [ " ", "build", "x" * 101 ].each do |name|
      post path, params: { name: name }
      expect(response).to have_http_status(:unprocessable_content)
    end

    sign_in_as(Factories.user)
    post "#{path}/#{id}/rotate"
    expect(response).to have_http_status(:not_found)
    delete "#{path}/#{id}"
    expect(response).to have_http_status(:not_found)
  end

  it "rotates and revokes personal API tokens for non-admins" do
    admin = user
    non_admin = Factories.user
    repository = Factories.repository(user: non_admin)
    expect(admin).to be_admin
    expect(non_admin).not_to be_admin
    sign_in_as(non_admin)

    post "/api/v1/app/credentials/rotate_api_token"

    expect(response).to have_http_status(:ok)
    token = parse_body["new_api_token"]
    expect(token).to start_with("syrus_")
    expect(non_admin.reload.api_token).to eq(token)
    expect(parse_body.dig("credential_status", "api_token")).to be true

    get "/api/v1/app/repositories", headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("active_repositories").map { |repo| repo["id"] }).to include(repository.id)

    delete "/api/v1/app/credentials/revoke_api_token"

    expect(response).to have_http_status(:ok)
    expect(non_admin.reload.api_token).to be_nil
    expect(parse_body.dig("credential_status", "api_token")).to be false
  end

  it "keeps personal API tokens out of admin-only endpoints for non-admins" do
    user
    non_admin = Factories.user
    token = non_admin.generate_api_token!

    get "/api/v1/app/admin/users", headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "returns locale in the credentials payload" do
    user.update!(locale: "de")
    sign_in_as(user)

    get "/api/v1/app/credentials"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("user", "locale")).to eq("de")
  end

  it "updates the user locale via PATCH" do
    sign_in_as(user)

    patch "/api/v1/app/credentials", params: { user: { locale: "la" } }

    expect(response).to have_http_status(:ok)
    expect(user.reload.locale).to eq("la")
    expect(parse_body.dig("user", "locale")).to eq("la")
  end

  it "rejects invalid locales" do
    sign_in_as(user)

    patch "/api/v1/app/credentials", params: { user: { locale: "klingon" } }

    expect(response).to have_http_status(:unprocessable_content)
  end

  it "returns available locales in credentials options" do
    sign_in_as(user)

    get "/api/v1/app/credentials/options"

    expect(parse_body.dig("options", "locales")).to eq(User::LOCALES)
  end

  describe "POST /connect_onboarding_provider" do
    it "401s with a JSON error when signed out" do
      post "/api/v1/app/credentials/connect_onboarding_provider", params: { provider: "muse" }

      expect(response).to have_http_status(:unauthorized)
      expect(parse_body.dig("error", "code")).to eq("unauthorized")
    end

    it "rejects a non-admin who has not completed onboarding, enabling nothing" do
      PluginRecord.find_by!(name: "muse_agent").update!(enabled: false)
      user
      non_admin = Factories.user(admin: false)
      sign_in_as(non_admin)

      post "/api/v1/app/credentials/connect_onboarding_provider", params: { provider: "muse" }

      expect(response).to have_http_status(:forbidden)
      expect(parse_body.dig("error", "code")).to eq("forbidden")
      expect(PluginRecord.find_by!(name: "muse_agent").enabled).to be(false)
    end

    it "enables exactly the plugin backing the connected provider, leaving other agent-provider plugins untouched" do
      muse_agent = PluginRecord.find_by!(name: "muse_agent")
      muse_agent.update!(enabled: false)
      claude_agent = PluginRecord.find_by!(name: "claude_agent")
      claude_agent.update!(enabled: true)
      user.update!(agent_provider: "claude")
      sign_in_as(user)

      post "/api/v1/app/credentials/connect_onboarding_provider", params: { provider: "muse" }

      expect(response).to have_http_status(:ok)
      expect(muse_agent.reload.enabled).to be(true)
      expect(claude_agent.reload.enabled).to be(true)
      expect(user.reload.agent_provider).to eq("muse")
      expect(parse_body.dig("user", "agent_provider")).to eq("muse")
      expect(parse_body["message"]).to eq(I18n.t("api.credentials.provider_enabled", provider: muse_agent.display_name || muse_agent.name))

      get "/api/v1/app/setup"

      expect(parse_body["credential_status"]).to include(
        "agent" => true,
        "active_agent_provider" => "muse",
        "active_agent_provider_label" => "Muse Code"
      )
    end

    it "enables the connected provider plugin's dependencies through the cascade-aware path" do
      Syrus::PluginRegistry.register(disableable: true, experimental: false, requires_syrus: nil, name: "onboarding-runtime", version: "1.0.0", default_enabled: false)
      Syrus::PluginRegistry.register(disableable: true, experimental: false, requires_syrus: nil,
        name: "onboarding-provider",
        version: "1.0.0",
        default_enabled: false,
        depends_on: [ "onboarding-runtime" ],
        provides: { agent_provider: CredentialsSpec::CascadingProvider }
      )
      provider = PluginRecord.find_by!(name: "onboarding-provider")
      dependency = PluginRecord.find_by!(name: "onboarding-runtime")
      sign_in_as(user)

      post "/api/v1/app/credentials/connect_onboarding_provider", params: { provider: "cascading" }

      expect(response).to have_http_status(:ok)
      expect(provider.reload.enabled?).to be(true)
      expect(dependency.reload.enabled?).to be(true)
    end

    it "blocks an onboarding cascade with an experimental dependency without partially enabling it" do
      Syrus::PluginRegistry.register(disableable: true, requires_syrus: nil,
        name: "onboarding-experimental-runtime",
        version: "1.0.0",
        default_enabled: false,
        experimental: true
      )
      Syrus::PluginRegistry.register(disableable: true, experimental: false, requires_syrus: nil,
        name: "onboarding-beta-blocked-provider",
        version: "1.0.0",
        default_enabled: false,
        depends_on: [ "onboarding-experimental-runtime" ],
        provides: { agent_provider: CredentialsSpec::BetaBlockedProvider }
      )
      provider = PluginRecord.find_by!(name: "onboarding-beta-blocked-provider")
      dependency = PluginRecord.find_by!(name: "onboarding-experimental-runtime")
      AppSetting.current.update!(beta_mode_enabled: false)
      user.update!(agent_provider: "claude")
      sign_in_as(user)

      post "/api/v1/app/credentials/connect_onboarding_provider", params: { provider: "beta_blocked" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("beta_mode_not_enabled")
      expect(provider.reload.enabled?).to be(false)
      expect(dependency.reload.enabled?).to be(false)
      expect(user.reload.agent_provider).to eq("claude")
    end

    it "is idempotent when the plugin is already enabled" do
      PluginRecord.find_by!(name: "muse_agent").update!(enabled: true)
      sign_in_as(user)

      post "/api/v1/app/credentials/connect_onboarding_provider", params: { provider: "muse" }

      expect(response).to have_http_status(:ok)
      expect(PluginRecord.find_by!(name: "muse_agent").enabled).to be(true)
    end

    it "rejects a provider with no matching agent-provider plugin, enabling nothing" do
      PluginRecord.find_by!(name: "muse_agent").update!(enabled: false)
      user.update!(agent_provider: "claude")
      sign_in_as(user)

      post "/api/v1/app/credentials/connect_onboarding_provider", params: { provider: "does-not-exist" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("unknown_provider")
      expect(PluginRecord.find_by!(name: "muse_agent").enabled).to be(false)
      expect(user.reload.agent_provider).to eq("claude")
    end

    it "never flips an arbitrary plugin by client-supplied name outside the agent_provider mapping" do
      video_walkthroughs = PluginRecord.find_or_create_by!(name: "video_walkthroughs")
      video_walkthroughs.update!(enabled: false)
      sign_in_as(user)

      post "/api/v1/app/credentials/connect_onboarding_provider", params: { provider: "video_walkthroughs" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("unknown_provider")
      expect(video_walkthroughs.reload.enabled).to be(false)
    end

    it "rejects the request once the operator has finished onboarding, enabling nothing" do
      PluginRecord.find_by!(name: "muse_agent").update!(enabled: false)
      Factories.epic(user: user, done_at: Time.current)
      sign_in_as(user)

      post "/api/v1/app/credentials/connect_onboarding_provider", params: { provider: "muse" }

      expect(response).to have_http_status(:forbidden)
      expect(PluginRecord.find_by!(name: "muse_agent").enabled).to be(false)
    end
  end
end
