module RuntimeRelay
  # A dedicated Action Cable server for daemons, mounted at /cable/runtime_relay.
  # It shares the cable.yml pub/sub (Solid Cable) with the main server but uses
  # RuntimeRelay::Connection, so a daemon credential never opens a user
  # connection and a user session never opens a relay.
  module CableServer
    @lock = Mutex.new

    class << self
      def call(env) = instance.call(env)

      def instance
        @lock.synchronize do
          @instance ||= begin
            config = ActionCable.server.config.dup
            config.connection_class = -> { RuntimeRelay::Connection }
            # Daemons are not browsers and send no Origin; the bearer
            # credential, not the origin, authenticates them.
            config.disable_request_forgery_protection = true
            ActionCable::Server::Base.new(config: config)
          end
        end
      end

      def reset! = @lock.synchronize { @instance = nil }
    end
  end
end
