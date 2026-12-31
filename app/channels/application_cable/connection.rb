module ApplicationCable
  class Connection < ActionCable::Connection::Base
    identified_by :current_user
    attr_reader :credential_password_digest

    class SessionCredential
      def initialize(session) = @session_id = session.id

      def current_for?(user, lock: false)
        scope = Session.where(id: @session_id, user_id: user.id)
        scope = scope.lock if lock
        scope.exists?
      end
    end

    class ApiTokenCredential
      def initialize(token) = @token = token

      def current_for?(user, lock: false)
        default = lock ? user.api_token == @token : User.where(id: user.id, api_token: @token).exists?
        return true if default

        scope = user.user_api_tokens.matching(@token)
        scope = scope.lock if lock
        scope.exists?
      end
    end

    before_command :require_current_credentials

    # Per-process live connection counts, so "five tabs from one user" is
    # visible on the dashboard instead of inferred from request-rate spikes
    # after the fact. `cable_connections` is this process's own live count --
    # not GLOBAL like the sampled queue-health gauges, since each web pod
    # really does hold a distinct set of WebSocket connections. A real
    # Prometheus scrape sums it across pods correctly (each pod exports its
    # own value); the in-app metrics_dashboard chart currently only samples
    # whichever single process runs its periodic recorder, so it reflects
    # that one process's count rather than a fleet-wide sum until a
    # multi-process recorder exists. `cable_connections_per_user_max` reports
    # the busiest single user this process currently has connected,
    # deliberately never a per-user label (see Syrus::Metrics::TagAllowlist --
    # `user_id` is forbidden as unbounded), which is what actually shows
    # multi-tab fan-out without creating one series per user.
    CONNECTIONS_MUTEX = Mutex.new
    CONNECTIONS_PER_USER = Hash.new(0)

    def self.declare_metrics!
      Syrus::Metrics.declare do
        gauge :cable_connections, comment: "Live Action Cable connections held by this process"
        gauge :cable_connections_per_user_max, comment: "Busiest single user's live connection count on this process " \
                                                         "(never per-user labeled -- shows multi-tab fan-out instead)"
      end
    end
    declare_metrics!

    # Instrumented because a slow WebSocket connect is invisible otherwise:
    # the upgrade handshake is pure network and fast, while everything that
    # can actually be slow -- the session or api_token lookup -- happens here,
    # after the upgrade, where no request-level timing covers it. Both phases
    # land in performance_log_events alongside request and browser traces, and
    # PerformanceLogging only emits past its slow threshold, so an ordinary
    # fast connect costs nothing. `identify` is separate from the enclosing
    # phase so the auth query is attributable on its own rather than inferred
    # from the difference.
    def connect
      PerformanceLogging.phase("cable.connect") do
        PerformanceLogging.phase("cable.connect.identify") { set_current_user } || reject_unauthorized_connection
        track_connected!
      end
    end

    def disconnect
      track_disconnected!
    end

    def credentials_current?
      credential_status == :current
    end

    # :current, :revoked, or :unavailable when the database could not answer.
    # Unavailable fails closed like revoked -- nothing is performed or
    # delivered -- but it is not a revocation: a lock wait on the user's row
    # timing out behind unrelated work used to close the socket as
    # unauthorized and tell the browser never to reconnect, leaving the UI
    # silently stale for minutes.
    def credential_status
      return :revoked unless current_user && @credential

      current = @credential.current_for?(current_user) &&
        User.where(id: current_user.id, password_digest: credential_password_digest).exists?
      current ? :current : :revoked
    rescue ActiveRecord::ActiveRecordError
      :unavailable
    end

    # Hold the same rows that credential revocation mutates until Action Cable
    # has accepted the frame. A completed revocation therefore sorts entirely
    # before the freshness check or entirely after the hand-off. Returns
    # :delivered, or the credential_status that refused the frame.
    def with_current_credentials
      return :revoked unless current_user && @credential

      User.transaction do
        user = User.lock.find_by(id: current_user.id, password_digest: credential_password_digest)
        next :revoked unless user && @credential.current_for?(user, lock: true)

        yield
        :delivered
      end
    rescue ActiveRecord::ActiveRecordError
      :unavailable
    end

    # A revoked credential must not come back; an unanswerable check must.
    # The reconnect authenticates from scratch in #connect, so a credential
    # revoked meanwhile is still refused there, and the client's reconnect
    # sweep recovers whatever the refused frame carried.
    def refuse_for_credentials(status)
      if status == :unavailable
        close(reason: "credentials_unavailable", reconnect: true)
      else
        close(reason: "unauthorized", reconnect: false)
      end
    end

    private
      def set_current_user
        if session = Session.find_by(id: cookies.signed[:session_id])
          self.current_user = session.user
          @credential = SessionCredential.new(session)
        # Query authentication remains temporarily compatible with older CLI
        # releases; current clients send the token only in this header.
        elsif token = bearer_token || request.params[:api_token].presence
          self.current_user = User.authenticate_api_token(token)
          @credential = ApiTokenCredential.new(token) if current_user
        end

        @credential_password_digest = current_user&.password_digest
        current_user
      end

      def require_current_credentials
        status = credential_status
        return if status == :current

        refuse_for_credentials(status)
        throw :abort
      end

      def bearer_token
        request.authorization.to_s[/\ABearer\s+(.+)\z/i, 1]&.strip.presence
      end

      def track_connected!
        Syrus::Metrics.gauge(:syrus_cable_connections).increment
        refresh_per_user_max! { |counts| counts[current_user.id] += 1 }
      end

      def track_disconnected!
        return unless current_user

        Syrus::Metrics.gauge(:syrus_cable_connections).decrement
        refresh_per_user_max! do |counts|
          remaining = counts[current_user.id] - 1
          remaining.positive? ? counts[current_user.id] = remaining : counts.delete(current_user.id)
        end
      end

      def refresh_per_user_max!
        max = CONNECTIONS_MUTEX.synchronize do
          yield CONNECTIONS_PER_USER
          CONNECTIONS_PER_USER.values.max || 0
        end
        Syrus::Metrics.gauge(:syrus_cable_connections_per_user_max).set(max)
      end
  end
end
