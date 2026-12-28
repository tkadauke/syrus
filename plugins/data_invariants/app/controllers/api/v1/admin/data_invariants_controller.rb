module Api
  module V1
    module Admin
      class DataInvariantsController < Syrus::Host::AdminController
        before_action :require_enabled

        def targets
          render json: { targets: ::DataInvariants::Target.order(:id).select(:id, :name, :adapter) }
        end

        def rules
          render json: { rules: ::DataInvariants::Rule.order(:id).select(
            :id, :name, :target_id, :enabled, :severity, :interval_seconds, :timeout_ms,
            :max_rows, :max_bytes, :evidence_columns, :job_policy
          ) }
        end

        private

        def require_enabled
          return if ::DataInvariants.enabled?

          render_error("plugin_disabled", I18n.t("api.plugins.disabled", plugin: "data_invariants"), status: :not_found)
        end
      end
    end
  end
end
