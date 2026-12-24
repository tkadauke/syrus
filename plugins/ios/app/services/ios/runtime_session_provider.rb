module Ios
  # The `ios_simulator` runtime session provider: boots and drives an iOS
  # simulator on a Mac worker. The provider runs in whichever server process
  # handles the call (web, chat sidecar); every device operation is an RPC to
  # Ios::Simulator::RelayHandler on the worker's relay daemon, so no
  # worker-host routing lives here.
  #
  # Per-session facts the worker needs again later (UDID, whether this session
  # booted the device, the installed app) are kept in RuntimeSession#metadata
  # and sent with each call.
  #
  # `inspect` and `input` are deliberate stubs that answer with a structured
  # `unsupported` error until they are implemented.
  #
  # Verified only with a fake relay and a fake driver; no real simulator.
  class RuntimeSessionProvider
    include Syrus::Host::RuntimeSessionProvider

    HANDLER_KEY = "ios_simulator".freeze
    START_DEADLINE = 300
    BUILD_DEADLINE = 600
    CALL_DEADLINE = 60
    LIVENESS_DEADLINE = 30
    BUILD_METADATA_KEYS = %w[app_path bundle_id derived_data_path scheme].freeze
    RELAY_ERRORS = [
      Syrus::Host::RuntimeRelay::Disconnected, Syrus::Host::RuntimeRelay::DeadlineExceeded,
      Syrus::Host::RuntimeRelay::Overloaded
    ].freeze
    UNREACHABLE = [ *RELAY_ERRORS, Syrus::Host::RuntimeSessionRegistry::ConfigurationError ].freeze
    UNSUPPORTED = { error: "unsupported", code: "unsupported" }.freeze

    class << self
      def provider_key = "ios_simulator"
      def display_name = "iOS Simulator"

      def detect(_repository, config)
        config = (config || {}).to_h.symbolize_keys
        Ios::ProjectDetector.ios_app?(config[:workspace_path])
      end

      def capabilities(_repository, _config)
        {
          # `mjpeg` replaces `screenshot` once live video is wired up.
          stream: "screenshot",
          input: %w[tap swipe type button],
          inspect: %w[accessibility_tree stable_refs screenshot],
          build: %w[xcodebuild install],
          artifacts: %w[screenshots logs]
        }
      end

      def worker_requirements(_repository = nil, _config = nil)
        { "os" => "macos", "runtime" => "ios_simulator", "toolchain" => "idb" }
      end
    end

    def start_session(workspace_ref, config)
      config = config.to_h.symbolize_keys
      runtime_session = config[:runtime_session] or raise ArgumentError, "ios_simulator start_session requires a runtime_session"
      worker_key = config[:relay_worker_key].presence || runtime_session.relay_worker_key or
        raise Syrus::Host::RuntimeSessionRegistry::ConfigurationError, "ios_simulator needs a relay worker; none was assigned"

      params = config.slice(:device_name, :os_version, :udid, :scheme, :workspace, :project, :destination).compact_blank
        .merge(workspace_path: workspace_ref.to_s)
      result = relay(worker_key).call(HANDLER_KEY, "start_session", params, session: runtime_session.id, deadline: START_DEADLINE)
      device = result.to_h
      facts = {
        "simulator_udid" => device["simulator_udid"], "simulator_name" => device["device_name"],
        "simulator_os" => device["os"], "booted_by_session" => device["booted_by_session"]
      }.compact
      record_metadata!(runtime_session, facts)

      { workspace_ref: workspace_ref, relay_worker_key: worker_key }.merge(facts.symbolize_keys)
    end

    def session_live?(session_id)
      runtime_session = find_runtime_session(session_id)
      return false if runtime_session.metadata["simulator_udid"].blank?
      return false unless relay_for(runtime_session).connected?

      call_handler(runtime_session, "session_live", {}, deadline: LIVENESS_DEADLINE)["live"] == true
    rescue ActiveRecord::RecordNotFound, Syrus::Host::RuntimeRelay::RemoteError, *UNREACHABLE
      false
    end

    def build_or_reload(session_id, options)
      runtime_session = find_runtime_session(session_id)
      params = options.to_h.symbolize_keys.slice(:scheme, :workspace, :project, :destination, :args).compact_blank
      result = call_handler(runtime_session, "build", params, deadline: BUILD_DEADLINE)
      record_metadata!(runtime_session, result.to_h.slice(*BUILD_METADATA_KEYS).merge("built_at" => Time.current.iso8601))
      result.to_h.symbolize_keys.merge(built: true)
    rescue Syrus::Host::RuntimeRelay::RemoteError => e
      structured_error(e)
    end

    def launch(session_id, options)
      runtime_session = find_runtime_session(session_id)
      options = options.to_h.symbolize_keys
      params = {
        bundle_id: options[:bundle_id].presence || runtime_session.metadata["bundle_id"],
        app_path: runtime_session.metadata["app_path"],
        args: Array(options[:args]).map(&:to_s),
        env: options[:env].is_a?(Hash) ? options[:env] : {}
      }.compact_blank
      call_handler(runtime_session, "launch", params, deadline: CALL_DEADLINE).to_h.symbolize_keys
    rescue Syrus::Host::RuntimeRelay::RemoteError => e
      structured_error(e)
    end

    def snapshot(session_id, _options = {})
      runtime_session = find_runtime_session(session_id)
      result = call_handler(runtime_session, "snapshot", {}, deadline: CALL_DEADLINE)
      bytes = Base64.strict_decode64(result.fetch("png_base64"))
      content_type = result["content_type"].presence || "image/png"
      document = Ios::ArtifactSinks::ChatMedia.new(runtime_session.chat_session, runtime_session: runtime_session)
        .capture(bytes: bytes, content_type: content_type, title: "ios_simulator screenshot")

      runtime_session.reload
      {
        captured: true, content_type: content_type, byte_size: bytes.bytesize, document_id: document&.id,
        latest_frame_url: runtime_session.latest_frame_url, latest_frame_at: runtime_session.latest_frame_at
      }
    rescue Syrus::Host::RuntimeRelay::RemoteError => e
      structured_error(e)
    end

    # Not implemented yet: answers with a structured `unsupported` error.
    # Arguments default to nil so a bare `#inspect` (RSpec output, pry) raises
    # NotImplementedError rather than ArgumentError, like the interface module.
    def inspect(session_id = nil, _options = nil)
      raise NotImplementedError, "#{self.class}#inspect requires a session_id" if session_id.nil?

      UNSUPPORTED.merge(message: I18n.t("runtime_sessions.ios_inspect_unsupported"))
    end

    # Not implemented yet: answers with a structured `unsupported` error.
    def input(_session_id, _event)
      UNSUPPORTED.merge(message: I18n.t("runtime_sessions.ios_input_unsupported"), delivered: false)
    end

    # Build output (pushed live) and `log stream` output (pushed when the
    # worker flushes it, which happens first) share one byte channel, so one
    # cursor addresses both. Flushed lines reach the channel asynchronously; a
    # line the worker flushed a moment ago may show up on the next read.
    def logs(session_id, cursor, options)
      runtime_session = find_runtime_session(session_id)
      options = (options || {}).to_h.symbolize_keys
      begin
        call_handler(runtime_session, "flush_logs", {}, deadline: LIVENESS_DEADLINE)
      rescue Syrus::Host::RuntimeRelay::RemoteError, *RELAY_ERRORS
        nil # the already-channelled output is still readable
      end

      page = relay_for(runtime_session).read_bytes(runtime_session.id, cursor: cursor.to_i, limit: options[:limit] || 200)
      chunks = page.fetch(:chunks)
      {
        entries: chunks.flat_map { |chunk| chunk[:data].to_s.lines.map(&:chomp) },
        chunks: chunks, cursor: page.fetch(:cursor), truncated: page.fetch(:truncated)
      }
    end

    # Shuts the device down only when this session booted it; always releases
    # the companion. An unreachable worker cannot be told to stop: the session
    # is released anyway (the idle reaper recovers a device left booted).
    def stop_session(session_id)
      runtime_session = find_runtime_session(session_id)
      return true if runtime_session.relay_worker_key.blank?

      params = { simulator_udid: runtime_session.metadata["simulator_udid"],
                 booted_by_session: runtime_session.metadata["booted_by_session"] == true }.compact
      call_handler(runtime_session, "stop_session", params, deadline: CALL_DEADLINE)
      true
    rescue ActiveRecord::RecordNotFound
      true
    rescue Syrus::Host::RuntimeRelay::RemoteError, *RELAY_ERRORS => e
      Rails.logger.warn("[Ios::RuntimeSessionProvider] stop_session ##{session_id} could not reach the worker: #{e.class}: #{e.message}")
      false
    end

    private

    def find_runtime_session(session_id)
      return session_id if session_id.is_a?(Syrus::Host::RuntimeSessionRecord)

      Syrus::Host::RuntimeSessionRecord.find(session_id)
    end

    def relay(worker_key) = Syrus::Host::RuntimeRelay.for_worker(worker_key)

    def relay_for(runtime_session)
      worker_key = runtime_session.relay_worker_key or
        raise Syrus::Host::RuntimeSessionRegistry::ConfigurationError, "runtime session #{runtime_session.id} has no relay worker"
      relay(worker_key)
    end

    # RPC carrying the facts the worker needs: workspace and device.
    def call_handler(runtime_session, method, params, deadline:)
      metadata = runtime_session.metadata
      base = { workspace_path: runtime_session.workspace_ref, simulator_udid: metadata["simulator_udid"] }.compact
      relay_for(runtime_session).call(HANDLER_KEY, method, base.merge(params), session: runtime_session.id, deadline: deadline)
    end

    # Merge into the fresh row so a stale copy cannot clobber the startup
    # operation's own bookkeeping.
    def record_metadata!(runtime_session, values)
      runtime_session.reload
      runtime_session.update!(metadata: runtime_session.metadata.merge(values))
    end

    def structured_error(error)
      { error: error.code, message: error.message, retryable: error.retryable }
    end
  end
end
