module Api
  module V1
    module App
      module Admin
        class MysqlConnectionsController < Syrus::Host::AppAdminController
          before_action :require_mysql_db_browser_enabled

          def index
            connections = Syrus::Host::MysqlConnection.order(:label).to_a
            credentials_by_id = ::MysqlDbBrowser::CredentialMaterial.credentials_by_id_for(connections)
            render json: {
              mysql_connections: connections.map do |connection|
                connection_json(connection, credential: credentials_by_id[connection.credential_store_credential_id])
              end
            }
          end

          def credential_scope_options
            render json: { credential_scope_options: management_authorization.manageable_options }
          end

          def create
            connection = Syrus::Host::MysqlConnection.new(connection_params)
            password = params.dig(:mysql_connection, :password).presence

            if connection.valid?
              scope = requested_scope(default_type: "user", default_id: Syrus::Host::Current.user.id)
              Syrus::Host::MysqlConnection.transaction do
                connection.save!
                ::MysqlDbBrowser::CredentialMaterial.store!(connection, password, user: Syrus::Host::Current.user, **scope) if password
              end
              render json: { mysql_connection: connection_json(connection) }, status: :created
            else
              render_error("validation_failed", connection.errors.full_messages.to_sentence, status: :unprocessable_content)
            end
          rescue ::MysqlDbBrowser::CredentialMaterial::CredentialStoreUnavailable => e
            render_error("plugin_disabled", e.message, status: :not_found)
          rescue ArgumentError, ActiveRecord::RecordInvalid => e
            render_error("validation_failed", e.message, status: :unprocessable_content)
          end

          def update
            connection = find_connection
            connection.assign_attributes(connection_params)
            password = params.dig(:mysql_connection, :password).presence

            if connection.valid?
              credential = ::MysqlDbBrowser::CredentialMaterial.credential_for(connection)
              scope = requested_scope(
                default_type: credential&.scope_type || "user",
                default_id: credential&.scope_id || Syrus::Host::Current.user.id
              )
              Syrus::Host::MysqlConnection.transaction do
                connection.save!
                if password
                  ::MysqlDbBrowser::CredentialMaterial.store!(connection, password, user: Syrus::Host::Current.user, **scope)
                else
                  ::MysqlDbBrowser::CredentialMaterial.sync_metadata!(connection, user: Syrus::Host::Current.user, **scope)
                end
              end
              render json: { mysql_connection: connection_json(connection) }
            else
              render_error("validation_failed", connection.errors.full_messages.to_sentence, status: :unprocessable_content)
            end
          rescue ::MysqlDbBrowser::CredentialMaterial::CredentialStoreUnavailable => e
            render_error("plugin_disabled", e.message, status: :not_found)
          rescue ArgumentError, ActiveRecord::RecordInvalid => e
            render_error("validation_failed", e.message, status: :unprocessable_content)
          end

          def destroy
            find_connection.destroy!
            head :no_content
          end

          def test_connection
            result = if params[:id].present?
              test_existing_connection
            else
              test_draft_connection
            end

            render json: result
          end

          private

          def test_existing_connection
            connection = find_connection
            override_password = params.dig(:mysql_connection, :password).presence
            return test_connection_params(connection, override_password) if override_password

            ::MysqlDbBrowser::CredentialMaterial.with_password(
              connection,
              context: admin_credential_context,
              purpose: "test MySQL connection",
              tool_name: ::MysqlDbBrowser::CredentialMaterial::ADMIN_TOOL_NAME
            ) do |password, _metadata|
              test_connection_params(connection, password)
            end
          rescue ::MysqlDbBrowser::CredentialMaterial::CredentialStoreUnavailable, CredentialStore::Broker::Error => e
            { success: false, error: e.message }
          end

          def test_connection_params(connection, password)
            ::MysqlDbBrowser::ConnectionTester.test_params(
              host: connection.host,
              port: connection.port,
              username: connection.username,
              password: password,
              database: connection.default_database,
              tls_mode: connection.tls_mode
            )
          end

          def test_draft_connection
            attrs = connection_params
            ::MysqlDbBrowser::ConnectionTester.test_params(
              host: attrs[:host],
              port: attrs[:port],
              username: attrs[:username],
              password: params.dig(:mysql_connection, :password),
              database: attrs[:default_database]
            )
          end

          def admin_credential_context
            Syrus::Host::ToolContext.new(
              surface: Syrus::Host::MysqlConnection::ADMIN_SURFACE, role: nil, user: Syrus::Host::Current.user,
              allowed_repository_ids: Syrus::Host::RepositoryRecord.ids
            )
          end

          def find_connection
            Syrus::Host::MysqlConnection.find(params[:id])
          end

          def connection_params
            params.require(:mysql_connection).permit(:label, :host, :port, :username, :default_database, :agentic_access_enabled, :allow_writes)
          end

          def requested_scope(default_type:, default_id:)
            scope_type = params.dig(:mysql_connection, :credential_scope_type).presence || default_type
            requested_id = params.dig(:mysql_connection, :credential_scope_id).presence
            scope_id = if scope_type == "instance"
              nil
            elsif requested_id
              requested_id
            elsif scope_type == default_type
              default_id
            elsif scope_type == "user"
              Syrus::Host::Current.user.id
            end
            unless management_authorization.can_manage_scope?(scope_type, scope_id)
              raise ArgumentError, "credential scope is not manageable by the current user"
            end

            { scope_type: scope_type, scope_id: scope_id }
          end

          def management_authorization
            @management_authorization ||= ::CredentialStore::ManagementAuthorization.new(Syrus::Host::Current.user)
          end

          def connection_json(connection, credential: ::MysqlDbBrowser::CredentialMaterial.credential_for(connection))
            {
              id: connection.id,
              label: connection.label,
              host: connection.host,
              port: connection.port,
              username: connection.username,
              default_database: connection.default_database,
              agentic_access_enabled: connection.agentic_access_enabled,
              allow_writes: connection.allow_writes,
              has_password: connection.has_password?,
              credential_scope_type: credential&.scope_type,
              credential_scope_id: credential&.scope_id,
              legacy_credentials: connection.credential_store_credential_id.blank? && connection.password.present?,
              created_at: connection.created_at.iso8601,
              updated_at: connection.updated_at.iso8601
            }
          end

          def require_mysql_db_browser_enabled
            return if ::MysqlDbBrowser.enabled?

            render_error("plugin_disabled", I18n.t("api.plugins.disabled", plugin: "mysql_db_browser"), status: :not_found)
          end
        end
      end
    end
  end
end
