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
end
