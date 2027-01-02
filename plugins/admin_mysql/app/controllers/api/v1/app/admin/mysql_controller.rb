module Api
  module V1
    module App
      module Admin
        class MysqlController < Syrus::Host::AppAdminController
          before_action :require_admin_mysql_enabled

          def show
            render json: Syrus::Host::PerformanceLogging.suppress {
              inspector = ::AdminMysql::Inspector.new
              if params[:review_thread].present?
                row = inspector.reviewed_process(params[:review_thread], params[:revision])
                next { process: row&.except(:statement_verifier) }
              end
              inspector.snapshot(limit: params[:limit], include_idle: boolean_param(:include_idle), sections: params[:sections].to_s.split(","))
            }
          rescue ArgumentError
            head :bad_request
          rescue ::AdminMysql::Inspector::Unavailable => e
            render_error("mysql_unavailable", e.message, status: :unprocessable_entity)
          end

          def kill_query
            render json: Syrus::Host::PerformanceLogging.suppress {
              inspector = ::AdminMysql::Inspector.new
              id = params.require(:thread_id)
              next inspector.kill_query(id) unless params.key?(:revision)

              row = inspector.reviewed_process(id, params.require(:revision))
              next { killed: false } unless row

              inspector.kill_query(id, expected_statement_verifier: row.fetch(:statement_verifier))
            }
          rescue ArgumentError => e
            render_error("bad_request", e.message, status: :bad_request)
          rescue ::AdminMysql::Inspector::Unavailable => e
            render_error("mysql_unavailable", e.message, status: :unprocessable_entity)
          end

          private

          def boolean_param(name) = ActiveModel::Type::Boolean.new.cast(params[name])

          def require_admin_mysql_enabled
            return if ::AdminMysql.enabled?

            render_error("plugin_disabled", I18n.t("api.plugins.disabled", plugin: "admin_mysql"), status: :not_found)
          end
        end
      end
    end
  end
end
