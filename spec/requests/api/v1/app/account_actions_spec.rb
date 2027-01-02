require "rails_helper"

RSpec.describe "Account actions", type: :request do
  let(:user) { Factories.user }
  before { sign_in_as(user) }

  def read(command = nil, route: "/credentials", query: "", **params)
    body = { provider: "core.account", account: user.id, route:, selection: [], command:, query: }
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params: body.merge(params), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "keeps credential commands in secure settings and omits missing targets" do
    expect(read(route: "/profile").pluck("key")).to include("security", "registerPasskey", "timeZone", "notifications")
    expect(read(route: "/profile").pluck("key")).not_to include("createToken", "testGithub")
    expect(read.pluck("key")).to include("createToken", "createBridge", "testGithub")
    expect(read.pluck("key")).not_to include("revokeToken", "removePasskey", "unregister")
  end

  it "projects only owned passkey and token metadata and drops revoked tokens" do
    user.passkeys.create!(nickname: "Home", external_id: "private", public_key: "key")
    Factories.user.passkeys.create!(nickname: "Other", external_id: "other", public_key: "key")
    expect(read("removePasskey").pluck("label")).to match([ /Home/ ])
    token = user.user_api_tokens.build(name: "Laptop")
    secret = token.issue!
    expect(read("rotateToken")).to include(include("id" => token.id.to_s, "label" => "Laptop"))
    expect(response.body).not_to include(secret, token.token_digest)
    token.destroy!
    expect(read("revokeToken")).to be_empty
  end

  it "matches saved credentials by name and never returns a stored value" do
    user.update!(github_token: "private-github-value")
    expect(read("clearCredential", query: "github")).to include(include("id" => "github_token"))
    expect(response.body).not_to include("private-github-value")
    expect(read("testCredential", query: "@github_token")).to include(include("id" => "github_token"))
    user.clear_credential!("github_token")
    expect(read("clearCredential", query: "@github_token")).to be_empty
  end

  it "only resolves writable input sources and never substitutes a stale current repository" do
    repository = Factories.repository(user: user)
    other = Factories.repository
    choices = read("inputSources")
    expect(choices).to include(include("id" => repository.id.to_s))
    expect(choices).not_to include(include("id" => other.id.to_s))
    current = choices.find { |choice| choice["id"] == repository.id.to_s }
    expect(read(current: current).pluck("key")).to include("inputSources")
    repository.touch
    expect(read(current: current).pluck("key")).not_to include("inputSources")
  end

  it "offers dismissal only while the published tour is unseen" do
    focus = { type: "tour", id: "dashboard", revision: "1" }
    expect(read(focus: focus).pluck("key")).to include("dismissTour")
    user.mark_tour_seen("dashboard")
    expect(read(focus: focus).pluck("key")).not_to include("dismissTour")
    expect(read.pluck("key")).to include("resetTours")
  end

  it "requires the exact current device without exposing the push credential" do
    device = user.mobile_devices.create!(platform: "ios", token: "abcdef1234567890", device_name: "Phone",
      bundle_id: "app.syrus", apns_environment: "sandbox", last_registered_at: Time.current)
    target = read("unregister").first
    expect(response.body).not_to include(device.token, device.token.last(6))
    params = { id: device.id, action_account: user.id, action_revision: target.fetch("revision") }
    device.update!(device_name: "Changed")
    delete "/api/v1/app/mobile_devices/unregister", params: params
    expect(response).to have_http_status(:conflict)
    params[:action_revision] = read("unregister").first.fetch("revision")
    delete "/api/v1/app/mobile_devices/unregister", params: params
    expect(response).to have_http_status(:no_content)
    expect(user.mobile_devices.reload).to be_empty
  end

  it "rejects a replaced credential and clears only a fresh, owned selection" do
    user.update!(github_token: "original")
    target = read("clearCredential", query: "@github_token").first
    path = "/api/v1/app/credentials/clear_credential"
    guard = { action_account: user.id, action_revision: target.fetch("revision"), credential: target.fetch("id") }
    user.update!(github_token: "replacement")
    post path, params: guard, as: :json
    expect(response).to have_http_status(:conflict)
    expect(user.reload.github_token).to eq("replacement")
    guard[:action_revision] = read("clearCredential").first.fetch("revision")
    post path, params: guard.merge(action_account: Factories.user.id), as: :json
    expect(response).to have_http_status(:conflict)
    post path, params: guard, as: :json
    expect(response).to have_http_status(:ok)
    expect(user.reload.github_token).to be_nil
  end

  it "withdraws the pasted-key action when its probe is disabled after opening" do
    plugin = PluginRecord.find_by!(name: "video_walkthroughs")
    plugin.update!(enabled: true)
    expect(read.pluck("key")).to include("testGemini")
    get "/api/v1/app/credentials"
    expect(response.parsed_body.dig("credential_actions", "test_gemini")).to be(true)
    plugin.update!(enabled: false)
    expect(read.pluck("key")).not_to include("testGemini")
    post "/api/v1/app/credentials/test_gemini_key", params: { action_account: user.id, gemini_api_key: "unused" }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(response.body).not_to include("unused")
  end

  it "alternates linking and unlinking for a configured platform" do
    config = instance_double(PlatformIdentity::PlatformConfig::Slack, configured?: true)
    allow(PlatformIdentity::PlatformConfig::Base).to receive(:for).and_call_original
    allow(PlatformIdentity::PlatformConfig::Base).to receive(:for).with("slack").and_return(config)
    expect(read("linkPlatform").pluck("id")).to include("slack")
    identity = user.platform_identities.create!(platform: "slack", external_id: "member", linked_at: Time.current)
    expect(read("linkPlatform").pluck("id")).not_to include("slack")
    row = read("disconnectPlatform").first
    delete "/api/v1/app/platform_identities/#{identity.id}", params: { action_account: user.id, action_revision: row.fetch("revision") }
    expect(response).to have_http_status(:no_content)
    expect(read("linkPlatform").pluck("id")).to include("slack")
  end

  it "offers upload and removes only the selected personal document" do
    expect(read.pluck("key")).to include("addDocument", "reorderSidebar")
    path = "/api/v1/app/credentials/documents"
    file = Rack::Test::UploadedFile.new(StringIO.new("notes"), "text/plain", true, original_filename: "notes.txt")
    post path, params: { document: { files: [ file ] } }
    expect(response).to have_http_status(:created)
    id = response.parsed_body.dig("documents", 0, "id")
    row = read("removeDocument", query: "@#{id}").first
    delete "#{path}/#{id}", params: { action_account: user.id, action_revision: row.fetch("revision") }
    expect(response).to have_http_status(:no_content)
    expect(user.documents.exists?(id)).to be(false)
  end

  it "offers provider checks and overrides for the same available agent" do
    expect(read("recheck").pluck("id")).to include("codex")
    expect(read("override").pluck("id")).to include("codex")
    post "/api/v1/app/credentials/override_provider_availability", params: { provider: "codex" }
    expect(response).to have_http_status(:ok)
    expect(user.reload.provider_availability_overridden?("codex")).to be(true)
  end

  it "retires desktop creation and bridge revocation when their effects take place" do
    expect(read.pluck("key")).to include("createDesktop", "createBridge")
    post "/api/v1/app/desktop/api_token"
    expect(response).to have_http_status(:created)
    expect(read.pluck("key")).not_to include("createDesktop")
    expect(response.body).not_to include(user.reload.api_token)
    post "/api/v1/app/mcp_bridge_tokens", params: { name: "Work" }
    secret = response.parsed_body.fetch("plaintext")
    row = read("revokeBridge").first
    expect(row.fetch("label")).to include("Work")
    expect(response.body).not_to include(secret)
    delete "/api/v1/app/mcp_bridge_tokens/#{row.fetch('id')}"
    expect(read("revokeBridge")).to be_empty
  end
end
