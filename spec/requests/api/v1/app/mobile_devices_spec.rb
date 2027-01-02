require "rails_helper"

RSpec.describe "API: /api/v1/app/mobile_devices", type: :request do
  let(:user) { Factories.user(email_address: "op@example.com", password: "supersecret") }
  let(:token) { "cd" * 32 }

  before do
    user
    post "/api/v1/app/auth/session", params: { email_address: "op@example.com", password: "supersecret" }, as: :json
  end

  it "registers a device against the current session and is idempotent" do
    params = { token: token.upcase, bundle_id: "dev.syrus.app", apns_environment: "sandbox", device_name: "Phone" }
    expect { post "/api/v1/app/mobile_devices", params: params, as: :json }.to change(MobileDevice, :count).by(1)
    expect(response).to have_http_status(:created)
    device = MobileDevice.last
    expect(device.token).to eq(token)
    expect(device.user).to eq(user)
    expect(device.session).to eq(user.sessions.last)

    expect { post "/api/v1/app/mobile_devices", params: params, as: :json }.not_to change(MobileDevice, :count)
  end

  it "rejects invalid tokens and missing tokens" do
    post "/api/v1/app/mobile_devices", params: { token: "zzz", bundle_id: "dev.syrus.app" }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    post "/api/v1/app/mobile_devices", params: { bundle_id: "dev.syrus.app" }, as: :json
    expect(response).to have_http_status(:bad_request)
  end

  it "unregisters only the caller's own token" do
    MobileDevice.register!(user: user, session: nil, attributes: { token: token, bundle_id: "b" })
    other = MobileDevice.register!(user: Factories.user, session: nil, attributes: { token: "ef" * 32, bundle_id: "b" })

    delete "/api/v1/app/mobile_devices/unregister", params: { token: "ef" * 32 }, as: :json
    expect(other.reload).to be_present
    delete "/api/v1/app/mobile_devices/unregister", params: { token: token }, as: :json
    expect(response).to have_http_status(:no_content)
    expect(MobileDevice.where(token: token)).to be_empty
  end

  it "requires authentication" do
    delete "/api/v1/app/auth/session"
    post "/api/v1/app/mobile_devices", params: { token: token, bundle_id: "b" }, as: :json
    expect(response).to have_http_status(:unauthorized)
  end

  it "invalidates the device when the session signs out" do
    post "/api/v1/app/mobile_devices", params: { token: token, bundle_id: "b" }, as: :json
    expect(MobileDevice.where(token: token)).to exist
    delete "/api/v1/app/auth/session"
    expect(MobileDevice.where(token: token)).to be_empty
  end

  describe "diagnostics" do
    it "lists only the caller's devices with masked tokens" do
      post "/api/v1/app/mobile_devices", params: { token: token, bundle_id: "b", apns_environment: "sandbox", app_version: "1.2" }, as: :json
      MobileDevice.register!(user: Factories.user, session: nil, attributes: { token: "ef" * 32, bundle_id: "b" })

      get "/api/v1/app/mobile_devices", as: :json

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["mobile_devices"].size).to eq(1)
      device = body["mobile_devices"].first
      expect(device).to include("apns_environment" => "sandbox", "app_version" => "1.2", "token_suffix" => token.last(6))
      expect(response.body).not_to include(token)
      expect(body).to have_key("apns_configured")
    end
  end

  describe "test_notification" do
    let(:deliveries) { [] }
    let(:configuration) do
      Apns::Configuration.new(team_id: "TEAM123456", key_id: "KEY1234567",
        private_key_pem: OpenSSL::PKey::EC.generate("prime256v1").to_pem)
    end
    let(:responses) { {} }
    let(:transport) do
      lambda do |url:, body:, **|
        destination = URI(url).path.split("/").last
        deliveries << [ destination, JSON.parse(body) ]
        result = responses.fetch(destination, [ 200, "" ])
        raise result if result.is_a?(Exception)

        result
      end
    end

    before do
      @original_client = MobileDevices::PushDelivery.client
      MobileDevices::PushDelivery.client = Apns::Client.new(configuration: configuration, transport: transport)
    end

    after { MobileDevices::PushDelivery.client = @original_client }

    def register(owner, hex)
      MobileDevice.register!(user: owner, session: nil, attributes: { token: hex, bundle_id: "dev.syrus.app" })
    end

    it "sends to the selected installation by revision and rejects a stale choice" do
      device = register(user, token)
      register(user, "ef" * 32)
      post "/api/v1/app/actions/lookup", params: { provider: "core.account", command: "sendTest",
        account: user.id, route: "/profile", selection: [], query: "@#{device.id}" }, as: :json
      choice = response.parsed_body.fetch("rows").first
      params = { device_id: choice.fetch("id"), action_account: user.id, action_revision: choice.fetch("revision") }
      post "/api/v1/app/mobile_devices/test_notification", params:, as: :json
      expect(response).to have_http_status(:ok)
      expect(deliveries.map(&:first)).to eq([ token ])
      device.touch
      expect { post "/api/v1/app/mobile_devices/test_notification", params:, as: :json }.not_to change(deliveries, :size)
      expect(response).to have_http_status(:conflict)
    end

    it "pushes a test payload with a deep link to the caller's devices only" do
      mine = register(user, token)
      register(Factories.user, "ef" * 32)

      expect { post "/api/v1/app/mobile_devices/test_notification", as: :json }.not_to change(Notification, :count)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("delivered" => 1, "target_path" => "/notifications")
      expect(response.parsed_body["results"]).to eq([ { "mobile_device_id" => mine.id, "outcome" => "delivered", "status" => 200, "reason" => nil } ])
      expect(deliveries).to contain_exactly([
        token, include("syrus" => include("kind" => "test", "target_path" => "/notifications"))
      ])
      expect(mine.reload.last_delivered_at).to be_present
    end

    it "can be narrowed to the calling installation's token" do
      register(user, token)
      other = register(user, "ab" * 32)

      post "/api/v1/app/mobile_devices/test_notification", params: { token: "ab" * 32 }, as: :json

      expect(deliveries.map(&:first)).to eq([ other.token ])
    end

    it "disables a rejected token and reports it" do
      device = register(user, token)
      responses[token] = [ 400, { reason: "BadDeviceToken" }.to_json ]

      post "/api/v1/app/mobile_devices/test_notification", as: :json

      expect(response.parsed_body["delivered"]).to eq(0)
      expect(response.parsed_body["results"].first).to include("outcome" => "token_rejected", "reason" => "BadDeviceToken")
      expect(device.reload.disabled_reason).to eq("BadDeviceToken")
    end

    it "reports transport errors and non-fatal APNs failures per device" do
      offline = register(user, token)
      limited = register(user, "ab" * 32)
      responses[token] = Errno::ECONNRESET.new
      responses["ab" * 32] = [ 429, { reason: "TooManyRequests" }.to_json ]

      post "/api/v1/app/mobile_devices/test_notification", as: :json

      expect(response.parsed_body["results"]).to contain_exactly(
        include("mobile_device_id" => offline.id, "outcome" => "error"),
        include("mobile_device_id" => limited.id, "outcome" => "failed", "status" => 429)
      )
    end

    it "explains when APNs is not configured" do
      register(user, token)
      MobileDevices::PushDelivery.client = Apns::Client.new(configuration: Apns::Configuration.from_env({}), transport: transport)

      post "/api/v1/app/mobile_devices/test_notification", as: :json

      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body.dig("error", "code")).to eq("apns_not_configured")
    end

    it "explains when the user has no active device" do
      register(user, token).disable!("Unregistered")

      post "/api/v1/app/mobile_devices/test_notification", as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("error", "code")).to eq("no_registered_device")
    end

    it "requires authentication" do
      delete "/api/v1/app/auth/session"
      post "/api/v1/app/mobile_devices/test_notification", as: :json
      expect(response).to have_http_status(:unauthorized)
    end
  end
end
