module RuntimeRelay
  # Relay connectivity as the liveness reconciler sees it. A disconnected
  # daemon is inconclusive (it reconnects with backoff) until DEAD_AFTER has
  # passed, then the sessions it owned are lost.
  module Liveness
    Status = Data.define(:status, :message) do
      def live? = status == :live
      def dead? = status == :dead
      def inconclusive? = status == :inconclusive
    end

    module_function

    def for_worker(worker_key)
      key = worker_key.to_s
      daemon = RuntimeRelayDaemon.find_by(worker_key: key)
      return Status.new(status: :dead, message: I18n.t("server.runtime_relay.liveness.never_connected", worker: key)) unless daemon
      return Status.new(status: :dead, message: I18n.t("server.runtime_relay.liveness.revoked", worker: key)) if daemon.revoked?
      return Status.new(status: :live, message: nil) if daemon.connected?

      since = daemon.last_seen_at || daemon.disconnected_at || daemon.updated_at
      if since && since < DEAD_AFTER.ago
        Status.new(status: :dead, message: I18n.t("server.runtime_relay.liveness.dead", worker: key, since: since.iso8601))
      else
        Status.new(status: :inconclusive, message: I18n.t("server.runtime_relay.liveness.disconnected", worker: key, since: since&.iso8601 || "never"))
      end
    end
  end
end
