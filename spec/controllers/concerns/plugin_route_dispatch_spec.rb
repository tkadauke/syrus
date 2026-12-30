require "rails_helper"

RSpec.describe PluginRouteDispatch do
  subject(:dispatcher) do
    Class.new(Api::V1::App::PluginRoutesController) do
      attr_reader :rendered_error, :rendered_json, :routed

      def request
        @request ||= ActionDispatch::Request.new(Rack::MockRequest.env_for("/api/v1/app/widgets/42"))
      end

      def dispatch_plugin_route!(route)
        @routed = route
      end

      def render_error(code, message, status:)
        @rendered_error = { code: code, message: message, status: status }
      end

      def render(json:, status:)
        @rendered_json = { json: json, status: status }
      end
    end.new
  end

  before { Syrus::PluginRegistry.reset! }
  after { Syrus::PluginRegistry.reset! }

  def register_route(name, enabled:, namespace: "app")
    Syrus::PluginRegistry.register(
      name: name, version: "0.1.0", default_enabled: enabled, disableable: true, experimental: false,
      requires_syrus: nil, routes: [ { path: "/api/v1/app/widgets/:id", controller: "api/v1/#{namespace}/widgets#show" } ]
    )
    PluginRecord.find_by!(name: name).update!(enabled: enabled)
  end

  it "dispatches the enabled route resolved for the requested API namespace" do
    register_route("admin_widgets", enabled: true, namespace: "admin")
    register_route("disabled_widgets", enabled: false)
    register_route("widgets", enabled: true)

    dispatcher.show

    expect(dispatcher.routed).to have_attributes(plugin_name: "widgets", params: { id: "42" })
    expect(dispatcher.rendered_error).to be_nil
  end

  it "renders the standard disabled response for a disabled plugin route" do
    register_route("widgets", enabled: false)

    dispatcher.show

    expect(dispatcher.rendered_error).to include(code: "plugin_disabled", status: :not_found)
  end

  it "preserves legacy disabled response shapes" do
    register_route("tailscale", enabled: false)

    dispatcher.show

    expect(dispatcher.rendered_json).to eq(json: { error: "tailscale_plugin_disabled" }, status: :not_found)
  end

  it "renders not_found when no enabled or disabled route matches" do
    register_route("admin_widgets", enabled: false, namespace: "admin")

    dispatcher.show

    expect(dispatcher.rendered_error).to include(code: "not_found", status: :not_found)
  end
end
