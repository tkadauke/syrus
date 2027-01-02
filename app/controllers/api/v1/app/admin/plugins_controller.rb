module Api
  module V1
    module App
      module Admin
        class PluginsController < BaseController
          include AdminPluginCascadeActions
          around_action :verify_configuration_target, only: :update_config, if: -> { params.key?(:action_target) }

          rescue_from Syrus::Host::Actions::Stale do
            render_error("stale_target", I18n.t("api.release_actions.stale"), status: :conflict)
          end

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

          def verify_configuration_target
            identity = ::Actions::Catalog.identity(params.expect(action_target: %i[type id revision]).to_h)
            PluginRecord.transaction do
              record, = ::Actions::Providers::Releases.new.resolve!("configure", identity, lock: true)
              raise Syrus::Host::Actions::Stale unless record.name == params[:name]

              yield
            end
          end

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
