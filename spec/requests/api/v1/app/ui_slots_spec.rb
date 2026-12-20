require "rails_helper"

RSpec.describe "App API generic UI slots", type: :request do
  let(:viewer) { Factories.user }
  let(:profile_user) { Factories.user }

  before { sign_in_as(viewer) }

  it "authorizes and resolves profile.detail with profile user and viewer context" do
    expect(App::UiSlotsPayload).to receive(:panels_for).with(
      slot: "profile.detail",
      context: { profile_user: profile_user, user: viewer }
    ).and_return([])

    get "/api/v1/app/ui_slots/profile/#{profile_user.id}"

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)).to include("panels" => [])
  end

  it "resolves instance.detail with a generic descriptor and viewer" do
    expect(App::UiSlotsPayload).to receive(:panels_for) do |slot:, context:|
      expect(slot).to eq("instance.detail")
      expect(context[:user]).to eq(viewer)
      expect(context[:instance]).to include(name: "Syrus", revision: kind_of(String))
      []
    end

    get "/api/v1/app/ui_slots/instance"

    expect(response).to have_http_status(:ok)
  end

  it "does not resolve a missing profile" do
    get "/api/v1/app/ui_slots/profile/999999"
    expect(response).to have_http_status(:not_found)
  end
end
