require "rails_helper"

RSpec.describe "API: /api/v1/app/account_security", type: :request do
  let(:user) { Factories.user(email_address: "old@example.com", password: "supersecret") }

  def body
    JSON.parse(response.body)
  end

  it "reports the available confirmation methods" do
    user.passkeys.create!(external_id: "security-key", public_key: "public-key")
    user.sign_in_identities.create!(provider: "example", subject: "subject-1")
    provider = Class.new do
      def self.provider_key = "example"
      def self.display_name = "Example"
      def self.available? = true
    end
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:sign_in_provider).and_return([ provider ])
    sign_in_as(user)

    get "/api/v1/app/account_security"

    expect(response).to have_http_status(:ok)
    expect(body).to include("sudo_mode" => true, "password" => true, "passkey" => true)
    expect(body.fetch("sign_in_providers")).to contain_exactly(include("key" => "example", "href" => "/auth/example?sudo=1"))
  end

  it "changes the signed-in user's email during a recent confirmation window" do
    sign_in_as(user)

    patch "/api/v1/app/account_security", params: { email_address: " New@Example.com " }, as: :json

    expect(response).to have_http_status(:ok)
    expect(user.reload.email_address).to eq("new@example.com")
  end

  it "changes the password during a recent confirmation window" do
    sign_in_as(user)

    patch "/api/v1/app/account_security", params: { password: "newsecret", password_confirmation: "newsecret" }, as: :json

    expect(response).to have_http_status(:ok)
    expect(user.reload.authenticate("newsecret")).to eq(user)
  end

  it "rejects email and password changes after the confirmation window expires" do
    sign_in_as(user)
    travel 11.minutes

    patch "/api/v1/app/account_security", params: { email_address: "new@example.com", password: "newsecret", password_confirmation: "newsecret" }, as: :json

    expect(response).to have_http_status(:forbidden)
    expect(body.dig("error", "code")).to eq("sudo_required")
    expect(user.reload.email_address).to eq("old@example.com")
    expect(user.authenticate("supersecret")).to eq(user)
  end

  it "rejects a confirmation window belonging to a different bearer-token user" do
    attacker = Factories.user(email_address: "attacker@example.com", password: "supersecret")
    victim_token = user.generate_api_token!
    sign_in_as(attacker)

    patch "/api/v1/app/account_security",
          params: { email_address: "stolen@example.com", password: "stolensecret", password_confirmation: "stolensecret" },
          headers: { "Authorization" => "Bearer #{victim_token}" },
          as: :json

    expect(response).to have_http_status(:forbidden)
    expect(body.dig("error", "code")).to eq("sudo_required")
    expect(user.reload.email_address).to eq("old@example.com")
    expect(user.authenticate("supersecret")).to eq(user)
  end

  it "refreshes the window with the current password" do
    sign_in_as(user)
    travel 11.minutes

    post "/api/v1/app/account_security/confirm_password", params: { password: "supersecret" }, as: :json
    patch "/api/v1/app/account_security", params: { email_address: "new@example.com" }, as: :json

    expect(response).to have_http_status(:ok)
    expect(user.reload.email_address).to eq("new@example.com")
  end

  it "does not refresh the window with an incorrect password" do
    sign_in_as(user)
    travel 11.minutes

    post "/api/v1/app/account_security/confirm_password", params: { password: "wrong" }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(body.dig("error", "code")).to eq("invalid_password")
  end

  it "refreshes the window with one of the current user's passkeys" do
    passkey = user.passkeys.create!(external_id: "security-key", public_key: "public-key", sign_count: 1)
    credential = instance_double(
      WebAuthn::PublicKeyCredentialWithAssertion,
      id: passkey.external_id,
      sign_count: 2,
      verify: true
    )
    allow(WebAuthn::Credential).to receive(:from_get).and_return(credential)
    sign_in_as(user)
    travel 11.minutes
    challenge = PasskeyChallenge.create_for!(type: "sudo", challenge: "challenge", user: user)

    post "/api/v1/app/account_security/confirm_passkey",
         params: { challenge: challenge.challenge, credential: { id: passkey.external_id } }, as: :json

    expect(response).to have_http_status(:ok)
    expect(body.fetch("sudo_mode")).to be(true)
    expect(passkey.reload.sign_count).to eq(2)
    expect(PasskeyChallenge.exists?(challenge.id)).to be(false)
  end

  it "rejects an expired passkey challenge without refreshing the window" do
    sign_in_as(user)
    travel 11.minutes
    challenge = PasskeyChallenge.create_for!(type: "sudo", challenge: "expired-challenge", user: user, ttl: -1.second)

    post "/api/v1/app/account_security/confirm_passkey",
         params: { challenge: challenge.challenge, credential: { id: "security-key" } }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(body.dig("error", "code")).to eq("invalid_credential")

    get "/api/v1/app/account_security"
    expect(body.fetch("sudo_mode")).to be(false)
  end

  it "rejects another user's passkey challenge without refreshing the window" do
    other_user = Factories.user(email_address: "other@example.com", password: "supersecret")
    sign_in_as(user)
    travel 11.minutes
    challenge = PasskeyChallenge.create_for!(type: "sudo", challenge: "other-user-challenge", user: other_user)

    post "/api/v1/app/account_security/confirm_passkey",
         params: { challenge: challenge.challenge, credential: { id: "security-key" } }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(body.dig("error", "code")).to eq("invalid_credential")

    get "/api/v1/app/account_security"
    expect(body.fetch("sudo_mode")).to be(false)
  end
end
