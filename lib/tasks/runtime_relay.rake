namespace :runtime_relay do
  desc "Print a relay credential for a worker (default: this host's WorkerStorageIdentity key)"
  task :credential, [ :worker_key ] => :environment do |_task, args|
    key = args[:worker_key].presence || WorkerStorageIdentity.key
    puts RuntimeRelay.issue_credential(key)
    warn "credential for worker #{key} (export it as SYRUS_RELAY_TOKEN on that worker)"
  end

  desc "Revoke a worker's relay credential and drop its connection"
  task :revoke, [ :worker_key ] => :environment do |_task, args|
    key = args[:worker_key].presence or abort "usage: rake runtime_relay:revoke[worker_key]"
    daemon = RuntimeRelayDaemon.find_or_initialize_by(worker_key: key)
    daemon.update!(revoked_at: Time.current, connection_id: nil, disconnected_at: Time.current)
    puts "revoked relay credential for #{key}"
  end

  desc "Run the relay daemon on this worker (SYRUS_RELAY_URL, SYRUS_RELAY_TOKEN)"
  task daemon: :environment do
    url = ENV.fetch("SYRUS_RELAY_URL") { abort "SYRUS_RELAY_URL is required (wss://<syrus-host>/cable/runtime_relay)" }
    token = ENV.fetch("SYRUS_RELAY_TOKEN") { abort "SYRUS_RELAY_TOKEN is required (see rake runtime_relay:credential)" }
    # Core handler that receives each session's source tree (see RuntimeRelay::SourceDelivery).
    RuntimeRelay::HandlerRegistry.register(RuntimeRelay::SourceHandler::HANDLER_KEY, RuntimeRelay::SourceHandler.shared)
    daemon = RuntimeRelay::Daemon.new(
      url: url,
      token: token,
      worker_key: WorkerStorageIdentity.key,
      capabilities: WorkerCapabilities.current.fetch(:capabilities),
      connector: RuntimeRelay::WebSocketConnector
    )
    %w[INT TERM].each { |signal| trap(signal) { daemon.stop } }
    daemon.run
  rescue RuntimeRelay::Daemon::AuthenticationFailed, RuntimeRelay::Daemon::InsecureTransport => e
    abort "runtime relay daemon cannot continue: #{e.message}"
  end
end
