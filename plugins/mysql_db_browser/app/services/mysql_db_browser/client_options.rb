require "mysql2"

module MysqlDbBrowser
  module ClientOptions
    # mysql2 ignores the native setter's result. Only zero confirms that
    # the library accepted the option. Guard connect too if parsing skips it.
    class VerifiedClient < Mysql2::Client
      private

      def ssl_mode=(mode)
        @identity_mode_applied = mode == SSL_MODE_VERIFY_IDENTITY && mode.positive? && super == 0
      end

      def connect(...)
        raise Mysql2::Error, "Verified TLS is unavailable" unless @identity_mode_applied

        super
      end
    end

    def self.connect(options)
      client = options.key?(:ssl_mode) ? VerifiedClient : Mysql2::Client
      client.new(**options)
    end

    def self.tls(mode)
      return {} if mode.nil? # Preserve the driver defaults for legacy connections.
      unless mode == "verify_full" && Mysql2::Client::SSL_MODE_VERIFY_IDENTITY.positive?
        raise Mysql2::Error, "Verified TLS is unavailable"
      end

      { ssl_mode: :verify_identity }
    end
  end
end
