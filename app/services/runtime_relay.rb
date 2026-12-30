# Provider-neutral relay between the server and a per-worker daemon.
#
# One long-lived daemon per worker dials OUT to Syrus (so it works behind NAT),
# authenticates with a per-worker credential bound to the worker's
# WorkerStorageIdentity, and multiplexes many runtime sessions over one
# connection. Three channels share the connection: RPC (request/response with
# deadlines), media (encoded frames) and bytes (log lines, later PTY bytes).
#
# See docs/engineering/architecture/runtime-relay.md.
module RuntimeRelay
  PROTOCOL_VERSION = 1

  # Hard bounds. Every buffer in the relay is bounded by one of these.
  MAX_FRAME_BYTES = 4 * 1024 * 1024
  MAX_MEDIA_PAYLOAD_BYTES = 2 * 1024 * 1024
  MAX_BYTES_PAYLOAD = 64 * 1024
  MAX_RPC_PARAMS_BYTES = 256 * 1024
  MAX_INFLIGHT_RPCS = 16 # per daemon connection, dispatched but unanswered
  MAX_PENDING_RPCS = 128 # per worker, queued behind the in-flight window
  MAX_RPC_DEADLINE = 10.minutes
  DEFAULT_RPC_DEADLINE = 30.seconds
  MEDIA_SUBSCRIBER_CAPACITY = 8
  BYTES_RETAINED_CHUNKS = 500
  # A daemon silent for this long after its last heartbeat has gone; after
  # DEAD_AFTER the sessions it owned are considered lost rather than merely
  # unreachable.
  DEAD_AFTER = 15.minutes

  class Error < StandardError
    attr_reader :code

    def initialize(message = nil, code: nil)
      @code = code || self.class::CODE
      super(message || default_message)
    end

    CODE = "relay_error".freeze

    def default_message = "runtime relay error"
  end

  class Disconnected < Error
    CODE = "disconnected".freeze
  end

  class DeadlineExceeded < Error
    CODE = "deadline_exceeded".freeze
  end

  class Overloaded < Error
    CODE = "overloaded".freeze
  end

  class RemoteError < Error
    attr_reader :retryable

    def initialize(message, code: "remote_error", retryable: false)
      @retryable = retryable
      super(message, code: code)
    end
  end

  # Serializes provider-resource claims and destructive worker-local cleanup.
  # The dedicated row keeps slow worker RPCs from locking a domain record.
  def self.with_worker_resource_lock(worker_key, &block)
    BootstrapLock.fetch!("runtime-relay-resource/#{worker_key}").with_lock(&block)
  end

  # No connected relay daemon can host a provider's resource. This is missing
  # infrastructure, not a resource that failed to start: retrying the step
  # cannot help until an operator starts a daemon on a matching worker.
  class NoCapableWorker < RuntimeSessionProviders::ConfigurationError; end

  class << self
    # The plugin-facing entry point: a handle on one worker's relay.
    def for_worker(worker_key) = WorkerRelay.new(worker_key)

    # Operators mint the daemon credential with `bin/rails runtime_relay:credential`.
    def issue_credential(worker_key, expires_in: Credential::DEFAULT_TTL)
      Credential.issue(worker_key, expires_in: expires_in)
    end

    def connected_workers = RuntimeRelayDaemon.connected.order(:worker_key)

    # Connected daemons whose reported capabilities satisfy `requirement`
    # (the os/arch/toolchain/runtime vocabulary of WorkerCapabilities).
    def workers_satisfying(requirement) = WorkerSelector.candidates(requirement)

    def select_worker(requirement, prefer: nil) = WorkerSelector.select(requirement, prefer: prefer)

    # A provider that declares `worker_requirements` runs its resource on a
    # remote worker through the runtime relay. Pick a connected daemon whose
    # worker satisfies the requirement (keeping the session's current worker
    # when it still qualifies), record the owner on the session, and hand it
    # to the provider as config[:relay_worker_key].
    def assign_relay_worker!(runtime_session, provider_class, repository, config)
      requirement = provider_class.worker_requirements(repository, config)
      return config if requirement.blank?

      daemon = select_worker(requirement, prefer: runtime_session.relay_worker_key)
      unless daemon
        raise NoCapableWorker,
          "no connected runtime relay worker satisfies #{requirement.to_json} for #{provider_class.provider_key}; " \
          "start the relay daemon on a matching worker (rake runtime_relay:daemon)"
      end

      # The startup Operation keeps its own bookkeeping in metadata; merge into
      # the fresh row so a stale in-memory copy cannot overwrite it (which
      # would read as the operation being superseded).
      with_worker_resource_lock(daemon.worker_key) do
        runtime_session.reload
        runtime_session.update!(metadata: runtime_session.metadata.merge(RuntimeSession::RELAY_WORKER_METADATA_KEY => daemon.worker_key))
      end
      config.merge(relay_worker_key: daemon.worker_key)
    end

    def register_handler(handler_key, handler) = HandlerRegistry.register(handler_key, handler)

    # Why a session's relay is unusable, or nil when it is reachable. Used by
    # RuntimeSessions::LivenessReconciler.
    def liveness_for(worker_key) = Liveness.for_worker(worker_key)
  end
end
