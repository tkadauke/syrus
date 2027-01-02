module Api
  module V1
    module App
      class MonitorActionsController < MonitorsApiController
        wrap_parameters false

        def preview
          raise ::Monitors::ActionProvider::Stale unless body["account"] == actor.id
          return render json: {} if body["key"] == "new_monitor" && body["target"].nil?

          ::Monitors::ActionProvider.checked(actor, body) do |choice|
            render json: choice
          end
        end
      end
    end
  end
end
