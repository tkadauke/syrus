module RuntimeRelay
  # Daemon-side handler (`runtime_source`) that receives a session's source
  # tree from the server over the ordinary RPC channel and keeps it in a
  # SourceStore. Provider-neutral: any provider asks the server-side
  # SourceDelivery for "this session's source on that worker" and gets a
  # worker-local path back.
  class SourceHandler
    HANDLER_KEY = "runtime_source".freeze
    METHODS = %w[status put_part put_manifest_part commit reset cleanup sweep_marker sweep].freeze

    def self.shared = @shared ||= new

    attr_reader :store

    def initialize(store: SourceStore.new)
      @store = store
    end

    def call(method, params, context)
      name = method.to_s
      raise RemoteError.new("unknown runtime_source method #{name}", code: "unknown_method") unless METHODS.include?(name)

      params = (params || {}).to_h.stringify_keys
      session = context.respond_to?(:session) ? context.session : nil
      send("handle_#{name}", session, params)
    rescue SourceStore::Error, SourceTree::Error => e
      raise RemoteError.new(e.message, code: e.code)
    end

    private

    def handle_status(session, _params) = @store.status(required(session))

    def handle_put_part(session, params)
      @store.put_part(required(session), sha256: params["sha256"], offset: params["offset"], data: params["data"],
        final: params["final"] == true)
    end

    def handle_put_manifest_part(session, params)
      @store.put_manifest_part(required(session), transfer: params["transfer"], seq: params["seq"], entries: params["entries"])
    end

    def handle_commit(session, params)
      @store.commit(required(session), transfer: params["transfer"], parts: params["parts"], head: params["head"],
        fingerprint: params["fingerprint"])
    end

    def handle_reset(session, _params) = @store.reset(required(session))
    def handle_cleanup(session, _params) = @store.cleanup(required(session))
    def handle_sweep_marker(_session, _params)
      marker = @store.sweep_marker
      { "cutoff" => marker.fetch("cutoff").to_f, "generation" => marker.fetch("generation"),
        "incarnation" => marker.fetch("incarnation") }
    end
    def handle_sweep(_session, params)
      @store.sweep(live: params["live"], cutoff: Time.at(Float(params.fetch("cutoff"))),
        generation: Integer(params.fetch("generation")), incarnation: params.fetch("incarnation"))
    end

    def required(session)
      session.presence or raise RemoteError.new("runtime_source calls need a session", code: "invalid_request")
    end
  end
end
