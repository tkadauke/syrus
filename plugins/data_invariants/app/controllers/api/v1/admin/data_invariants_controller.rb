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

        def create_check
          rule = ::DataInvariants::Rule.find(params[:id])
          from = params[:from_check_id]
          raise ::DataInvariants::CursorPlan::Invalid if !from.nil? && !/\A[1-9]\d*\z/.match?(from.to_s)

          record = ::DataInvariants::Scheduler.manual!(rule, user: current_api_user,
            operation: params[:operation], from_check_id: from&.to_i)
          render json: payload(record), status: :accepted
        rescue ::DataInvariants::CursorPlan::Invalid
          render_error("invalid_cursor_operation", I18n.t("api.data_invariants.invalid_cursor_operation"), status: :unprocessable_content)
        end

        def check
          render json: payload(::DataInvariants::Check.find(params[:id]))
        end

        def cancel_check
          render json: payload(::DataInvariants::Check.find(params[:id]).cancel!)
        end

        private

        def payload(record)
          fields = %w[id rule_id rule_version_id target_id trigger_kind state scheduled_at started_at finished_at
            server_time observations pages_completed rows_processed bytes_processed violation_count failure]
          { check: record.attributes.slice(*fields).merge("outcome" => record.outcome) }
        end

        def require_enabled
          return if ::DataInvariants.enabled?

          render_error("plugin_disabled", I18n.t("api.plugins.disabled", plugin: "data_invariants"), status: :not_found)
        end
      end
    end
  end
end
