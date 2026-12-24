module Api
  module V1
    module App
      module Admin
        class PluginsController < BaseController
          include AdminPluginCascadeActions

          def index
            render json: ::Admin::PluginsPayload.new(params: params, user: Current.user).as_json
          end

          def show
            render json: ::Admin::PluginsPayload.new(user: Current.user).show(params[:name])
          end

          def show_config
            record = find_plugin_record
            manifest = Syrus::PluginRegistry.all_plugins.find { |m| m.name == record.name }
            render json: ::Admin::PluginConfigPayload.new(manifest, record, user: Current.user).as_json
          end

          def update_config
            record = find_plugin_record
            manifest = Syrus::PluginRegistry.all_plugins.find { |m| m.name == record.name }
            result = ::Admin::PluginConfigUpdater.new(
              manifest: manifest, record: record, params: submitted_config_params,
              actor: Current.user, source: authenticated_bearer_token_request? ? "api" : "ui"
            ).call
            return render_config_errors(result) unless result.success?

            render json: ::Admin::PluginConfigPayload.new(manifest, record, user: Current.user, history: true).as_json
          end

          def clear_quarantine
            safety = Syrus::PluginBootSafety.default
            unless safety.locally_clearable?(params[:name]) && safety.clear!(params[:name])
              return render_error("quarantine_not_locally_clearable", I18n.t("api.plugins.quarantine_not_locally_clearable"), status: :unprocessable_content)
            end
            render json: { ok: true, plugin: params[:name], restart_required: true }
          end

          private

          def find_plugin_record
            PluginRecord.find_by!(name: params[:name])
          end

          def submitted_config_params
            (params[:config] || {}).to_unsafe_h
          end

          def render_config_errors(result)
            render json: {
              error: {
                code: "validation_failed",
                message: I18n.t("api.plugins.config_invalid"),
                issues: result.errors
              }
            }, status: :unprocessable_content
          end
        end
      end
    end
  end
end
