module RuntimeRelay
  # Per-worker relay credential: a signed, expiring token bound to the worker's
  # WorkerStorageIdentity key. The daemon presents it when it dials in, and the
  # hello frame's worker_key must match the key the token was minted for, so a
  # leaked token cannot impersonate another worker.
  module Credential
    DEFAULT_TTL = 90.days
    PURPOSE = "runtime_relay_worker".freeze

    class Invalid < RuntimeRelay::Error
      CODE = "unauthorized".freeze
    end

    module_function

    def issue(worker_key, expires_in: DEFAULT_TTL)
      key = WorkerStorageIdentity.sanitize(worker_key)
      raise ArgumentError, "worker_key is required" unless key

      verifier.generate({ "worker_key" => key }, expires_in: expires_in, purpose: PURPOSE)
    end

    # Returns the worker key the token authorizes, or raises Invalid. The
    # verifier compares signatures with ActiveSupport::SecurityUtils.secure_compare.
    def verify!(token)
      raise Invalid, "missing relay credential" if token.blank?

      payload = verifier.verify(token.to_s, purpose: PURPOSE)
      key = payload.is_a?(Hash) ? payload["worker_key"].to_s : ""
      raise Invalid, "relay credential has no worker" if key.empty?
      if RuntimeRelayDaemon.where(worker_key: key).where.not(revoked_at: nil).exists?
        raise Invalid, "relay credential for #{key} has been revoked"
      end

      key
    rescue ActiveSupport::MessageVerifier::InvalidSignature
      raise Invalid, "invalid relay credential"
    end

    def matches_worker?(authorized_key, claimed_key)
      a = authorized_key.to_s
      b = claimed_key.to_s
      a.bytesize == b.bytesize && ActiveSupport::SecurityUtils.secure_compare(a, b)
    end

    def verifier = Rails.application.message_verifier(PURPOSE)
  end
end
