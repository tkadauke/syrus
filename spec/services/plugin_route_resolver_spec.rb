require "rails_helper"

RSpec.describe PluginRouteResolver do
  def register_plugin(name, routes)
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: name,
      version: "0.1.0",
      routes: routes,
      provides: {}
    )
  end

  after { Syrus::PluginRegistry.reset! }

  describe ".find / .match?" do
    it "finds a plugin-declared API route matching verb, path shape, and controller prefix" do
      register_plugin("widgets", [
        { verb: "GET", path: "/api/v1/app/admin/widgets/:id", controller: "api/v1/app/admin/widgets#show" }
      ])
      request = ActionDispatch::Request.new(Rack::MockRequest.env_for("/api/v1/app/admin/widgets/42", method: "GET"))

      route = described_class.find(request, controller_prefix: "api/v1/app/")

      expect(route).not_to be_nil
      expect(route.controller).to eq("api/v1/app/admin/widgets#show")
      expect(route.params).to eq(id: "42")
      expect(described_class.match?(request, controller_prefix: "api/v1/app/")).to be true
    end

    it "does not match a route outside the given controller prefix" do
      register_plugin("widgets", [
        { verb: "GET", path: "/api/v1/admin/widgets/:id", controller: "api/v1/admin/widgets#show" }
      ])
      request = ActionDispatch::Request.new(Rack::MockRequest.env_for("/api/v1/admin/widgets/42", method: "GET"))

      expect(described_class.match?(request, controller_prefix: "api/v1/app/")).to be false
    end

    it "does not match when the HTTP verb differs" do
      register_plugin("widgets", [
        { verb: "GET", path: "/api/v1/app/widgets", controller: "api/v1/app/widgets#index" }
      ])
      request = ActionDispatch::Request.new(Rack::MockRequest.env_for("/api/v1/app/widgets", method: "POST"))

      expect(described_class.match?(request, controller_prefix: "api/v1/app/")).to be false
    end

    it "does not match routes from disabled plugins" do
      register_plugin("disabled_widgets", [
        { verb: "GET", path: "/api/v1/app/disabled_widgets", controller: "api/v1/app/disabled_widgets#index" }
      ])
      PluginRecord.find_by!(name: "disabled_widgets").update!(enabled: false)
      request = ActionDispatch::Request.new(Rack::MockRequest.env_for("/api/v1/app/disabled_widgets", method: "GET"))

      expect(described_class.match?(request, controller_prefix: "api/v1/app/")).to be false
    end

    it "does not match routes from unhealthy plugins" do
      register_plugin("unhealthy_widgets", [
        { verb: "GET", path: "/api/v1/app/unhealthy_widgets", controller: "api/v1/app/unhealthy_widgets#index" }
      ])
      request = ActionDispatch::Request.new(Rack::MockRequest.env_for("/api/v1/app/unhealthy_widgets", method: "GET"))
      health = Syrus::PluginRegistry.health
      allow(Syrus::PluginRegistry).to receive(:health).and_return(health)
      allow(health).to receive(:healthy?).and_call_original
      allow(health).to receive(:healthy?).with("unhealthy_widgets").and_return(false)
      Syrus::PluginRegistry.bump_generation!

      expect(described_class.match?(request, controller_prefix: "api/v1/app/")).to be false
      expect(described_class.declared_api_route?(request, controller_prefix: "api/v1/app/")).to be true
    end

    it "recognizes declared disabled API routes for wildcard routing" do
      register_plugin("disabled_widgets", [
        { verb: "GET", path: "/api/v1/app/disabled_widgets", controller: "api/v1/app/disabled_widgets#index" }
      ])
      PluginRecord.find_by!(name: "disabled_widgets").update!(enabled: false)
      request = ActionDispatch::Request.new(Rack::MockRequest.env_for("/api/v1/app/disabled_widgets", method: "GET"))

      expect(described_class.declared_api_route?(request, controller_prefix: "api/v1/app/")).to be true
    end

    it "reuses the route table until the plugin registry generation changes" do
      register_plugin("widgets", [
        { verb: "GET", path: "/api/v1/app/widgets", controller: "api/v1/app/widgets#index" }
      ])
      request = ActionDispatch::Request.new(Rack::MockRequest.env_for("/api/v1/app/widgets", method: "GET"))
      expect(described_class.match?(request, controller_prefix: "api/v1/app/")).to be(true)
      # Simulate a change before the registry publishes the next generation.
      # update_all runs no commit callback, so the registry reads this write
      # the way it reads another process's: once its record snapshot expires.
      PluginRecord.where(name: "widgets").update_all(enabled: false)
      Syrus::PluginRegistry.expire_plugin_records!

      expect(described_class.match?(request, controller_prefix: "api/v1/app/")).to be(true)

      Syrus::PluginRegistry.bump_generation!
      expect(described_class.match?(request, controller_prefix: "api/v1/app/")).to be(false)
    end
  end
end
