module Api
  module V1
    module App
        # What the Monitors write endpoints share: the plugin gate, the one rule
        # service every change goes through, and how a refusal is rendered. A
        # controller never decides whether a change is allowed; it passes the
        # structured input to the rule service and renders the typed answer, so
        # the UI accepts and refuses exactly what the MCP tools do.
        class MonitorsApiController < Syrus::Host::AppController
          before_action :require_monitors_enabled
          include ::Monitors::ActionGuard
          rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", I18n.t("monitors.api.not_found"), status: :not_found) }

          private

          def rules = @rules ||= ::Monitors::RuleService.new

          def actor = Syrus::Host::Current.user

          def body = request.request_parameters

          # A refusal carries its code, path and fields as data; the message is
          # only its translation. The first refusal also names the error.
          def refuse(refusals, status: :unprocessable_content)
            refusals = Array(refusals)
            payload = refusals.map { |refusal| refusal.to_h.merge(message: refusal.message) }
            render json: { error: { code: refusals.first.code.to_s, message: refusals.first.message, issues: payload } }, status: status
          end

          def refuse_with(code, **fields) = refuse(::Monitors::Refusal.new(code, **fields))

          # An ISO 8601 time from a request, nil when absent. A value that does
          # not parse is a typed refusal, not an exception.
          def parse_time(value)
            return [ nil, nil ] if value.blank?

            [ Time.iso8601(value.to_s), nil ]
          rescue ArgumentError
            [ nil, ::Monitors::Refusal.new(:disable_expiry_invalid, path: [ "until" ], value: value.to_s) ]
          end

          def require_monitors_enabled
            return if ::Monitors.enabled?

            render_error("not_found", I18n.t("monitors.api.plugin_disabled"), status: :not_found)
          end
        end
    end
  end
end
