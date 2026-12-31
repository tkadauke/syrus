require "rails_helper"

RSpec.describe "App API generic UI slots", type: :request do
  let_it_be(:viewer) { Factories.user }
  let_it_be(:profile_user) { Factories.user }

  before do
    sign_in_as(viewer)
    provider = Class.new do
      include Syrus::Plugin::UiSlot

      def self.ui_slots(slot:, context:)
        props = { viewer_id: context.fetch(:user).id, profile_id: context[:profile_user]&.id, instance: context[:instance] }
        [ { id: slot, component: "ContextPanel", props: props } ]
      end
    end
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false,
      requires_syrus: nil, name: "context_panel", version: "1.0.0", provides: { ui_slot: provider })
  end

  after { Syrus::PluginRegistry.reset! }

  it "authorizes and resolves profile.detail with profile user and viewer context" do
    get "/api/v1/app/ui_slots/profile/#{profile_user.id}"

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body).fetch("panels")).to include(
      include("id" => "profile.detail", "props" => include("profile_id" => profile_user.id, "viewer_id" => viewer.id))
    )
  end

  it "resolves instance.detail with a generic descriptor and viewer" do
    get "/api/v1/app/ui_slots/instance"

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body).fetch("panels")).to include(
      include("id" => "instance.detail", "props" => include(
        "viewer_id" => viewer.id, "instance" => include("name" => "Syrus", "revision" => kind_of(String))
      ))
    )
  end

  it "does not resolve a missing profile" do
    get "/api/v1/app/ui_slots/profile/999999"
    expect(response).to have_http_status(:not_found)
  end
end
