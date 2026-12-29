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
  # `inspect` returns the accessibility tree with stable refs and the screen's
  # point/pixel geometry; `input` translates tap/long_press/swipe/scroll/type/
  # key/button events (see Ios::Simulator::InputEvent). Input is lease-gated
  # exactly like the browser provider: an agent needs an active input lease
  # (Syrus::Host::RuntimeControlLease.with_agent_input_control); events tagged
  # `_runtime_control_owner: "user"` need the operator's input lease. Rejected
  # input is audited, delivered input is recorded on the lease.
  #
  # Verified only with a fake relay and a fake driver; no real simulator.
  class RuntimeSessionProvider
    include Syrus::Host::RuntimeSessionProvider

    HANDLER_KEY = "ios_simulator".freeze
    START_DEADLINE = 300
    BUILD_DEADLINE = 600
    CALL_DEADLINE = 60
    LIVENESS_DEADLINE = 30
    SOURCE_DELIVERY_DEADLINE = 300
    WORKER_SOURCE_PATH_KEY = "worker_source_path".freeze
    BUILD_METADATA_KEYS = %w[app_path bundle_id derived_data_path scheme].freeze
    RELAY_ERRORS = [
      Syrus::Host::RuntimeRelay::Disconnected, Syrus::Host::RuntimeRelay::DeadlineExceeded,
      Syrus::Host::RuntimeRelay::Overloaded
    ].freeze
    SOURCE_ERRORS = [ Syrus::Host::RuntimeSourceDelivery::TooLarge, Syrus::Host::RuntimeSourceDelivery::Unreadable ].freeze
    UNREACHABLE = [ *RELAY_ERRORS, Syrus::Host::RuntimeSessionRegistry::ConfigurationError ].freeze
    INPUT_DEADLINE = 30
    # While live video is degraded the panel is kept fed with a screenshot at
    # most this often (the keepalive runs about every 8 seconds).
    FALLBACK_SCREENSHOT_INTERVAL = 10
    VIDEO_METADATA_KEYS = %w[state level fps restarts last_error].freeze
    INSPECT_OPTIONS = %w[wait_for_text wait_for_change after_generation quiet_ms timeout_ms].freeze

    class << self
      def provider_key = "ios_simulator"
      def display_name = "iOS Simulator"
      def visual_review_start_required? = true

      def detect(_repository, config)
        config = (config || {}).to_h.symbolize_keys
        Ios::ProjectDetector.ios_app?(config[:workspace_path])
      end

      def capabilities(_repository, _config)
        {
          stream: "mjpeg",
          input: %w[tap click long_press swipe scroll type text key button],
          inspect: %w[accessibility_tree stable_refs screenshot wait],
          build: %w[xcodebuild install],
          artifacts: %w[screenshots logs]
        }
      end

      def worker_requirements(_repository = nil, _config = nil)
        { "os" => "macos", "runtime" => "ios_simulator", "toolchain" => %w[idb idb_companion] }
      end
    end

    def start_session(workspace_ref, config)
      config = config.to_h.symbolize_keys
      runtime_session = config[:runtime_session] or raise ArgumentError, "ios_simulator start_session requires a runtime_session"
      worker_key = config[:relay_worker_key].presence || runtime_session.relay_worker_key or
        raise Syrus::Host::RuntimeSessionRegistry::ConfigurationError, "ios_simulator needs a relay worker; none was assigned"

      # The Mac cannot read the web host's path: ship the working tree first and
      # point the worker at its own copy.
      delivery = begin
        deliver_source(worker_key, runtime_session, workspace_ref)
      rescue *SOURCE_ERRORS => e
        raise Syrus::Host::RuntimeSessionRegistry::ConfigurationError, "source delivery failed: #{e.message}"
      end
      params = config.slice(:device_name, :os_version, :udid, :scheme, :workspace, :project, :destination).compact_blank
        .merge(workspace_path: delivery.local_path)
      sweep_orphaned_sources(worker_key)
      # A distinct RPC makes older relays fail closed instead of silently
      # ignoring an isolation option and returning a shared device.
      method = runtime_session.run_id && !runtime_session.chat_session_id ? "start_review_session" : "start_session"
      result = relay(worker_key).call(HANDLER_KEY, method, params, session: runtime_session.id, deadline: START_DEADLINE)
      device = result.to_h
      facts = {
        "simulator_udid" => device["simulator_udid"], "simulator_name" => device["device_name"],
        "simulator_os" => device["os"], "booted_by_session" => device["booted_by_session"]
      }.compact
      facts.merge!(source_metadata(delivery))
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
      # Edits made since the session started (or the last build) are shipped
      # here, so the build always sees the current working tree.
      worker_key = runtime_session.relay_worker_key or
        raise Syrus::Host::RuntimeSessionRegistry::ConfigurationError, "runtime session #{runtime_session.id} has no relay worker"
      delivery = deliver_source(worker_key, runtime_session, runtime_session.workspace_ref)
      record_metadata!(runtime_session, source_metadata(delivery))
      result = call_handler(runtime_session, "build", params, deadline: BUILD_DEADLINE)
      record_metadata!(runtime_session, result.to_h.slice(*BUILD_METADATA_KEYS).merge("built_at" => Time.current.iso8601))
      result.to_h.symbolize_keys.merge(built: true, source: delivery.to_h.slice("fingerprint", "files", "bytes", "sent_bytes", "unchanged").symbolize_keys)
    rescue Syrus::Host::RuntimeRelay::RemoteError, *SOURCE_ERRORS => e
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
      # Run evidence is committed by runtime_capture_artifact after the
      # result fence. A plain runtime_snapshot only lets the reviewer see it.
      if runtime_session.run_id && !runtime_session.chat_session_id
        unless content_type == "image/png" && decodable_png?(bytes)
          return { error: "invalid_screenshot", message: I18n.t("server.runtime_relay.invalid_screenshot") }
        end

        return { inline_image: true, content: [ { type: "image", data: result.fetch("png_base64"), mimeType: content_type } ] }
      end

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

    # The accessibility tree as a structural snapshot with stable refs (valid
    # until the next inspect or input), plus screen geometry: size in points,
    # device scale, pixel size and orientation. Options: wait_for_text,
    # wait_for_change + after_generation, quiet_ms, timeout_ms (runtime_wait).
    # Arguments default to nil so a bare `#inspect` (RSpec output, pry) raises
    # NotImplementedError rather than ArgumentError, like the interface module.
    def inspect(session_id = nil, options = nil)
      raise NotImplementedError, "#{self.class}#inspect requires a session_id" if session_id.nil?

      runtime_session = find_runtime_session(session_id)
      params = (options || {}).to_h.stringify_keys.slice(*INSPECT_OPTIONS).compact
      call_handler(runtime_session, "inspect", params.symbolize_keys, deadline: CALL_DEADLINE).to_h.symbolize_keys
    rescue Syrus::Host::RuntimeRelay::RemoteError => e
      structured_error(e)
    end

    # The caller must hold an active input lease before any event reaches the
    # device; core tags runtime_input payloads with the caller owner ("agent",
    # or "user" for the operator's Runtime panel).
    def input(session_id, event)
      runtime_session = find_runtime_session(session_id)
      event = event.respond_to?(:to_h) ? event.to_h.stringify_keys : {}
      owner = event.delete("_runtime_control_owner").presence || "agent"
      owner_ref = event.delete("_runtime_control_owner_ref").presence
      response = Syrus::Host::RuntimeControlLease.with_input_control(runtime_session, owner: owner, owner_ref: owner_ref) do |lease|
        # Keep this lookup explicit for the operator path: it is mirrored as
        # the provider's exact ownership predicate, while the host critical
        # section makes the predicate and delivery atomic against takeover.
        lease = user_input_lease_for(runtime_session, owner_ref) if owner == "user"
        if lease
          deliver_input(runtime_session, event, lease)
        end
      end

      unless response
        Syrus::Host::RuntimeControlLease.audit_input_rejected!(runtime_session: runtime_session, event: event)
        return { error: "lease_required", delivered: false,
                 message: I18n.t("server.runtime_relay.lease_required", owner: owner) }
      end

      response
    end

    # Core calls this about every 8 seconds while the Runtime panel (or any
    # client) is watching the stream. It starts the worker's video streamer
    # when this is the first call and renews its lease otherwise, so the
    # streamer stops by itself once viewers go away. The video state is kept in
    # metadata (`video`) for the panel; while it is `degraded` (idb video keeps
    # failing) a screenshot is filed into `latest_frame_url` so the panel never
    # goes blank.
    def stream_keepalive(session_id)
      runtime_session = find_runtime_session(session_id)
      return nil if runtime_session.state.in?(%w[failed stopping stopped])
      return nil unless runtime_session.metadata["simulator_udid"].present?

      status = call_handler(runtime_session, "watch_video", {}, deadline: LIVENESS_DEADLINE).to_h
      record_video_state!(runtime_session, status)
      capture_fallback_frame(runtime_session) if status["state"] == "degraded"
      status
    rescue ActiveRecord::RecordNotFound
      nil
    rescue Syrus::Host::RuntimeRelay::RemoteError, *UNREACHABLE => e
      Rails.logger.warn("[Ios::RuntimeSessionProvider] video keepalive ##{session_id}: #{e.class}: #{e.message}")
      nil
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

    # Releases this session's worker-side device claim. Session stop never
    # shuts a simulator down because a separate Run may be using the same
    # worker device; the host-idle reaper checks both Runs and sessions before
    # shutdown. A pre-booted device's companion stops after its final claim.
    def stop_session(session_id)
      runtime_session = find_runtime_session(session_id)
      return true if runtime_session.relay_worker_key.blank?

      params = { simulator_udid: runtime_session.metadata["simulator_udid"] }.compact
      params[:review] = true if runtime_session.run_id && !runtime_session.chat_session_id
      begin
        call_handler(runtime_session, "stop_session", params, deadline: CALL_DEADLINE)
      ensure
        # The worker-local source and DerivedData go with the session.
        Syrus::Host::RuntimeSourceDelivery.release!(worker_key: runtime_session.relay_worker_key, session: runtime_session.id)
      end
      true
    rescue ActiveRecord::RecordNotFound
      true
    rescue Syrus::Host::RuntimeRelay::RemoteError, *RELAY_ERRORS => e
      Rails.logger.warn("[Ios::RuntimeSessionProvider] stop_session ##{session_id} could not reach the worker: #{e.class}: #{e.message}")
      false
    end

    private

    def decodable_png?(bytes)
      require "vips"

      # libvips loads lazily. Reading the average visits every scanline
      # without keeping a second, uncompressed screenshot in memory.
      Vips::Image.pngload_buffer(bytes, access: :sequential, fail_on: :error).avg
      true
    rescue LoadError => e
      raise Syrus::Host::RuntimeSessionRegistry::ConfigurationError, "Simulator screenshot validation requires libvips: #{e.message}"
    rescue Vips::Error
      false
    end

    def record_video_state!(runtime_session, status)
      video = status.slice(*VIDEO_METADATA_KEYS)
      return if runtime_session.metadata["video"] == video

      record_metadata!(runtime_session, "video" => video)
    end

    def capture_fallback_frame(runtime_session)
      captured_at = runtime_session.latest_frame_at
      return if captured_at && captured_at > FALLBACK_SCREENSHOT_INTERVAL.seconds.ago

      snapshot(runtime_session)
    end

    def user_input_lease_for(runtime_session, owner_ref)
      runtime_session.runtime_control_leases.active.held_by("user").where(owner_ref: owner_ref).for_mode("input").first
    end

    # Evidence is recorded before delivery, so an event that fails on the
    # worker (malformed, stale ref) is still on the lease's audit trail.
    def deliver_input(runtime_session, event, lease)
      lease.record_input!(event)
      result = call_handler(runtime_session, "input", { event: event }, deadline: INPUT_DEADLINE)
      result.to_h.symbolize_keys.merge(delivered: true)
    rescue Syrus::Host::RuntimeRelay::RemoteError => e
      structured_error(e).merge(delivered: false)
    end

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

    def deliver_source(worker_key, runtime_session, workspace_path)
      Syrus::Host::RuntimeSourceDelivery.ensure!(
        worker_key: worker_key, session: runtime_session.id, workspace_path: workspace_path.to_s, deadline: SOURCE_DELIVERY_DEADLINE
      )
    end

    def source_metadata(delivery)
      { WORKER_SOURCE_PATH_KEY => delivery.local_path, "delivered_source_fingerprint" => delivery.fingerprint }
    end

    # Best effort: dropping source left behind by sessions that vanished must
    # never fail a start.
    def sweep_orphaned_sources(worker_key)
      Syrus::Host::RuntimeSourceDelivery.sweep!(worker_key: worker_key)
    rescue StandardError => e
      Rails.logger.warn("[Ios::RuntimeSessionProvider] source sweep on #{worker_key}: #{e.class}: #{e.message}")
    end

    # RPC carrying the facts the worker needs: the WORKER-LOCAL source path
    # (never the web host's workspace_ref) and device.
    def call_handler(runtime_session, method, params, deadline:)
      metadata = runtime_session.metadata
      base = { workspace_path: metadata[WORKER_SOURCE_PATH_KEY], simulator_udid: metadata["simulator_udid"] }.compact
      relay_for(runtime_session).call(HANDLER_KEY, method, base.merge(params), session: runtime_session.id, deadline: deadline)
    end

    # Merge into the fresh row so a stale copy cannot clobber the startup
    # operation's own bookkeeping.
    def record_metadata!(runtime_session, values)
      update = lambda do
        runtime_session.reload
        runtime_session.update!(metadata: runtime_session.metadata.merge(values))
      end
      worker_key = values["relay_worker_key"].presence || runtime_session.relay_worker_key
      return update.call unless worker_key

      Syrus::Host::RuntimeRelay.with_worker_resource_lock(worker_key, &update)
    end

    def structured_error(error)
      { error: error.code, message: error.message, retryable: error.respond_to?(:retryable) ? error.retryable : false }
    end
  end
end
