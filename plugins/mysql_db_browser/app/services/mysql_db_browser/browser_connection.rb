module MysqlDbBrowser
  module BrowserConnection
    private

    def dialect = ::MysqlDbBrowser::Dialect.for(@connection)

    def set_connection
      @connection = Syrus::Host::MysqlConnection.find_by(id: params[:id]) ||
        Syrus::Host::DatabaseProfiles.find(params[:id], context: admin_credential_context)
      raise ActiveRecord::RecordNotFound unless @connection

      # Plugin routes capture raw path segments, including percent escapes.
      %i[database table].each do |key|
        params[key] = URI::DEFAULT_PARSER.unescape(params[key]) if params[key].is_a?(String)
      end
    end

    def admin_credential_context
      Syrus::Host::ToolContext.new(
        surface: Syrus::Host::MysqlConnection::ADMIN_SURFACE, role: nil, user: Syrus::Host::Current.user,
        allowed_repository_ids: Syrus::Host::RepositoryRecord.ids
      )
    end
  end
end
