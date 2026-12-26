module Api
  module V1
    module Public
      # Dispatches only routes whose plugin manifest deliberately targets the
      # public namespace. No session or API-token authentication runs here.
      class PluginRoutesController < BaseController
        include JsonErrorRendering
        include PluginRouteDispatch

        def show
          dispatch_plugin_route_for!(controller_prefix: "api/v1/public/")
        end
      end
    end
  end
end
