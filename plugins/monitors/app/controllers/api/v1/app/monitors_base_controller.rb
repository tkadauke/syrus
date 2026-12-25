module Api
  module V1
    module App
      # What every Monitors endpoint shares: the plugin gate, the not-found
      # answer and the one way a rule-service refusal is rendered. Reading is
      # open to any signed-in user; changing anything needs an operator (an
      # admin), whether it is saved at once or held for approval.
      class MonitorsBaseController < Syrus::Host::AppController
        # Refusals that mean "the state changed under you" rather than "the
        # input is wrong". Classified by code, never by message text.
        CONFLICT_CODES = %i[run_in_flight version_not_pending version_not_based_on_current run_not_cancellable].freeze

        before_action :require_monitors_enabled
        rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", I18n.t("monitors.api.not_found"), status: :not_found) }

        private

        def require_monitors_enabled
          return if ::Monitors.enabled?

          render_error("not_found", I18n.t("monitors.api.plugin_disabled"), status: :not_found)
        end

        def operator? = Syrus::Host::Current.user&.admin? == true

        def require_operator
          return if operator?

          render_error("forbidden", I18n.t("monitors.api.operator_required"), status: :forbidden)
        end

        def rules = @rules ||= ::Monitors::RuleService.new

        def actor = Syrus::Host::Current.user

        # The error envelope plus every refusal as structured data: the code,
        # the path into the definition and its fields, with the translated
        # message alongside. The client reads codes and paths, not messages.
        def render_refusals(refusals)
          refusals = Array(refusals)
          status = refusals.all? { |refusal| CONFLICT_CODES.include?(refusal.code) } ? :conflict : :unprocessable_content
          first = refusals.first
          render json: {
            error: { code: first.code.to_s, message: first.message },
            refusals: refusals.map { |refusal| refusal.to_h.merge(message: refusal.message) }
          }, status: status
        end

        # Renders the refusals of a failed result, or yields the value.
        def respond_with_result(result, status: :ok)
          return render_refusals(result.refusals) unless result.ok?

          render json: yield(result.value), status: status
        end

        def definition_param
          raw = params[:definition]
          raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
        end

        def settings_param
          raw = params[:settings]
          return {} unless raw.respond_to?(:permit)

          raw.permit(:interval_minutes, :after_deploy, :alert_policy, :product_regression_handling, notification_channels: []).to_h.symbolize_keys
        end

        def target_for(id) = ::Monitors::Target.find(id)
      end
    end
  end
end
