module DataInvariants
  class Database
    # The Rails configuration identifies the destination only. The browser
    # leases a separate reader through the normal credential policy and audit.
    class LocalMysql < Mysql
      def self.primary = Target.connection_db_config.configuration_hash

      def self.dialect(_target)
        "mysql" if primary[:adapter] == "mysql2" && primary[:socket].blank?
      end

      def self.reader(target)
        return unless supported?(target)

        value = ENV["SYRUS_INVARIANTS_READER_CREDENTIAL_ID"]
        value.to_i if value&.match?(/\A[1-9][0-9]{0,18}\z/) && value.to_i < 2**63
      end

      def self.available?(context)
        target = Target.new(adapter: "syrus")
        target.credential_available? && new(target, context).available?
      end

      def available?
        return false unless "MysqlDbBrowser".safe_constantize&.enabled?

        authorize_execution!(context)
        compatible?(saved_profile)
      rescue ActiveRecord::RecordNotFound, ActiveRecord::SoleRecordExceeded, Rejected
        false
      end

      private

      def binding_current? = true

      def tls_options(_connection) = {}

      def saved_profile(lock: false)
        Syrus::Host::MysqlConnection.where(credential_store_credential_id: credential_id).lock(lock).sole
      end

      def compatible?(connection)
        config = self.class.primary
        credential_id == self.class.reader(@target) && credential_id.present? &&
          !connection.allow_writes? && connection.username.present? &&
          config[:username].present? && connection.username != config[:username] &&
          config[:host].present? && connection.host == config[:host] &&
          connection.port.to_s == (config[:port] || 3306).to_s &&
          connection.default_database == config[:database]
      end
    end
  end
end
