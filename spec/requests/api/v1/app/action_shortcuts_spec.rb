require "rails_helper"

RSpec.describe "Action shortcut preferences", type: :request do
  let(:user) { Factories.user(global_role: "user") }
  let(:defaults) { { "character" => ">", "enabled" => true } }
  let(:path) { "/api/v1/app/actions/shortcut" }

  def shortcut
    get "/api/v1/app/me"
    response.parsed_body.fetch("current_user").fetch("action_shortcut")
  end

  def save(value, expected: defaults, account: user.id)
    patch path, params: { account:, expected:, shortcut: value }, as: :json
  end

  it "persists the exact character across sessions and retains it while disabled" do
    user.update!(ui_preferences: { "go_to_shortcuts_enabled" => false })
    sign_in_as(user)
    expect(shortcut).to eq(defaults)
    custom = defaults.merge("character" => "Ä")
    save(custom)
    expect(response).to have_http_status(:ok)
    disabled = custom.merge("enabled" => false)
    save(disabled, expected: custom)
    sign_in_as(user)
    expect(shortcut).to eq(disabled)
    save(defaults, expected: disabled)
    expect(shortcut).to eq(defaults)
    expect(user.reload.go_to_shortcuts_enabled?).to be(false)
  end

  it "rejects stale settings and switched accounts" do
    sign_in_as(user)
    custom = defaults.merge("character" => "!")
    save(custom)
    save(defaults)
    expect(response).to have_http_status(:conflict)
    other = Factories.user
    sign_in_as(other)
    save(custom)
    expect(response).to have_http_status(:conflict)
    expect(shortcut).to eq(defaults)
    sign_in_as(user)
    expect(shortcut).to eq(custom)
  end

  it "rejects invalid characters, conflicts and non-boolean switches" do
    sign_in_as(user)
    [ "g", "G", "?", "/", "n", "p", "", " ", "\n", "Dead", "ab", nil ].each do |key|
      save(defaults.merge("character" => key))
      expect(response).to have_http_status(:bad_request)
    end
    save(defaults.merge("enabled" => "false"))
    expect(response).to have_http_status(:bad_request)
    expect(shortcut).to eq(defaults)
  end

  it "requires a signed-in account" do
    save(defaults)
    expect(response).to have_http_status(:unauthorized)
  end
end
