require "base64"
require "monitor"
require "set"
require_relative "errors"
require_relative "build_config"
require_relative "idb_simctl_driver"
require_relative "command_runner"
require_relative "screen"
require_relative "snapshots"
require_relative "input_event"
require_relative "video_streamer"

module Ios
  module Simulator
    # The daemon-side half of the `ios_simulator` runtime session provider.
    # Registered with the runtime relay's handler registry on the Mac worker;
    # every provider call reaches it as `call(method, params, context)`.
    #
    # It owns only what cannot live on the server: the device, its
    # idb_companion, `xcodebuild`, and a rolling `log stream`. Everything the
    # server must remember (UDID, whether this session booted the device, the
    # installed app) is returned to the provider, which stores it on the
    # RuntimeSession and sends it back on later calls, so a daemon restart loses
    # only the log tail.
    #
    # Logs: build output is pushed to the relay's byte channel as it happens.
    # `log stream` output is buffered here (bounded) and pushed by
    # `flush_logs`, which the provider calls before it reads the byte channel.
    #
    # Live video: `watch_video` starts (or renews the lease of) the session's
    # VideoStreamer, which pushes MJPEG frames on the media channel; see
    # VideoStreamer for the lifecycle and the cost limits.
    #
    # Verification status: exercised only against fake drivers and runners.
    class RelayHandler
      HANDLER_KEY = "ios_simulator".freeze
      REVIEW_PREFIX = "Syrus-Review-".freeze
      METHODS = %w[start_session start_review_session session_live build launch snapshot flush_logs stop_session inspect input watch_video stop_video].freeze

      LOG_BUFFER_LINES = 5_000
      BUILD_TAIL_LINES = 60
      MAX_CHUNK_BYTES = 48 * 1024
      MAX_SCREENSHOT_BYTES = 3 * 1024 * 1024
      BUILD_IDLE_TIMEOUT = 15 * 60
      LOG_STREAM_IDLE_TIMEOUT = 60 * 60
      ENV_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/

      # One session's daemon-side state.
      class SessionState
        attr_reader :lines
        attr_accessor :log_thread, :emitted

        def initialize
          @lines = []
          @first = 0 # absolute index of lines.first
          @emitted = 0 # absolute index of the next line to flush
          @monitor = Monitor.new
        end

        def append(line)
          @monitor.synchronize do
            @lines << line
            if @lines.size > LOG_BUFFER_LINES
              @lines.shift
              @first += 1
            end
          end
        end

        # Lines not yet flushed, advancing the flush mark (a reader that fell
        # behind the buffer skips ahead).
        def take_unflushed
          @monitor.synchronize do
            @emitted = [ @emitted, @first ].max
            pending = @lines[(@emitted - @first)..] || []
            @emitted = @first + @lines.size
            pending
          end
        end
      end

      DeviceClaim = Data.define(:sessions, :managed)

      def self.shared
        @shared ||= new
      end

      attr_reader :driver

      INSPECT_POLL_INTERVAL = 0.25
      MAX_SNAPSHOT_RECORD_ATTEMPTS = 4
      MAX_WAIT_MS = 30_000
      DEFAULT_WAIT_MS = 5_000

      def initialize(driver: IdbSimctlDriver.new, runner: CommandRunner.new, thread_factory: Thread.method(:new),
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, sleeper: ->(seconds) { sleep(seconds) },
                     video_config: nil, video_thread_factory: nil)
        @driver = driver
        @video_config = video_config
        @video_thread_factory = video_thread_factory || thread_factory
        @videos = {}
        @clock = clock
        @sleeper = sleeper
        @snapshots = Snapshots.new
        @runner = runner
        @thread_factory = thread_factory
        @sessions = {}
        @device_claims = {}
        @claimed_devices = {}
        @lock = Mutex.new
      end

      def call(method, params, context)
        name = method.to_s
        raise Syrus::Host::RuntimeRelay::RemoteError.new("unknown ios_simulator method #{name}", code: "unknown_method") unless METHODS.include?(name)

        params = (params || {}).to_h.stringify_keys
        send("handle_#{name}", params, context)
      rescue Error => e
        message = e.details[:output_tail].present? ? "#{e.message}\n#{e.details[:output_tail]}" : e.message
        raise Syrus::Host::RuntimeRelay::RemoteError.new(message, code: e.code, retryable: e.is_a?(CommandTimeout))
      end

      # Teardown hook for tests and daemon shutdown.
      def reset!
        states = @lock.synchronize do
          @device_claims.clear
          @claimed_devices.clear
          @sessions.values.tap { @sessions.clear }
        end
        states.each { |state| state.log_thread&.kill }
        videos = @lock.synchronize { @videos.values.tap { @videos.clear } }
        videos.each(&:stop!)
      end

      private

      def review_device_name(ref)
        "#{REVIEW_PREFIX}#{safe_ref(ref)}"
      end

      def handle_start_review_session(params, context)
        handle_start_session(params, context, review: true)
      end

      def handle_start_session(params, context, review: false)
        ref = session_ref(context, params)
        private_device = nil
        device, booted_by_session, companion = @lock.synchronize do
          udid = params["udid"].presence
          selected = udid ? find_device!(udid) : pick_device(params)
          if review
            private_device = @driver.create_device(selected, name: review_device_name(ref))
            selected = private_device
          end
          booted_before = selected.booted?
          unless booted_before
            @driver.boot(selected.udid)
            @driver.wait_booted(selected.udid, timeout: [ context_remaining(context, 120), 300 ].min)
          end
          companion = ensure_companion(selected.udid)
          claim_device(ref, selected.udid, managed: !booted_before)
          [ selected, !booted_before, companion ]
        end
        start_log_stream(ref, device.udid)

        {
          "simulator_udid" => device.udid, "device_name" => device.name, "os" => device.runtime,
          "booted_by_session" => booted_by_session, "companion_address" => companion
        }
      rescue StandardError
        if private_device
          @lock.synchronize { release_device(ref, private_device.udid) }
          @driver.delete_device(private_device.udid)
        end
        raise
      end

      def handle_session_live(params, _context)
        udid = require_udid!(params)
        device = @driver.list_devices.find { |d| d.udid == udid }
        booted = !device.nil? && device.booted?
        companion = booted && begin
          ensure_companion(udid)
          true
        rescue Error
          false
        end
        { "booted" => booted, "companion" => companion ? true : false, "live" => booted && companion ? true : false }
      end

      def handle_build(params, context)
        udid = require_udid!(params)
        workspace = require_workspace!(params)
        ref = session_ref(context, params)
        plan = BuildConfig.resolve(workspace, params)
        derived_data = File.join(workspace, ".syrus", "DerivedData", "ios-runtime-#{safe_ref(ref)}")
        argv = [
          "xcodebuild", "build", *plan.container_flags, "-scheme", plan.scheme,
          "-destination", "platform=iOS Simulator,id=#{udid}", "-derivedDataPath", derived_data,
          *plan.extra_arguments, "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO"
        ]
        run_build(argv, context, ref, workspace)

        app_path = find_app(derived_data) or raise BuildFailed.new(
          "xcodebuild succeeded but produced no .app under #{derived_data}/Build/Products", scheme: plan.scheme
        )
        @driver.install(udid, app_path)
        { "app_path" => app_path, "bundle_id" => bundle_id_for(app_path), "derived_data_path" => derived_data,
          "scheme" => plan.scheme, "installed" => true }
      end

      def handle_launch(params, _context)
        udid = require_udid!(params)
        bundle_id = params["bundle_id"].presence || (params["app_path"].present? && bundle_id_for(params["app_path"])) or
          raise InvalidConfiguration.new("no bundle id: build the app first or pass bundle_id")
        env = launch_env(params["env"])
        begin
          @driver.terminate(udid, bundle_id) # relaunch when it is already running
        rescue CommandFailed
          nil # not running
        end
        pid = @driver.launch(udid, bundle_id, args: Array(params["args"]).map(&:to_s), env: env)
        { "bundle_id" => bundle_id, "pid" => pid, "launched" => true }
      end

      def handle_snapshot(params, _context)
        udid = require_udid!(params)
        png = @driver.screenshot(udid)
        if png.bytesize > MAX_SCREENSHOT_BYTES
          raise OutputTooLarge.new("screenshot is #{png.bytesize} bytes; the relay carries at most #{MAX_SCREENSHOT_BYTES}", limit: MAX_SCREENSHOT_BYTES)
        end

        { "content_type" => "image/png", "byte_size" => png.bytesize, "png_base64" => Base64.strict_encode64(png) }
      end

      # Starts live video for the session, or renews its lease when it is
      # already running. Answers at once with the streamer's status; frames
      # follow on the media channel. A streamer whose connection dropped (its
      # context was cancelled) is replaced.
      def handle_watch_video(params, context)
        udid = require_udid!(params)
        ref = session_ref(context, params)
        streamer = @lock.synchronize do
          unless @claimed_devices[ref] == udid
            raise InvalidConfiguration.new("simulator session #{ref} is not active")
          end

          current = @videos[ref]
          if current&.running?
            current.renew!
            current
          else
            current&.stop!
            @videos[ref] = VideoStreamer.new(
              driver: @driver, udid: udid, context: context, config: @video_config || VideoStreamer::Config.from_env,
              pixel_size: -> { Screen.png_dimensions(@driver.screenshot(udid)) }, thread_factory: @video_thread_factory,
              clock: @clock, sleeper: @sleeper
            ).start
          end
        end
        streamer.status
      end

      def handle_stop_video(params, context)
        discard_video(session_ref(context, params))
        { "stopped" => true }
      end

      def discard_video(ref) = @lock.synchronize { @videos.delete(ref) }&.stop!

      # Pushes buffered `log stream` lines onto the byte channel.
      def handle_flush_logs(params, context)
        state = state_for(session_ref(context, params))
        lines = state ? state.take_unflushed : []
        emit_lines(context, lines, "log")
        { "flushed_lines" => lines.size }
      end

      def handle_stop_session(params, context)
        udid = params["simulator_udid"].presence || params["udid"].presence
        ref = session_ref(context, params)
        state, shutdown = @lock.synchronize do
          state = @sessions.delete(ref)
          udid ||= @claimed_devices[ref] if params["review"]
          release = release_device(ref, udid)
          begin
            @driver.companions.stop(udid) if release == :companion && @driver.respond_to?(:companions)
          rescue DeviceNotBooted
            nil
          end
          [ state, false ]
        end
        state&.log_thread&.kill
        discard_video(ref)
        # A lost start reply leaves a local claim. A daemon restart leaves
        # the persisted UDID. Never delete by name alone.
        if params["review"] && udid && @driver.list_devices.any? { |d| d.udid == udid && d.name == review_device_name(ref) }
          @driver.delete_device(udid)
          shutdown = true
        end

        { "stopped" => true, "shutdown" => shutdown }
      end

      # Device claims live in the relay process, beside the device operations
      # they serialize. `managed` belongs to the device, not the session that
      # happened to boot it. Session stop never shuts a shared device down: only the
      # host-idle reaper can also prove that no separate Run is using it.
      def claim_device(ref, udid, managed:)
        previous = @claimed_devices[ref]
        @device_claims[previous]&.sessions&.delete(ref) if previous && previous != udid
        claim = @device_claims[udid] ||= DeviceClaim.new(sessions: Set.new, managed: false)
        @device_claims[udid] = claim.with(managed: claim.managed || managed)
        @device_claims[udid].sessions << ref
        @claimed_devices[ref] = udid
      end

      def release_device(ref, requested_udid)
        udid = @claimed_devices.delete(ref)
        return false unless udid && udid == requested_udid

        claim = @device_claims[udid]
        return false unless claim

        claim.sessions.delete(ref)
        return false if claim.sessions.any?

        @device_claims.delete(udid)
        claim.managed ? :managed : :companion
      end

      # The accessibility tree with stable refs, plus the screen's geometry.
      # Optional waits (`wait_for_text`, `wait_for_change` + `after_generation`,
      # `quiet_ms`; all given conditions must hold) poll until satisfied or
      # `timeout_ms` passes, then answer with the latest snapshot either way.
      def handle_inspect(params, context)
        udid = require_udid!(params)
        ref = session_ref(context, params)
        text = params["wait_for_text"].to_s.presence
        after = params["after_generation"].presence&.then { |v| Integer(v, exception: false) }
        change = after && ActiveModel::Type::Boolean.new.cast(params["wait_for_change"] != false)
        quiet = params["quiet_ms"].presence&.then { |v| Float(v, exception: false) }&.clamp(0, MAX_WAIT_MS)
        waiting = text || change || quiet
        timeout = waiting ? wait_timeout(params, context) : 0

        started = @clock.call
        recorded = nil
        record_attempts = 0
        screen = nil
        satisfied = nil
        loop do
          elements = @driver.describe_ui(udid)
          now = @clock.call
          observation = @snapshots.track(ref, elements, now: now)
          screen = Screen.from_elements(elements, scale: observation.scale)
          satisfied = !waiting || wait_satisfied?(elements, screen, observation, now, text: text, after: change ? after : nil, quiet: quiet)
          if satisfied || now - started >= timeout || cancelled?(context)
            screen = measure_scale(udid, elements, observation.scale)
            recorded = @snapshots.record(ref, elements, screen, now: @clock.call, observed_at: observation)
            break if recorded

            record_attempts += 1
            if cancelled?(context) || record_attempts >= MAX_SNAPSHOT_RECORD_ATTEMPTS
              raise CommandTimeout.new("inspect could not record a current snapshot because concurrent screen reads kept replacing it")
            end
          end

          @sleeper.call(INSPECT_POLL_INTERVAL)
        end
        state, tree, stats = recorded

        response = {
          "snapshot_token" => state.token, "generation" => state.generation, "screen" => screen.to_h,
          "element_count" => stats[:count], "truncated" => stats[:truncated], "elements" => tree,
          "ref_note" => "refs are valid only until the next runtime_inspect or runtime_input call"
        }
        if waiting
          response["wait"] = { "satisfied" => satisfied ? true : false, "timed_out" => !satisfied,
                               "elapsed_ms" => ((@clock.call - started) * 1000).round }
        end
        response
      end

      # One input event: validated and translated against the live screen, then
      # delivered. The provider has already enforced the control lease. Refs are
      # invalidated whether or not delivery succeeded.
      def handle_input(params, context)
        udid = require_udid!(params)
        ref = session_ref(context, params)
        planned = InputEvent.for(params["event"])
        begin
          surface = planned.needs_surface? ? input_surface(udid, ref) : nil
          planned.deliver(@driver, udid, surface).merge("delivered" => true, "type" => planned.name)
        ensure
          @snapshots.invalidate(ref)
        end
      end

      # Geometry and ref lookup for one event. A tree that changed structurally
      # since the last snapshot drops the refs first, so a ref from before the
      # change is rejected rather than tapping whatever moved under it.
      def input_surface(udid, ref)
        elements = @driver.describe_ui(udid)
        observation = @snapshots.track(ref, elements, now: @clock.call)
        screen = Screen.from_elements(elements, scale: observation.scale)
        InputEvent::Surface.new(
          screen: screen,
          frames: ->(r, token) { @snapshots.frame_for(ref, r, token: token, fingerprint: observation.fingerprint) }
        )
      end

      def wait_timeout(params, context)
        requested = params["timeout_ms"].presence&.then { |v| Float(v, exception: false) } || DEFAULT_WAIT_MS
        budget = [ requested.clamp(0, MAX_WAIT_MS) / 1000.0, context_remaining(context, 30) - 2.0 ].min
        [ budget, 0 ].max
      end

      def wait_satisfied?(elements, screen, state, now, text:, after:, quiet:)
        return false if text && !text_visible?(elements, screen, text)
        return false if after && state.generation <= after
        return false if quiet && (now - state.changed_at) * 1000 < quiet

        true
      end

      def text_visible?(elements, screen, text)
        needle = text.downcase
        Snapshots.walk(elements) do |e|
          frame = e.frame
          next unless frame && frame[:width].to_f.positive? && frame[:x] < screen.width && frame[:y] < screen.height
          return true if [ e.label, e.value, e.identifier ].any? { |field| field.to_s.downcase.include?(needle) }
        end
        false
      end

      # Screenshot pixels give the device scale; without them (a driver that
      # cannot screenshot) the last known scale, else 1, applies.
      def measure_scale(udid, elements, last_scale)
        png = begin
          @driver.screenshot(udid)
        rescue Error
          nil
        end
        Screen.from_elements(elements, scale: last_scale, png: png)
      end

      def cancelled?(context) = context.respond_to?(:cancelled?) && context.cancelled?

      # -- devices --

      # The reserved name survives daemon restarts, unlike in-memory claims.
      def shared_devices
        @driver.list_devices.reject { |device| device.name.start_with?(REVIEW_PREFIX) }
      end

      def find_device!(udid)
        shared_devices.find { |d| d.udid == udid && d.available } or
          raise DeviceNotFound.new("no available simulator with UDID #{udid}", udid: udid)
      end

      # An already booted device that matches wins (nothing to boot, and the
      # grader's tests likely use it); otherwise the newest matching runtime.
      def pick_device(params)
        plan = device_plan(params)
        candidates = shared_devices.select { |d| d.available && d.runtime.to_s.start_with?("iOS") }
        candidates = candidates.select { |d| d.name.casecmp?(plan[:name]) } if plan[:name]
        candidates = candidates.select { |d| d.runtime.to_s.delete_prefix("iOS").strip.start_with?(plan[:os]) } if plan[:os]
        if candidates.empty?
          raise DeviceNotFound.new("no available iOS simulator matches #{[ plan[:name], plan[:os] && "iOS #{plan[:os]}" ].compact.join(' ').presence || 'the request'}",
                                   device_name: plan[:name], os_version: plan[:os])
        end

        candidates.max_by { |d| [ d.booted? ? 1 : 0, version_key(d.runtime) ] }
      end

      def device_plan(params)
        name = params["device_name"].presence
        os = params["os_version"].presence
        if (name.nil? || os.nil?) && params["workspace_path"].present?
          begin
            plan = BuildConfig.resolve(params["workspace_path"], params)
            name ||= plan.device_name
            os ||= plan.os_version
          rescue InvalidConfiguration
            nil # no buildable project declared: fall back to any iOS device
          end
        end
        { name: name, os: os&.to_s }
      end

      def version_key(runtime) = runtime.to_s.scan(/\d+/).map(&:to_i)

      def ensure_companion(udid)
        return nil unless @driver.respond_to?(:companions)

        @driver.companions.ensure_running(udid)
      end

      # -- build --

      def run_build(argv, context, ref, workspace)
        tail = []
        # Output is redacted one complete line at a time: a secret split across
        # runner chunks is reassembled in +carry+ before it is matched, and
        # neither the byte channel nor the structured-error tail sees raw text.
        carry = +""
        pending = +""
        take_line = lambda do |line|
          clean = redact(line)
          tail << clean.chomp
          tail.shift if tail.size > BUILD_TAIL_LINES
          pending << clean
        end
        flush = lambda do
          emit_text(context, pending, "build") unless pending.empty?
          pending = +""
        end
        cancelled = false
        begin
          @runner.stream(argv, idle_timeout: BUILD_IDLE_TIMEOUT, timeout: context_remaining(context, BUILD_IDLE_TIMEOUT), workdir: workspace) do |chunk|
            carry << chunk.to_s.dup.force_encoding("UTF-8").scrub
            while (index = carry.index("\n"))
              take_line.call(carry.slice!(0..index))
            end
            # A line with no newline yet is held back, except it must not grow without bound.
            take_line.call(carry.slice!(0..)) if carry.bytesize >= MAX_CHUNK_BYTES
            flush.call
            if context.respond_to?(:cancelled?) && context.cancelled?
              cancelled = true
              break
            end
          end
        rescue CommandFailed => e
          take_line.call(carry.slice!(0..)) unless carry.empty?
          flush.call
          raise BuildFailed.new("xcodebuild failed (exit #{e.details[:exit_status]})", exit_status: e.details[:exit_status], output_tail: tail.join("\n"))
        ensure
          take_line.call(carry.slice!(0..)) unless carry.empty?
          flush.call
        end
        raise BuildFailed.new("build cancelled: the call's deadline passed", output_tail: tail.join("\n")) if cancelled
      end

      def redact(text) = Syrus::Host::CommandRedactor.redact(text.to_s)

      def find_app(derived_data)
        Dir.glob(File.join(derived_data, "Build", "Products", "*-iphonesimulator", "*.app"))
          .reject { |path| File.basename(path).end_with?("-Runner.app") }
          .min_by { |path| [ path.length, path ] }
      end

      def bundle_id_for(app_path)
        result = @runner.call([ "plutil", "-extract", "CFBundleIdentifier", "raw", "-o", "-", File.join(app_path, "Info.plist") ], timeout: 15)
        value = result.stdout.to_s.strip
        raise InvalidOutput.new("could not read CFBundleIdentifier from #{app_path}") if !result.success? || value.empty?

        value
      end

      def launch_env(raw)
        env = raw.is_a?(Hash) ? raw.stringify_keys : {}
        bad = env.keys.reject { |key| key.match?(ENV_NAME) }
        raise InvalidConfiguration.new("invalid environment variable name(s): #{bad.join(', ')}") if bad.any?

        env
      end

      # -- logs --

      def start_log_stream(ref, udid)
        state = @lock.synchronize { @sessions[ref] ||= SessionState.new }
        state.log_thread&.kill
        argv = [ "xcrun", "simctl", "spawn", udid, "log", "stream", "--style", "compact" ]
        state.log_thread = @thread_factory.call do
          Thread.current.report_on_exception = false
          carry = +""
          @runner.stream(argv, idle_timeout: LOG_STREAM_IDLE_TIMEOUT) do |chunk|
            carry << chunk.to_s.dup.force_encoding("UTF-8").scrub
            while (index = carry.index("\n"))
              state.append(redact(carry.slice!(0..index).chomp))
            end
          end
        rescue Error => e
          state.append(redact("[log stream ended: #{e.message}]"))
        end
      end

      def state_for(ref) = @lock.synchronize { @sessions[ref] }

      def emit_lines(context, lines, stream)
        return if lines.empty?

        emit_text(context, lines.map { |line| "#{line}\n" }.join, stream)
      end

      def emit_text(context, text, stream)
        piece = +""
        text.scrub.each_char do |char|
          if piece.bytesize + char.bytesize > MAX_CHUNK_BYTES
            context.emit_bytes(piece, stream: stream, encoding: "text")
            piece = +""
          end
          piece << char
        end
        context.emit_bytes(piece, stream: stream, encoding: "text") unless piece.empty?
      end

      # -- plumbing --

      def session_ref(context, params)
        (context.respond_to?(:session) && context.session.presence || params["session"].presence || "default").to_s
      end

      def safe_ref(ref) = ref.gsub(/[^A-Za-z0-9_-]/, "_")

      def require_udid!(params)
        params["simulator_udid"].presence || params["udid"].presence or
          raise InvalidConfiguration.new("no simulator UDID: start the session first")
      end

      def require_workspace!(params)
        params["workspace_path"].presence or raise InvalidConfiguration.new("workspace_path is required")
      end

      def context_remaining(context, fallback)
        context.respond_to?(:remaining) ? [ context.remaining.ceil, 1 ].max : fallback
      end
    end
  end
end
