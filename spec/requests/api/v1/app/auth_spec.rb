require "rails_helper"

RSpec.describe "API: /api/v1/app/auth", type: :request do
  def parse_body = JSON.parse(response.body)

  it "signs in incomplete first-run users and sends them to onboarding" do
    user = Factories.user(email_address: "operator@example.com", password: "supersecret")

    expect {
      post "/api/v1/app/auth/session", params: {
        email_address: "operator@example.com",
        password: "supersecret"
      }, as: :json
    }.to change { user.sessions.count }.by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body["redirect_to"]).to eq(onboarding_path)
  end

  it "signs in completed users with the normal default route" do
    user = Factories.user(email_address: "operator@example.com", password: "supersecret")
    repository = Factories.repository(user: user)
    Factories.epic(user: user, repository: repository, state: "done")

    post "/api/v1/app/auth/session", params: {
      email_address: "operator@example.com",
      password: "supersecret"
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body["redirect_to"]).to eq(root_path)
  end

  it "reconciles a supported explicit public locale only after successful sign-in" do
    user = Factories.user(email_address: "operator@example.com", password: "supersecret", locale: "en")

    post "/api/v1/app/auth/session", params: {
      email_address: "operator@example.com", password: "wrong", locale: "de"
    }, as: :json
    expect(user.reload.locale).to eq("en")

    post "/api/v1/app/auth/session", params: {
      email_address: "operator@example.com", password: "supersecret", locale: "de"
    }, as: :json
    expect(response).to have_http_status(:ok)
    expect(user.reload.locale).to eq("de")
  end

  it "ignores unsupported public locales at sign-in" do
    user = Factories.user(email_address: "operator@example.com", password: "supersecret", locale: "la")

    post "/api/v1/app/auth/session", params: {
      email_address: "operator@example.com", password: "supersecret", locale: "not-a-locale"
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(user.reload.locale).to eq("la")
  end

  it "rejects invalid sign-in credentials as JSON" do
    Factories.user(email_address: "operator@example.com", password: "supersecret")

    post "/api/v1/app/auth/session", params: {
      email_address: "operator@example.com",
      password: "wrong"
    }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_credentials")
  end

  it "destroys a cookie-authenticated session through the JSON endpoint" do
    user = Factories.user(email_address: "operator@example.com", password: "supersecret")
    sign_in_as(user)

    expect {
      delete "/api/v1/app/auth/session", as: :json
    }.to change { user.sessions.count }.by(-1)

    expect(response).to have_http_status(:ok)
    expect(parse_body["redirect_to"]).to eq(new_session_path)

    get "/api/v1/app/dashboard", as: :json
    expect(response).to have_http_status(:unauthorized)
  end

  it "rejects bearer-token sign-out because tokens are not browser sessions" do
    user = Factories.user
    user.update!(api_token: "syrus_cli_token")

    delete "/api/v1/app/auth/session",
      headers: { "Authorization" => "Bearer syrus_cli_token" },
      as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("token_session_not_destroyable")
    expect(user.reload.api_token).to eq("syrus_cli_token")
  end

  it "describes open sign-up state" do
    get "/api/v1/app/auth/signup"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "allowed" => true,
      "first_signup" => true,
      "invitation" => nil
    )
  end

  it "exposes public auth state for first account setup without private data" do
    get "/api/v1/app/auth/status"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to eq(
      "v" => 1,
      "authenticated" => false,
      "first_signup" => true,
      "signups_open" => false,
      "valid_invitation" => false,
      "sign_in_providers" => [],
      "cta" => {
        "kind" => "create_first_account",
        "label" => "Create first account",
        "href" => "/users/new"
      }
    )
  end

  it "exposes public auth state for open signups" do
    Factories.user
    AppSetting.current.update!(signups_open: true)

    get "/api/v1/app/auth/status"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "authenticated" => false,
      "first_signup" => false,
      "signups_open" => true,
      "valid_invitation" => false,
      "cta" => {
        "kind" => "sign_up",
        "label" => "Create account",
        "href" => "/users/new"
      }
    )
  end

  it "exposes public auth state for invite-only instances without user data" do
    user = Factories.user(email_address: "operator@example.com")
    Invitation.create!(invited_by: user, email_address: "guest@example.com")

    get "/api/v1/app/auth/status"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "authenticated" => false,
      "first_signup" => false,
      "signups_open" => false,
      "valid_invitation" => false,
      "cta" => {
        "kind" => "sign_in",
        "label" => "Sign in",
        "href" => "/session/new"
      }
    )
    expect(response.body).not_to include("operator@example.com")
    expect(response.body).not_to include("guest@example.com")
  end

  it "exposes public auth state for valid invitation links without invitation metadata" do
    admin = Factories.user(email_address: "operator@example.com")
    invitation = Invitation.create!(invited_by: admin, email_address: "guest@example.com")

    get "/api/v1/app/auth/status", params: { token: invitation.token }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "authenticated" => false,
      "first_signup" => false,
      "signups_open" => false,
      "valid_invitation" => true,
      "cta" => {
        "kind" => "accept_invitation",
        "label" => "Accept invitation",
        "href" => "/users/new?token=#{invitation.token}"
      }
    )
    expect(response.body).not_to include("operator@example.com")
    expect(response.body).not_to include("guest@example.com")
  end

  it "exposes authenticated public auth state without user metadata" do
    user = Factories.user(email_address: "operator@example.com")
    sign_in_as(user)

    get "/api/v1/app/auth/status"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "authenticated" => true,
      "cta" => {
        "kind" => "dashboard",
        "label" => "Open dashboard",
        "href" => "/dashboard/jobs?view=list"
      }
    )
    expect(response.body).not_to include("operator@example.com")
  end

  it "creates the first user through JSON sign-up" do
    expect {
      post "/api/v1/app/auth/users", params: {
        user: {
          email_address: "new@example.com",
          password: "supersecret",
          password_confirmation: "supersecret"
        }
      }, as: :json
    }.to change(User, :count).by(1)

    expect(response).to have_http_status(:created)
    expect(User.last).to be_admin
    expect(User.last.sessions.count).to eq(1)
    expect(parse_body["redirect_to"]).to eq(onboarding_path)
  end

  it "creates a user with the explicit public locale" do
    post "/api/v1/app/auth/users", params: {
      user: {
        email_address: "latin@example.com",
        password: "supersecret",
        password_confirmation: "supersecret",
        locale: "la"
      }
    }, as: :json

    expect(response).to have_http_status(:created)
    expect(User.last.locale).to eq("la")
  end

  it "ignores an unsupported public locale at sign-up" do
    post "/api/v1/app/auth/users", params: {
      user: {
        email_address: "unsupported-locale@example.com",
        password: "supersecret",
        password_confirmation: "supersecret",
        locale: "not-a-locale"
      }
    }, as: :json

    expect(response).to have_http_status(:created)
    expect(User.last.locale).to eq("en")
  end

  it "creates an invited user through JSON sign-up" do
    admin = Factories.user
    invitation = Invitation.create!(invited_by: admin, email_address: "guest@example.com")

    expect {
      post "/api/v1/app/auth/users", params: {
        user: {
          email_address: "guest@example.com",
          password: "supersecret",
          password_confirmation: "supersecret",
          invitation_token: invitation.token
        }
      }, as: :json
    }.to change(User, :count).by(1)

    expect(response).to have_http_status(:created)
    expect(parse_body["redirect_to"]).to eq(onboarding_path)
    expect(invitation.reload).to be_accepted
  end

  it "rejects a duplicate normalized email address" do
    Factories.user(email_address: "existing@example.com")
    AppSetting.current.update!(signups_open: true)

    expect {
      post "/api/v1/app/auth/users", params: {
        user: {
          email_address: " EXISTING@EXAMPLE.COM ",
          password: "supersecret",
          password_confirmation: "supersecret"
        }
      }, as: :json
    }.not_to change(User, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(parse_body.dig("error", "message")).to include(User.human_attribute_name(:email_address), I18n.t("errors.messages.taken"))
  end

  it "rejects a blank email address" do
    post "/api/v1/app/auth/users", params: {
      user: {
        email_address: "   ",
        password: "supersecret",
        password_confirmation: "supersecret"
      }
    }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(parse_body.dig("error", "message")).to include(User.human_attribute_name(:email_address), I18n.t("errors.messages.blank"))
  end

  it "rejects a malformed email address" do
    post "/api/v1/app/auth/users", params: {
      user: {
        email_address: "not-an-email",
        password: "supersecret",
        password_confirmation: "supersecret"
      }
    }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(parse_body.dig("error", "message")).to include(User.human_attribute_name(:email_address), I18n.t("errors.messages.invalid"))
  end

  it "blocks closed sign-up without an invitation" do
    Factories.user

    post "/api/v1/app/auth/users", params: {
      user: {
        email_address: "blocked@example.com",
        password: "supersecret",
        password_confirmation: "supersecret"
      }
    }, as: :json

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("signup_closed")
  end

  it "sends password reset instructions without exposing account existence" do
    Factories.user(email_address: "operator@example.com", locale: "de")

    expect {
      post "/api/v1/app/auth/passwords", params: {
        email_address: "operator@example.com"
      }, as: :json
    }.to have_enqueued_mail(PasswordsMailer, :reset)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq(I18n.t("api.auth.password_reset_sent"))

    I18n.with_locale(:la) { perform_enqueued_jobs }
    expect(ActionMailer::Base.deliveries.last.subject).to eq(I18n.t("passwords_mailer.reset.subject", locale: :de))
  end

  it "validates a reset token without consuming it and permits repeated checks" do
    user = Factories.user
    token = user.password_reset_token

    2.times do
      get "/api/v1/app/auth/passwords/#{token}", as: :json
      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("usable" => true)
    end

    expect(User.find_by_password_reset_token!(token)).to eq(user)
  end

  it "rejects expired, already-used, empty, malformed, very long, and Unicode reset tokens" do
    user = Factories.user(password: "oldsecret")
    expired_token = travel_to(16.minutes.ago) { user.password_reset_token }
    used_token = user.password_reset_token
    user.update!(password: "changedsecret", password_confirmation: "changedsecret")

    [expired_token, used_token, "not-a-token", "x" * 10_000, "期限切れ🔑"].each do |token|
      get "/api/v1/app/auth/passwords/#{ERB::Util.url_encode(token)}", as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("invalid_token")
    end

    get "/api/v1/app/auth/passwords/", as: :json
    expect(response).to have_http_status(:not_found)
  end

  it "updates a password with a valid reset token" do
    user = Factories.user(password: "oldsecret")
    user.sessions.create!
    user.generate_api_token!
    named = user.user_api_tokens.build(name: "Laptop").issue!
    token = user.password_reset_token
    allow(ActionCable.server).to receive(:broadcast).and_call_original

    patch "/api/v1/app/auth/passwords/#{token}", params: {
      password: "newsecret",
      password_confirmation: "newsecret"
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(User.authenticate_by(email_address: user.email_address, password: "newsecret")).to eq(user)
    expect(user.sessions.reload).to be_empty
    expect(user.reload.api_token).to be_nil
    expect(User.authenticate_api_token(named)).to be_nil
    expect(ActionCable.server).to have_received(:broadcast).with(
      "action_cable/#{user.to_gid_param}", hash_including(type: "disconnect", reconnect: false)
    ).at_least(:once)
  end

  it "succeeds and fences old realtime credentials when eager disconnect fails" do
    user = Factories.user(password: "oldsecret")
    token = user.password_reset_token
    api_token = user.generate_api_token!
    env = Rack::MockRequest.env_for("/cable", "HTTP_AUTHORIZATION" => "Bearer #{api_token}")
    cable_connection = ApplicationCable::Connection.new(ActionCable.server, Rails.application.env_config.merge(env))
    cable_connection.connect
    expect(cable_connection.credentials_current?).to be(true)
    allow(ActionCable.server).to receive(:broadcast).and_call_original
    allow(ActionCable.server).to receive(:broadcast).with("action_cable/#{user.to_gid_param}", any_args)
      .and_raise("remote disconnect unavailable")

    patch "/api/v1/app/auth/passwords/#{token}", params: {
      password: "newsecret",
      password_confirmation: "newsecret"
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(ActionCable.server).to have_received(:broadcast).with("action_cable/#{user.to_gid_param}", any_args).at_least(:once)
    expect(cable_connection.credentials_current?).to be(false)
    expect(User.authenticate_by(email_address: user.email_address, password: "newsecret")).to eq(user)
  ensure
    cable_connection&.disconnect
  end

  it "lets only the lock winner use a concurrently presented token" do
    user = Factories.user(password: "oldsecret")
    token = user.password_reset_token
    # Pause only after this token resolves, before the caller can lock the row.
    competing_reset = false
    allow(User).to receive(:find_by_password_reset_token!).and_wrap_original do |lookup, presented_token|
      resolved = lookup.call(presented_token)
      if presented_token == token && !competing_reset
        competing_reset = true
        winner = PasswordResets::Consumer.call(token:, password_params: {
          password: "winnersecret", password_confirmation: "winnersecret"
        })
        expect(winner).to be_success
      end
      resolved
    end

    patch "/api/v1/app/auth/passwords/#{token}", params: {
      password: "newsecret",
      password_confirmation: "newsecret"
    }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_token")
    expect(User.authenticate_by(email_address: user.email_address, password: "winnersecret")).to eq(user)
  end

  it "rejects a blank password without destroying sessions or consuming the reset token" do
    user = Factories.user(password: "oldsecret")
    session = user.sessions.create!
    token = user.password_reset_token

    patch "/api/v1/app/auth/passwords/#{token}", params: {
      password: "",
      password_confirmation: ""
    }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(user.sessions.reload).to contain_exactly(session)
    expect(User.authenticate_by(email_address: user.email_address, password: "oldsecret")).to eq(user)
    expect(User.find_by_password_reset_token!(token)).to eq(user)
  end
end
