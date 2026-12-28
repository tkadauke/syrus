require "mysql2"

module MysqlDbBrowser
  module ClientOptions
    def self.tls(mode)
      return {} if mode.nil? # Preserve the driver defaults for legacy connections.
      unless mode == "verify_full" && Mysql2::Client::SSL_MODE_VERIFY_IDENTITY.positive?
        raise Mysql2::Error, "Verified TLS is unavailable"
      end

      { ssl_mode: :verify_identity }
    end
  end
end
