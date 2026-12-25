module RuntimeRelay
  # Action Cable connection for relay daemons. It is separate from
  # ApplicationCable::Connection on purpose: a daemon is a machine credential
  # (per worker), not a user, and must not be able to reach user channels.
  class Connection < ActionCable::Connection::Base
    identified_by :relay_worker_key

    def connect
      reject_unauthorized_connection unless secure_transport?
      self.relay_worker_key = Credential.verify!(bearer_token)
    rescue Credential::Invalid
      reject_unauthorized_connection
    end

    private

    # TLS is required for anything that is not loopback. Behind the ingress,
    # request.ssl? follows X-Forwarded-Proto.
    def secure_transport?
      request.ssl? || Daemon.loopback?(request.remote_ip)
    end

    def bearer_token
      request.authorization.to_s[/\ABearer\s+(.+)\z/i, 1]&.strip.presence
    end
  end
end
