module Api
  module V1
    module App
      module Admin
        module BrowserConnection
          private

          def admin_credential_context
            @admin_credential_context ||= Syrus::Host::ToolContext.new(
              surface: :admin, role: nil, user: Syrus::Host::Current.user,
              allowed_repository_ids: Syrus::Host::RepositoryRecord.ids
            )
          end

          def set_connection
            @connection = Syrus::Host::MysqlConnection.find_by(id: params[:id]) ||
              Syrus::Host::DatabaseProfiles.find(params[:id], context: admin_credential_context)
            if params.key?(:revision) && !(@connection && @connection.engine == params[:engine] && @connection.updated_at.iso8601(6) == params[:revision])
              return render_error("stale_profile", I18n.t("mysql_db_browser.stale_profile"), status: :conflict)
            end
            raise ActiveRecord::RecordNotFound unless @connection

            @dialect = ::MysqlDbBrowser::Dialect.for(@connection)
            # PluginRouteResolver captures the raw segments of request.path.
            %i[database table].each do |key|
              params[key] = Rack::Utils.unescape_path(request.path_parameters[key]) if request.path_parameters.key?(key)
            end
          end
        end
      end
    end
  end
end
