require "rails_helper"

RSpec.describe "Locale switching", type: :request do
  def parse_body
    JSON.parse(response.body)
  end

  it "sets I18n.locale from the signed-in user's locale for the duration of the request" do
    user = Factories.user(locale: "de")
    sign_in_as(user)

    get api_v1_app_bootstrap_path

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("current_user", "locale")).to eq("de")

    patch "/api/v1/app/permission_hub_preferences", params: { permission_hub_preferences: { mode: "invalid" } }
    expect(parse_body.dig("error", "message")).to eq(I18n.t!("api.permission_hub_preferences.invalid_mode", locale: :de))
  end

  it "falls back to I18n.default_locale when no user is signed in" do
    get api_v1_app_bootstrap_path

    expect(response).to have_http_status(:ok)
    expect(parse_body["current_user"]).to be_nil

    I18n.with_locale(:de) do
      post session_path, params: { email_address: "missing@example.com", password: "invalid" }
      expect(flash[:alert]).to eq(I18n.t!("sessions.invalid_credentials", locale: I18n.default_locale))
    end
  end

  it "restores the default locale after the request" do
    user = Factories.user(locale: "la")
    sign_in_as(user)

    get api_v1_app_bootstrap_path

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("current_user", "locale")).to eq("la")
    expect(I18n.locale).to eq(I18n.default_locale)
  end
end
