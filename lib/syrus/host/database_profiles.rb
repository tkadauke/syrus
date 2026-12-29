module Syrus
  module Host
    module DatabaseProfiles
      class Unavailable < StandardError; end

      # Metadata is for admin management only. Consumers must separately
      # authorize use through Credential Store for their actual tool and target.
      Profile = Data.define(:id, :label, :engine, :host, :port, :username, :default_database,
        :default_schema, :search_path, :tls_mode, :credential_store_credential_id,
        :agentic_access_enabled, :allow_writes, :created_at, :updated_at)

      def self.configured?(engine:) = ::DatabaseProfile.where(engine:).exists?

      # The provider receives a fresh metadata reader, never a password or a
      # cached authorization decision. Disabled providers cannot open sessions.
      def self.connections(context:, consumer:)
        reader = lambda do |id, lock: false|
          records = ::DatabaseProfile.order(:label, :id)
          records = records.where(id: id) unless id.nil?
          records = records.lock if lock
          records.map { |record| metadata(record) }
        end
        request = Syrus::Plugin::Context::DatabaseContext.new(context, consumer, reader)
        Syrus::Plugin::Dispatch.call(:ecosystem, :database_connections, request)
      end

      def self.list(context:, engine: nil, credential_ids: nil)
        return [] unless admin?(context)

        records = ::DatabaseProfile.order(:label, :id)
        records = records.where(engine:) if engine
        records = records.where(credential_store_credential_id: credential_ids) if credential_ids
        records.map { |record| metadata(record) }
      end

      def self.find(id, context:)
        return unless admin?(context)

        record = ::DatabaseProfile.find_by(id: id)
        metadata(record) if record
      end

      # Serialize management against the profile that was authorized. The
      # caller supplies a credential reference, never the password.
      def self.save_postgresql!(context:, attributes:, id: nil)
        raise Unavailable unless admin?(context)

        ::DatabaseProfile.transaction do
          record = id ? editable_postgresql!(id, context) : ::DatabaseProfile.new(engine: "postgresql")
          record.assign_attributes(attributes.slice(:label, :host, :port, :username, :default_database,
            :default_schema, :search_path, :agentic_access_enabled))
          record.assign_attributes(allow_writes: false, tls_mode: "verify_full")
          record.credential_store_credential_id = yield(metadata(record))
          record.save!
          metadata(record)
        end
      end

      def self.delete_postgresql!(context:, id:)
        raise Unavailable unless admin?(context)

        ::DatabaseProfile.transaction { editable_postgresql!(id, context).destroy! }
        nil
      end

      def self.editable_postgresql!(id, context)
        record = ::DatabaseProfile.lock.find_by!(id:, engine: "postgresql")
        raise Unavailable unless connections(context:, consumer: "postgresql.admin")&.find(record.id)

        record
      end
      private_class_method :editable_postgresql!

      # Keep the historical credential type protected even without a loaded
      # browser manifest. No type, grant or allowed tool needs rewriting.
      def self.managed_credential_type?(type)
        type.to_s == "mysql_db_browser.connection"
      end

      def self.excluding_referenced_credentials(credentials)
        references = ::DatabaseProfile.where.not(credential_store_credential_id: nil).select(:credential_store_credential_id)
        credentials.where.not(id: references)
      end

      def self.admin?(context)
        context&.surface == :admin && context.role.nil? && context.user&.admin? && !context.agent_actor &&
          context.granted_capabilities.empty? && context.capability_scopes.empty?
      end

      def self.metadata(record)
        Profile.new(**Profile.members.index_with { |field| record.public_send(field) })
      end
      private_class_method :admin?, :metadata
    end
  end
end
