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
      return Status.new(status: :dead, message: "no runtime relay daemon has ever connected for worker #{key}") unless daemon
      return Status.new(status: :dead, message: "the runtime relay credential for worker #{key} was revoked") if daemon.revoked?
      return Status.new(status: :live, message: nil) if daemon.connected?

      since = daemon.last_seen_at || daemon.disconnected_at || daemon.updated_at
      if since && since < DEAD_AFTER.ago
        Status.new(status: :dead, message: "runtime relay daemon for worker #{key} has been disconnected since #{since.iso8601}")
      else
        Status.new(status: :inconclusive, message: "runtime relay daemon for worker #{key} is disconnected (last seen #{since&.iso8601 || 'never'}); it reconnects automatically")
      end
    end
  end
end
