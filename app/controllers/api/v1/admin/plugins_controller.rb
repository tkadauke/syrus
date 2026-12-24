module Api
  module V1
    module Admin
      class PluginsController < BaseController
        include AdminPluginCascadeActions

        def index
          render json: ::Admin::PluginsPayload.new(query: params[:q]).as_json
        end

        def show_config
          record = find_plugin_record
          manifest = Syrus::PluginRegistry.all_plugins.find { |m| m.name == record.name }
          render json: ::Admin::PluginConfigPayload.new(manifest, record).as_json
        end

        def update_config
          record = find_plugin_record
          manifest = Syrus::PluginRegistry.all_plugins.find { |m| m.name == record.name }
          result = ::Admin::PluginConfigUpdater.new(
            manifest: manifest, record: record, params: (params[:config] || {}).to_unsafe_h,
            actor: current_api_user, source: "api"
          ).call
          unless result.success?
            return render json: {
              error: { code: "validation_failed", message: I18n.t("api.plugins.config_invalid"), issues: result.errors }
            }, status: :unprocessable_content
          end

          render json: ::Admin::PluginConfigPayload.new(manifest, record).as_json
        end

        private

        def find_plugin_record
          PluginRecord.find_by!(name: params[:name])
        end
      end
    end
  end
end
