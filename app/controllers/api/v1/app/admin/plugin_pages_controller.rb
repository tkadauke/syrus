module Api
  module V1
    module App
      module Admin
        class PluginPagesController < BaseController
          def index
            settings = ::Admin::SettingsSearchMetadata.new(features: FeaturesController.visible_declarations)
            render json: ::Admin::PluginPagesPayload.new.as_json.merge(settings: settings.as_json)
          end
        end
      end
    end
  end
end
