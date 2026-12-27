module Api
  module V1
    module App
      module Admin
        class InvariantViolationsController < Syrus::Host::AppAdminController
          def index
            return render json: { error: "syrus_dev_plugin_disabled" }, status: :not_found unless SyrusDev.enabled?

            render json: ::SyrusDev::InvariantViolationsPayload.new.as_json
          end
        end
      end
    end
  end
end
