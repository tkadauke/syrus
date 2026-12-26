require "rails_helper"

RSpec.describe "API: concurrent passkey identity confirmation", type: :request, ci_only: true do
  self.use_transactional_tests = false

  it "allows exactly one request to claim a sudo challenge" do
    user = Factories.user(email_address: "passkey-race-#{SecureRandom.hex(6)}@example.com", password: "supersecret")
    token = user.generate_api_token!
    passkey = user.passkeys.create!(external_id: "security-key-#{SecureRandom.hex(6)}", public_key: "public-key", sign_count: 0)
    challenge = PasskeyChallenge.create_for!(type: "sudo", challenge: "single-use-challenge-#{SecureRandom.hex(6)}", user:)
    responses = Queue.new
    verification_barrier = ConcurrentWriterHelper::Barrier.new(callers: 2, timeout: 0.2)
    credential = instance_double(
      WebAuthn::PublicKeyCredentialWithAssertion,
      id: passkey.external_id,
      sign_count: 0,
      verify: true
    )
    allow(WebAuthn::Credential).to receive(:from_get) do
      verification_barrier.wait(:after_challenge_lookup)
      credential
    end

    request = lambda do |_barrier|
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.post(
        "/api/v1/app/account_security/confirm_passkey",
        params: { challenge: challenge.challenge, credential: { id: passkey.external_id } },
        headers: { "Authorization" => "Bearer #{token}" },
        as: :json
      )
      responses << [ session.response.status, JSON.parse(session.response.body) ]
    end
    cleanup = lambda do
      complete_memory_offboarding!(user) if User.exists?(user.id)
    end

    run_concurrent_writers([ request, request ], cleanup:) do
      results = 2.times.map { responses.pop }

      expect(results.map(&:first).sort).to eq([ 200, 422 ])
      expect(results.count { |_status, body| body["sudo_mode"] == true }).to eq(1)
      expect(results.count { |_status, body| body.dig("error", "code") == "invalid_credential" }).to eq(1)
      expect(PasskeyChallenge.exists?(challenge.id)).to be(false)
    end
  end
end
