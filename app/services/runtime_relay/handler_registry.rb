module RuntimeRelay
  # Daemon-side registry: plugins register `handler_key => handler`, and the
  # daemon routes each RPC to the handler named in the request. The daemon
  # itself knows nothing about what any handler does.
  #
  # A handler responds to `call(method, params, context)` and returns a
  # JSON-serializable result. It may raise RuntimeRelay::RemoteError to report
  # a structured failure. `context` exposes `session`, `deadline_at`,
  # `cancelled?`, `emit_media(...)` and `emit_bytes(...)`.
  module HandlerRegistry
    @handlers = {}
    @lock = Mutex.new

    class << self
      def register(handler_key, handler)
        key = handler_key.to_s
        raise ArgumentError, "invalid handler key #{handler_key.inspect}" unless key.match?(Protocol::KEY_PATTERN)
        raise ArgumentError, "handler must respond to #call" unless handler.respond_to?(:call)

        @lock.synchronize { @handlers[key] = handler }
        handler
      end

      def unregister(handler_key) = @lock.synchronize { @handlers.delete(handler_key.to_s) }
      def fetch(handler_key) = @lock.synchronize { @handlers[handler_key.to_s] }
      def keys = @lock.synchronize { @handlers.keys.sort }
      def clear! = @lock.synchronize { @handlers.clear }
    end
  end
end
