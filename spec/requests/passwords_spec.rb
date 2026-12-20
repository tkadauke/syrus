require "rails_helper"

RSpec.describe "Password resets", type: :request do
  it "queues reset instructions with the persisted recipient locale" do
    Factories.user(email_address: "operator@example.com", locale: "de")

    expect {
      post passwords_path, params: { email_address: "operator@example.com" }
    }.to have_enqueued_mail(PasswordsMailer, :reset)

    I18n.with_locale(:la) { perform_enqueued_jobs }

    expect(ActionMailer::Base.deliveries.last.subject).to eq("Passwort zurücksetzen")
  end

  it "rejects a blank password without destroying sessions or consuming the reset token" do
    user = Factories.user(password: "oldsecret")
    session = user.sessions.create!
    token = user.password_reset_token

    patch password_path(token), params: { password: "", password_confirmation: "" }

    expect(response).to redirect_to(edit_password_path(token))
    expect(user.sessions.reload).to contain_exactly(session)
    expect(User.authenticate_by(email_address: user.email_address, password: "oldsecret")).to eq(user)
    expect(User.find_by_password_reset_token!(token)).to eq(user)
  end

  it "refuses a token already consumed through the API route" do
    user = Factories.user(password: "oldsecret")
    token = user.password_reset_token

    patch "/api/v1/app/auth/passwords/#{token}", params: {
      password: "api-secret",
      password_confirmation: "api-secret"
    }, as: :json
    expect(response).to have_http_status(:ok)

    patch password_path(token), params: {
      password: "html-secret",
      password_confirmation: "html-secret"
    }

    expect(response).to redirect_to(new_password_path)
    expect(User.authenticate_by(email_address: user.email_address, password: "api-secret")).to eq(user)
  end

  it "lets exactly one of two concurrent HTML updates consume the token" do
    user = Factories.user(password: "oldsecret")
    token = user.password_reset_token
    sessions = 2.times.map { ActionDispatch::Integration::Session.new(Rails.application) }

    level = ActiveSupport::IsolatedExecutionState.isolation_level
    ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
    allow_any_instance_of(User).to receive(:with_lock).and_wrap_original do |original, *args, &block|
      Fiber.yield(:resolved)
      original.call(*args, &block)
    end

    resets = sessions.each_with_index.map do |session, index|
      Fiber.new do
        session.patch password_path(token), params: {
          password: "newsecret-#{index}",
          password_confirmation: "newsecret-#{index}"
        }
      end
    end

    expect(resets.map(&:resume)).to eq([ :resolved, :resolved ])
    resets.each(&:resume)

    expect(sessions.map { |session| session.response.redirect_url }).to contain_exactly(
      new_session_url,
      new_password_url
    )
    winners = 2.times.count do |index|
      User.authenticate_by(email_address: user.email_address, password: "newsecret-#{index}")
    end
    expect(winners).to eq(1)
  ensure
    ActiveSupport::IsolatedExecutionState.isolation_level = level
  end
end
