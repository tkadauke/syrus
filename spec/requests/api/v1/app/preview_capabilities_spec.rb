require "rails_helper"
require "webmock/rspec"

# The broker is only ever called by trusted Syrus chrome. These examples attack
# it the way a hostile preview page, or a stale or foreign client, would.
RSpec.describe "API: /api/v1/app/preview_capabilities", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat) { ChatSession.create!(user: user, repository: repository) }
  let(:panel) { PreviewPanel::Service.open!(chat_session: chat, title: "Sketch", files: { "index.html" => "<h1>hi</h1>" }) }
  let(:viewer_id) { SecureRandom.hex(8) }
  let(:token) { PreviewSession::TokenMinter.issue(user: user, panel: panel, version: panel.current_version, mode: "interactive", viewer_id: viewer_id) }
  let(:base) { "/api/v1/app/preview_capabilities" }

  before do
    allow(User).to receive(:chat_providers).and_return(%w[claude])
    allow(SsrfGuard).to receive(:safe_addresses).and_wrap_original do |original, host|
      host.to_s.end_with?(".example.com") ? [ IPAddr.new("93.184.216.34") ] : original.call(host)
    end
    sign_in_as(user)
  end

  def grant(capability, duration, **params)
    post "#{base}/grants", params: { token: token, capability: capability, duration: duration }.merge(params)
  end

  def brokered_fetch(**params)
    post "#{base}/fetch", params: { token: token, capability: "network", method: "GET", url: "https://api.example.com/items" }.merge(params)
  end

  it "requires a signed-in user" do
    reset!
    post "#{base}/check", params: { token: token, capability: "camera" }

    expect(response).to have_http_status(:unauthorized).or have_http_status(:found)
  end

  describe "end_session" do
    it "revokes this viewer's session and once grants but leaves standing grants and other viewers" do
      grant("clipboard_write", "session")
      grant("camera", "always")
      session_grant = PreviewCapabilityGrant.find_by!(capability: "clipboard_write")
      always_grant = PreviewCapabilityGrant.find_by!(capability: "camera")
      other = PreviewCapabilityGrant.create!(
        user: user, chat_session: chat, repository: repository, preview_panel_id: panel.id, viewer_id: SecureRandom.hex(8),
        capability: "clipboard_write", scope_key: session_grant.scope_key, duration: "session", expires_at: 1.hour.from_now
      )

      delete "#{base}/sessions/#{viewer_id}"

      expect(response).to have_http_status(:no_content)
      expect(session_grant.reload.revoked_at).to be_present
      expect(always_grant.reload.revoked_at).to be_nil
      expect(other.reload.revoked_at).to be_nil
    end

    it "does not touch another user's grants for the same viewer id" do
      stranger = Factories.user
      theirs = PreviewCapabilityGrant.create!(
        user: stranger, chat_session: chat, repository: repository, preview_panel_id: panel.id, viewer_id: viewer_id,
        capability: "clipboard_write", scope_key: "x", duration: "session", expires_at: 1.hour.from_now
      )

      delete "#{base}/sessions/#{viewer_id}"

      expect(theirs.reload.revoked_at).to be_nil
    end
  end

  describe "fetch" do
    it "is denied until a grant exists, and does not contact the network" do
      brokered_fetch

      expect(response).to have_http_status(:forbidden)
      expect(JSON.parse(response.body).dig("error", "code")).to eq("not_granted")
      expect(a_request(:any, /example\.com/)).not_to have_been_made
    end

    it "performs the request without Syrus credentials once granted" do
      stub = stub_request(:get, "https://api.example.com/items").to_return(status: 200, body: "[1]", headers: { "Content-Type" => "application/json", "Set-Cookie" => "x=1" })
      grant("network", "session", url: "https://api.example.com/items", method: "GET")
      expect(response).to have_http_status(:created)

      brokered_fetch(headers: { "Cookie" => "_syrus_session=1", "Authorization" => "Bearer t" })

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(Base64.strict_decode64(body["body"])).to eq("[1]")
      expect(body["headers"].keys).to eq([ "content-type" ])
      expect(stub).to have_been_requested
      expect(a_request(:get, "https://api.example.com/items").with { |r| r.headers.keys.map(&:downcase).exclude?("cookie") && r.headers.keys.map(&:downcase).exclude?("authorization") }).to have_been_made
    end

    it "spends a once-grant on first use and refuses the replay" do
      stub_request(:get, "https://api.example.com/items").to_return(status: 200, body: "ok")
      grant("network", "once", url: "https://api.example.com/items", method: "GET")

      brokered_fetch
      expect(response).to have_http_status(:ok)
      brokered_fetch
      expect(response).to have_http_status(:forbidden)
    end

    it "does not stretch a grant to another method, origin or path-escaping trick" do
      grant("network", "session", url: "https://api.example.com/items", method: "GET")

      brokered_fetch(method: "POST")
      expect(response).to have_http_status(:forbidden)
      brokered_fetch(url: "https://evil.example.com/items")
      expect(response).to have_http_status(:forbidden)
      brokered_fetch(url: "https://api.example.com@evil.example.com/items")
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "refuses to broker forbidden destinations even when the page names them" do
      [ "http://127.0.0.1:3000/api/v1/app/chats", "http://169.254.169.254/latest/meta-data", "file:///etc/passwd", "http://localhost/" ].each do |url|
        grant("network", "session", url: url, method: "GET")
        expect(response).to have_http_status(:unprocessable_content), url
        brokered_fetch(url: url)
        expect(response).to have_http_status(:unprocessable_content), url
      end
    end

    it "refuses capabilities that are not brokered by the server" do
      grant("clipboard_read", "session")
      post "#{base}/fetch", params: { token: token, capability: "clipboard_read" }

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "surfaces broker failures as errors, not as the upstream response" do
      grant("network", "session", url: "https://api.example.com/items", method: "GET")
      stub_request(:get, "https://api.example.com/items").to_return(status: 302, headers: { "Location" => "http://169.254.169.254/" })

      brokered_fetch

      expect(response).to have_http_status(:bad_gateway)
      expect(JSON.parse(response.body).dig("error", "code")).to eq("forbidden_network")
    end
  end

  describe "token binding" do
    it "rejects forged tokens, tokens for static mode and tokens for panels the user cannot see" do
      post "#{base}/check", params: { token: "forged", capability: "camera" }
      expect(response).to have_http_status(:forbidden)

      static = PreviewPanel::AccessToken.issue(panel, mode: "static", viewer_id: viewer_id)
      expect {
        post "#{base}/grants", params: { token: static, capability: "camera", duration: "session" }
      }.not_to change(PreviewCapabilityGrant, :count)
      expect(response).to have_http_status(:forbidden)
      expect(JSON.parse(response.body).dig("error", "code")).to eq("static_mode")

      stranger_chat = ChatSession.create!(user: Factories.user(email_address: "other@example.com"))
      foreign = PreviewPanel.create!(chat_session: stranger_chat, title: "Private")
      foreign_token = PreviewPanel::AccessToken.issue(foreign, mode: "interactive", viewer_id: viewer_id)
      post "#{base}/grants", params: { token: foreign_token, capability: "camera", duration: "always" }
      expect(response).to have_http_status(:not_found)
    end

    it "does not honor a session grant under a different viewer's token" do
      grant("clipboard_read", "session")
      other = PreviewSession::TokenMinter.issue(user: user, panel: panel, version: panel.current_version, mode: "interactive", viewer_id: SecureRandom.hex(8))

      post "#{base}/check", params: { token: other, capability: "clipboard_read" }

      expect(JSON.parse(response.body)["allowed"]).to be(false)
    end
  end

  describe "check / use" do
    it "reports standing grants without consuming a once-grant" do
      grant("download", "once")

      post "#{base}/check", params: { token: token, capability: "download" }
      expect(JSON.parse(response.body)["allowed"]).to be(false)

      post "#{base}/use", params: { token: token, capability: "download" }
      expect(response).to have_http_status(:ok)
      post "#{base}/use", params: { token: token, capability: "download" }
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "device and asset grants widen only the next token" do
    it "mints a token with the Permissions-Policy feature only after a standing grant" do
      expect(PreviewPanel::AccessToken.devices_for(token)).to be_empty

      grant("camera", "once")
      expect(PreviewPanel::AccessToken.devices_for(PreviewSession::TokenMinter.issue(user: user, panel: panel, version: panel.current_version, mode: "interactive", viewer_id: viewer_id))).to be_empty

      grant("camera", "session")
      widened = PreviewSession::TokenMinter.issue(user: user, panel: panel, version: panel.current_version, mode: "interactive", viewer_id: viewer_id)
      expect(PreviewPanel::AccessToken.devices_for(widened)).to eq([ "camera" ])
    end

    it "never widens a static token" do
      grant("camera", "session")

      static = PreviewSession::TokenMinter.issue(user: user, panel: panel, version: panel.current_version, mode: "static", viewer_id: viewer_id)

      expect(PreviewPanel::AccessToken.devices_for(static)).to be_empty
      expect(PreviewPanel::AccessToken.viewer_id_for(static)).to be_nil
    end
  end

  describe "revocation" do
    it "lists and revokes only the caller's always-grants" do
      grant("clipboard_write", "always")
      id = JSON.parse(response.body)["grant_id"]

      get "#{base}/grants"
      expect(JSON.parse(response.body)["grants"].map { |g| g["id"] }).to eq([ id ])

      delete "#{base}/grants/#{id}"
      expect(response).to have_http_status(:no_content)
      get "#{base}/grants"
      expect(JSON.parse(response.body)["grants"]).to be_empty
    end
  end
end
