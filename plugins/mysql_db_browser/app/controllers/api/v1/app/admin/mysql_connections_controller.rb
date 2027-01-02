module Api
  module V1
    module App
      module Admin
        class MysqlConnectionsController < Syrus::Host::AppAdminController
          before_action :require_mysql_db_browser_enabled
          around_action :with_reviewed_profile, only: %i[update destroy], if: -> { params.key?(:revision) }
          rescue_from Syrus::Host::DatabaseProfiles::Unavailable do
            head :not_found
          end
          rescue_from ArgumentError, ActiveRecord::RecordInvalid do
            render_error("validation_failed", I18n.t("mysql_db_browser.invalid_profile"), status: :unprocessable_content)
          end

          def index
            connections = Syrus::Host::MysqlConnection.order(:label).to_a
            credentials_by_id = ::MysqlDbBrowser::CredentialMaterial.credentials_by_id_for(connections)
            render json: {
              postgresql_connections: postgresql_connections,
              mysql_connections: connections.map do |connection|
                connection_json(connection, credential: credentials_by_id[connection.credential_store_credential_id])
              end
            }
          end

          def credential_scope_options
            render json: { credential_scope_options: management_authorization.manageable_options }
          end

          def create
            return save_postgresql if postgresql?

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
          end

          def update
            return save_postgresql if postgresql?

            password = params.dig(:mysql_connection, :password).presence
            connection = Syrus::Host::MysqlConnection.transaction do
              record = Syrus::Host::MysqlConnection.lock.find(params[:id])
              record.assign_attributes(connection_params)
              server_changed = record.will_save_change_to_host? || record.will_save_change_to_port?
              raise ArgumentError if server_changed && password.nil? && record.has_password?

              next record unless record.valid?

              credential = ::MysqlDbBrowser::CredentialMaterial.credential_for(record)
              scope = requested_scope(
                default_type: credential&.scope_type || "user",
                default_id: credential&.scope_id || Syrus::Host::Current.user.id
              )
              record.save!
              if password
                ::MysqlDbBrowser::CredentialMaterial.store!(record, password, user: Syrus::Host::Current.user, **scope)
              else
                ::MysqlDbBrowser::CredentialMaterial.sync_metadata!(record, user: Syrus::Host::Current.user, **scope)
              end
              record
            end
            if connection.errors.any?
              render_error("validation_failed", connection.errors.full_messages.to_sentence, status: :unprocessable_content)
            else
              render json: { mysql_connection: connection_json(connection) }
            end
          rescue ::MysqlDbBrowser::CredentialMaterial::CredentialStoreUnavailable => e
            render_error("plugin_disabled", e.message, status: :not_found)
          end

          def destroy
            if params[:engine] == "postgresql"
              Syrus::Host::DatabaseProfiles.delete_postgresql!(context: admin_credential_context, id: params[:id])
            else
              find_connection.destroy!
            end
            head :no_content
          end

          def test_connection
            if params.key?(:revision)
              profile = Syrus::Host::DatabaseProfiles.find(params[:id], context: admin_credential_context)
              return head :conflict unless profile && profile.engine == params.dig(:mysql_connection, :engine) &&
                profile.updated_at.iso8601(6) == params[:revision] && params[:account] == Syrus::Host::Current.user.id
            end

            result = if postgresql?
              ::MysqlDbBrowser::PostgresqlProfile.new(admin_credential_context).test(
                id: params[:id], attributes: postgresql_attributes, password: params.dig(:mysql_connection, :password))
            elsif params[:id].present?
              test_existing_connection
            else
              test_draft_connection
            end

            render json: result&.dig(:success) ? { success: true } : { success: false, error: I18n.t("mysql_db_browser.test_failed") }
          end

          private

          def with_reviewed_profile
            Syrus::Host::MysqlConnection.transaction do
              # Both engines share the profile table. Lock the selected row
              # before the engine-specific authorization and mutation.
              engine = params[:engine] || params.dig(:mysql_connection, :engine) || "mysql"
              timestamp = Syrus::Host::MysqlConnection.unscoped.where(id: params[:id], engine: engine).lock.pick(:updated_at)
              if timestamp && timestamp.iso8601(6) == params[:revision]
                yield
              else
                head :conflict
              end
            end
          end

          def postgresql?
            engine = params.dig(:mysql_connection, :engine) || "mysql"
            raise ArgumentError unless %w[mysql postgresql].include?(engine)

            engine == "postgresql"
          end

          def postgresql_attributes
            input = params.require(:mysql_connection)
            raise ArgumentError unless input.fetch(:tls_mode, "verify_full") == "verify_full"

            attrs = input.permit(:label, :host, :port, :username, :default_database, :default_schema,
              :agentic_access_enabled, search_path: []).to_h.symbolize_keys
            attrs[:default_schema] = attrs[:default_schema].presence if attrs.key?(:default_schema)
            if input.key?(:search_path)
              path = input[:search_path]
              raise ArgumentError unless path.nil? || (path.is_a?(Array) && path.all?(String))

              attrs[:search_path] = path.presence
            end
            attrs
          end

          def save_postgresql
            profile = ::MysqlDbBrowser::PostgresqlProfile.new(admin_credential_context).save(
              id: params[:id], attributes: postgresql_attributes, password: params.dig(:mysql_connection, :password)
            ) do |credential|
              requested_scope(default_type: credential.scope_type || "user", default_id: credential.scope_id || Syrus::Host::Current.user.id)
            end
            render json: { mysql_connection: profile }, status: params[:id] ? :ok : :created
          end

          def postgresql_connections
            service = Syrus::Host::DatabaseProfiles.connections(context: admin_credential_context, consumer: "postgresql.admin")
            allowed = Array(service&.list).map(&:id).to_set
            profiles = Syrus::Host::DatabaseProfiles.list(context: admin_credential_context).select { |profile| allowed.include?(profile.id) }
            credentials = ::MysqlDbBrowser::CredentialMaterial.credentials_by_id_for(profiles)
            profiles.map do |profile|
              credential = credentials[profile.credential_store_credential_id]

              ::MysqlDbBrowser::PostgresqlProfile.json(profile, credential)
            end
          end

          def test_existing_connection
            connection = find_connection
            override_password = params.dig(:mysql_connection, :password).presence
            ::MysqlDbBrowser::ConnectionTester.test(connection, context: admin_credential_context, override_password:)
          end

          def test_draft_connection
            attrs = connection_params
            ::MysqlDbBrowser::ConnectionTester.test_params(
              host: attrs[:host],
              port: attrs[:port],
              username: attrs[:username],
              password: params.dig(:mysql_connection, :password),
              database: attrs[:default_database], tls_mode: params.dig(:mysql_connection, :tls_mode)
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
              engine: connection.engine,
              tls_mode: connection.tls_mode,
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
              updated_at: connection.updated_at.iso8601(6)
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
