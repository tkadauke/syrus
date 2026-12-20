module Api
  module V1
    module App
      # Generic plugin-panel resolution for host pages whose main payload is
      # owned elsewhere. Core supplies only authorized host context; providers
      # own their data APIs and presentation.
      class UiSlotsController < BaseController
        def profile
          profile_user = User.find(params[:id])
          render json: { panels: ::App::UiSlotsPayload.panels_for(
            slot: "profile.detail",
            context: { profile_user: profile_user, user: Current.user }
          ) }
        end

        def instance
          render json: { panels: ::App::UiSlotsPayload.panels_for(
            slot: "instance.detail",
            context: { instance: instance_descriptor, user: Current.user }
          ) }
        end

        private

        def instance_descriptor
          {
            name: "Syrus",
            version: ENV["SYRUS_VERSION_DESCRIPTION"].present? || ENV["SYRUS_VERSION"].present? ? SyrusVersion.description : nil,
            revision: ENV["GIT_SHA"].presence || "dev",
            built_at: ENV["SYRUS_BUILT_AT"].presence
          }
        end
      end
    end
  end
end
