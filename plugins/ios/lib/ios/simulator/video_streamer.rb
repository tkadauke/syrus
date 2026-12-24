require "monitor"
require_relative "errors"
require_relative "screen"

module Ios
  module Simulator
    # One session's live video: runs the driver's `video_stream`, rate-limits and
    # sheds frames, and pushes each JPEG onto the relay media channel.
    #
    # Lifecycle is lease-based. The server calls `watch_video` while it has
    # viewers (core's stream keepalive), and every call renews the lease; when
    # the lease lapses, the session stops, or the relay connection drops, the
    # `idb video-stream` process is stopped. Nothing here needs an explicit
    # "last viewer left" signal.
    #
    # Cost control (all bounded, nothing queues without limit):
    #   * the stream is asked for at most `fps` frames, `max_dimension` pixels
    #     on the long edge (idb --scale-factor) and JPEG `quality`; frames that
    #     still arrive faster than `fps` are discarded;
    #   * a frame is dropped, not queued, while the relay's media outbox is more
    #     than half full; a run of drops steps the stream DOWN one level (lower
    #     fps, smaller, lower quality) by restarting it;
    #   * a failing stream restarts with exponential backoff; after
    #     FAST_RESTARTS failures in a row the state is `degraded` (the server
    #     then falls back to periodic screenshots) while retries continue at the
    #     slowest backoff until the lease lapses.
    #
    # Verification status: exercised only against a fake driver.
    class VideoStreamer
      Config = Data.define(:fps, :max_dimension, :quality) do
        DEFAULTS = { fps: 10, max_dimension: 960, quality: 0.6 }.freeze
        RANGES = { fps: 1..30, max_dimension: 240..2048, quality: 0.1..1.0 }.freeze

        # Worker-local knobs: SYRUS_IOS_VIDEO_FPS, SYRUS_IOS_VIDEO_MAX_DIMENSION,
        # SYRUS_IOS_VIDEO_QUALITY. Unset or unparsable values use the default;
        # out-of-range values are clamped.
        def self.from_env(env = ENV)
          values = DEFAULTS.to_h do |name, default|
            raw = env["SYRUS_IOS_VIDEO_#{name.to_s.upcase}"]
            parsed = raw.to_s.strip.empty? ? nil : Float(raw, exception: false)
            range = RANGES.fetch(name)
            value = (parsed || default).clamp(range.begin, range.end)
            [ name, default.is_a?(Integer) ? value.round : value.to_f ]
          end
          new(**values)
        end
      end

      LEASE_TTL = 25 # seconds; the server renews about every 8
      MAX_LEVEL = 3
      DROPS_BEFORE_DOWNSHIFT = 20
      FAST_RESTARTS = 4
      BACKOFF = [ 1.0, 2.0, 4.0, 8.0, 15.0 ].freeze
      MAX_FRAME_BYTES = 1_500_000 # relay media payload limit is 2 MiB before base64
      SLEEP_SLICE = 0.5

      attr_reader :state, :level

      # driver:      responds to #video_stream(udid, codec:, fps:, scale:, quality:)
      # context:     the relay request context that started it; detached so it
      #              lives as long as the connection (see Daemon::Context#detach!)
      # pixel_size:  -> [width, height] of the screen in pixels, or nil
      def initialize(driver:, udid:, context:, config:, pixel_size: -> { nil }, thread_factory: Thread.method(:new),
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, sleeper: ->(seconds) { sleep(seconds) })
        @driver = driver
        @udid = udid
        @context = context
        @config = config
        @pixel_size = pixel_size
        @thread_factory = thread_factory
        @clock = clock
        @sleeper = sleeper
        @monitor = Monitor.new
        @state = "starting"
        @level = 0
        @stop = false
        @lease_until = @clock.call + LEASE_TTL
        @frames = 0
        @dropped = 0
        @restarts = 0
        @last_error = nil
        @thread = nil
        @context.detach! if @context.respond_to?(:detach!)
      end

      def start
        @thread = @thread_factory.call do
          Thread.current.report_on_exception = false if Thread.current.respond_to?(:report_on_exception=)
          run
        end
        self
      end

      def renew! = @monitor.synchronize { @lease_until = @clock.call + LEASE_TTL }
      def stop! = @monitor.synchronize { @stop = true }

      # A streamer is reusable only while its thread runs on a live connection.
      def running? = !stopped? && !@context.cancelled? && @state != "stopped"

      def status
        @monitor.synchronize do
          { "state" => @state, "level" => @level, "fps" => effective_fps, "frames" => @frames, "dropped" => @dropped,
            "restarts" => @restarts, "last_error" => @last_error }.compact
        end
      end

      private

      def run
        failures = 0
        until finished?
          began_frames = @frames
          outcome = stream_once
          break if finished?

          if outcome == :downshift
            @restarts += 1
            next
          end
          failures = @frames > began_frames ? 1 : failures + 1
          @restarts += 1
          set_state(failures > FAST_RESTARTS ? "degraded" : "restarting")
          pause(BACKOFF[[ failures - 1, BACKOFF.size - 1 ].min])
        end
      ensure
        set_state("stopped")
      end

      # One `video_stream` run. => :downshift, :ended, or :failed.
      def stream_once
        consecutive_drops = 0
        last_emit = nil
        outcome = :ended
        @driver.video_stream(@udid, codec: :mjpeg, fps: effective_fps, scale: scale_for_level, quality: quality_for_level) do |frame|
          break if finished?

          now = @clock.call
          next if last_emit && now - last_emit < 0.9 / effective_fps # frame-rate cap

          if shed?(frame)
            @dropped += 1
            consecutive_drops += 1
            if consecutive_drops >= DROPS_BEFORE_DOWNSHIFT && @level < MAX_LEVEL
              @level += 1
              outcome = :downshift
              break
            end
            next
          end

          consecutive_drops = 0
          last_emit = now
          emit(frame)
          set_state("live") if @state != "live"
        end
        outcome
      rescue Error => e
        @last_error = e.message.to_s.truncate(300)
        :failed
      end

      def shed?(frame)
        return true if frame.data.bytesize > MAX_FRAME_BYTES

        pressure = @context.respond_to?(:media_pressure) ? @context.media_pressure : nil
        pressure && pressure[:queued] * 2 >= pressure[:capacity]
      end

      def emit(frame)
        @context.emit_media(codec: "mjpeg", ts: (frame.at.to_f * 1000).to_i, key: true, data: frame.data)
        @frames += 1
        @last_error = nil
      end

      def finished? = @monitor.synchronize { @stop || @clock.call >= @lease_until } || @context.cancelled?
      def stopped? = @monitor.synchronize { @stop } || @context.cancelled?

      def set_state(value) = @monitor.synchronize { @state = value }

      # Sleeps in slices so a lapsed lease or stop is noticed promptly.
      def pause(seconds)
        deadline = @clock.call + seconds
        until finished? || @clock.call >= deadline
          @sleeper.call([ SLEEP_SLICE, deadline - @clock.call ].min.clamp(0.001, SLEEP_SLICE))
        end
      end

      def effective_fps = [ (@config.fps * (0.6**@level)).round, 2 ].max.clamp(1, @config.fps)

      def quality_for_level = [ (@config.quality - (0.1 * @level)).round(2), 0.3 ].max.clamp(0.1, 1.0)

      # idb's --scale-factor: the long edge fits max_dimension at level 0, then
      # shrinks by a quarter per level. 1.0 (omitted) when the size is unknown.
      def scale_for_level
        @base_scale ||= begin
          pixels = @pixel_size.call
          pixels ? [ @config.max_dimension.to_f / pixels.max, 1.0 ].min : 1.0
        rescue Error
          1.0
        end
        scale = (@base_scale * (0.75**@level)).round(3)
        scale >= 1.0 ? nil : scale
      end
    end
  end
end
