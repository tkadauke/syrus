module Syrus
  module Host
    module DatabaseProfiles
      # Metadata is for admin management only. Consumers must separately
      # authorize use through Credential Store for their actual tool and target.
      Profile = Data.define(:id, :label, :engine, :host, :port, :username, :default_database,
        :default_schema, :search_path, :tls_mode, :credential_store_credential_id,
        :agentic_access_enabled, :allow_writes)

      def self.list(context:)
        return [] unless admin?(context)

        ::DatabaseProfile.order(:label, :id).map { |record| metadata(record) }
      end

      def self.find(id, context:)
        return unless admin?(context)

        record = ::DatabaseProfile.find_by(id: id)
        metadata(record) if record
      end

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
        context&.surface == :admin && context.role.nil? && context.user&.admin?
      end

      def self.metadata(record)
        Profile.new(**Profile.members.index_with { |field| record.public_send(field) })
      end
      private_class_method :admin?, :metadata
    end
  end
end
