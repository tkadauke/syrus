require "rails_helper"

# The fixture exhausts whether a valid interactive token captured each
# browser-policy grant and whether that exact grant remains live at serve time.
# Existing middleware examples cover invalid signatures and mismatched panel,
# session, version, and mode bindings; this fixture covers the fixed narrowing
# decision that combines signed upper bounds with mutable authority.
RSpec.describe "ServedPreviewAuthority model conformance" do
  cases = FormalConformance.cases("served_preview_authority")

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }
  let(:viewer_id) { SecureRandom.hex(8) }
  let(:panel) do
    PreviewPanel.create!(chat_session: chat_session, title: "Formal preview", visibility: "private").tap do |created|
      created.create_version!("index.html" => "<h1>preview</h1>")
    end
  end
  let(:middleware) { PreviewProxyMiddleware.new(->(_env) { [ 404, {}, [] ] }) }

  before { allow(User).to receive(:chat_providers).and_return(%w[claude]) }

  def live_grant(capability, scope_key)
    PreviewCapabilityGrant.create!(
      user: user, chat_session: chat_session, repository: repository,
      preview_panel_id: panel.id, viewer_id: viewer_id, capability: capability,
      scope_key: scope_key, duration: "session", expires_at: 1.hour.from_now
    )
  end

  def serve(token)
    session_id = PreviewPanel::AccessToken.session_id_for(token)
    host = "preview-panel-#{panel.id}-#{session_id}.lvh.me"
    env = Rack::MockRequest.env_for("http://#{host}/?token=#{Rack::Utils.escape(token)}")
    env["HTTP_HOST"] = host
    middleware.call(env)
  end

  it "covers every captured/live grant combination" do
    expect(cases.size).to eq(16)
    expect(cases.map { |item| item.slice("token_device", "live_device", "token_asset", "live_asset") }.uniq.size).to eq(16)
  end

  cases.each_with_index do |example, index|
    it "answers fixture case #{index}: #{example}" do
      live_grant("camera", "*") if example.fetch("live_device")
      live_grant("external_asset", "https://cdn.example.com") if example.fetch("live_asset")
      token = PreviewPanel::AccessToken.issue(
        panel, mode: "interactive", viewer_id: viewer_id, user_id: user.id,
        devices: (example.fetch("token_device") ? [ "camera" ] : []),
        asset_origins: (example.fetch("token_asset") ? [ "https://cdn.example.com" ] : [])
      )

      status, headers, = serve(token)

      expect(status).to eq(200)
      expect(headers.fetch("Permissions-Policy").include?("camera=*")).to eq(example.fetch("device"))
      expect(headers.fetch("Content-Security-Policy").include?("https://cdn.example.com")).to eq(example.fetch("asset"))
    end
  end
end
