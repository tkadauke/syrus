require "json"

# Fakes for the iOS runtime session specs. Nothing here runs a simulator, simctl,
# idb or xcodebuild; behaviour that depends on them is covered only by these fakes.
module IosSimulatorFakes
  Result = Ios::Simulator::CommandRunner::Result

  # Records driver calls; devices are mutable so specs can change state.
  class FakeDriver < Ios::Simulator::Driver
    Companions = Struct.new(:running, :stopped, :fail_with) do
      def ensure_running(udid)
        raise fail_with if fail_with

        running << udid unless running.include?(udid)
        "localhost:9000"
      end

      def stop(udid) = stopped << udid
    end

    attr_reader :calls, :devices, :companions, :video_calls
    # One entry per `video_stream` call, consumed in order (none left: the stream
    # ends at once). An entry is an Array of: a String (a frame), an Exception
    # (raised), or a Proc (run between frames, e.g. to advance a fake clock).
    attr_accessor :video_runs
    attr_accessor :screenshot_bytes, :terminate_error, :launch_error, :elements, :on_describe

    def initialize(devices:)
      @devices = devices
      @calls = []
      @companions = Companions.new([], [], nil)
      @screenshot_bytes = "\x89PNG-fake".b
      @video_runs = []
      @video_calls = []
    end

    def video_stream(udid, codec: :mjpeg, fps: 15, scale: nil, quality: nil)
      @calls << [ :video_stream, udid ]
      @video_calls << { fps: fps, scale: scale, quality: quality, codec: codec }
      Array(@video_runs.shift).each do |item|
        case item
        when Exception then raise item
        when Proc then item.call
        else yield Frame.new(codec: codec, data: item, sequence: @video_calls.size, at: Time.at(1_700_000_000))
        end
      end
      nil
    end

    def list_devices = @devices

    def create_device(template, name:)
      template.with(udid: SecureRandom.uuid, name: name, state: "Shutdown").tap { |device| @devices << device }
    end

    def delete_device(udid)
      shutdown(udid)
      @devices.reject! { |device| device.udid == udid }
    end

    def boot(udid)
      @calls << [ :boot, udid ]
      set_state(udid, "Booted")
    end

    def wait_booted(udid, timeout: 120) = (@calls << [ :wait_booted, udid ]) && true

    def shutdown(udid)
      @calls << [ :shutdown, udid ]
      @companions.stop(udid)
      set_state(udid, "Shutdown")
    end

    def install(udid, app_path) = (@calls << [ :install, udid, app_path ]) && true

    def launch(udid, bundle_id, args: [], env: {})
      @calls << [ :launch, udid, bundle_id, args, env ]
      raise launch_error if launch_error

      4242
    end

    def terminate(udid, bundle_id)
      @calls << [ :terminate, udid, bundle_id ]
      raise terminate_error if terminate_error

      true
    end

    def screenshot(udid) = (@calls << [ :screenshot, udid ]) && @screenshot_bytes

    # The accessibility tree; `on_describe` lets a spec change the screen between reads.
    def describe_ui(udid)
      @calls << [ :describe_ui, udid ]
      on_describe&.call(self)
      @elements || []
    end

    def tap(udid, x, y) = (@calls << [ :tap, udid, x, y ]) && true
    def swipe(udid, fx, fy, tx, ty, duration: 0.3) = (@calls << [ :swipe, udid, fx, fy, tx, ty, duration ]) && true
    def type_text(udid, text) = (@calls << [ :type_text, udid, text ]) && true
    def press_button(udid, button) = (@calls << [ :press_button, udid, button ]) && true
    def press_key(udid, code) = (@calls << [ :press_key, udid, code ]) && true

    private

    def set_state(udid, state)
      @devices = @devices.map { |d| d.udid == udid ? d.with(state: state) : d }
      true
    end
  end

  # A minimal PNG header (signature + IHDR) of the given pixel size.
  def self.png(width, height)
    "\x89PNG\r\n\x1a\n".b + [ 13 ].pack("N") + "IHDR".b + [ width, height ].pack("NN") + "\x08\x06\x00\x00\x00".b
  end

  def self.fixture_elements
    Ios::Simulator::Parsers.idb_ui_elements(File.read(File.expand_path("../fixtures/simulator/idb_describe_all.json", __dir__)))
  end

  def self.device(udid, name: "iPhone 16", state: "Shutdown", runtime: "iOS 18.2", available: true)
    Ios::Simulator::Driver::Device.new(udid: udid, name: name, state: state, runtime: runtime, available: available)
  end

  # Answers `call` (one-shot commands) and `stream` (chunked output) from
  # canned rules keyed on argv.first(2) / argv.
  class FakeRunner
    attr_reader :calls, :streams

    def initialize
      @calls = []
      @streams = []
      @call_rules = []
      @stream_rules = []
    end

    def on_call(matcher, stdout: "", stderr: "", exit_status: 0)
      @call_rules.unshift [ matcher, ->(argv) { Result.new(argv: argv, stdout: stdout, stderr: stderr, exit_status: exit_status, truncated: false) } ]
    end

    # The block runs when the stream starts and returns the chunks to yield; it
    # may raise to simulate a failure.
    def on_stream(matcher, &block)
      @stream_rules.unshift [ matcher, block ]
    end

    def call(argv, **opts)
      @calls << [ argv, opts ]
      _, rule = @call_rules.find { |matcher, _| matches?(matcher, argv) }
      rule ? rule.call(argv) : Result.new(argv: argv, stdout: "", stderr: "", exit_status: 0, truncated: false)
    end

    def stream(argv, **opts)
      @streams << [ argv, opts ]
      _, rule = @stream_rules.find { |matcher, _| matches?(matcher, argv) }
      Array(rule&.call(argv)).each { |chunk| yield chunk }
      nil
    end

    private

    def matches?(matcher, argv) = matcher.is_a?(Regexp) ? argv.join(" ").match?(matcher) : argv.include?(matcher)
  end

  # What a relay handler sees while serving one request.
  class FakeContext
    attr_reader :session, :emitted
    attr_accessor :cancelled

    def initialize(session, emitted: [])
      @session = session
      @emitted = emitted
      @cancelled = false
    end

    def remaining = 30.0
    def cancelled? = @cancelled
    def media
      @media ||= []
    end

    # Overridable: what the daemon's media outbox looks like to a producer.
    attr_writer :pressure

    def media_pressure = @pressure || { queued: 0, capacity: 32, dropped: 0 }
    def detach! = (@detached = true)
    def detached? = @detached ? true : false
    def emit_media(codec:, ts:, key:, data:, seq: nil) = media << { codec: codec, ts: ts, key: key, data: data, seq: seq || media.size + 1 }
    def emit_bytes(data, stream: "log", encoding: "text", **) = @emitted << { seq: @emitted.size + 1, stream: stream, encoding: encoding, data: data }
  end

  # A relay whose "worker" is a real RelayHandler invoked in process, so provider
  # specs exercise provider -> relay -> handler -> driver end to end.
  class FakeRelay
    attr_reader :calls, :chunks
    attr_accessor :connected

    # `source_handler` stands in for the core `runtime_source` handler on the
    # worker (a RuntimeRelay::SourceHandler over a worker-local temp store).
    attr_reader :source_handler

    def initialize(handler, source_handler: nil)
      @handler = handler
      @source_handler = source_handler
      @connected = true
      @calls = []
      @chunks = []
    end

    def connected? = @connected

    def call(handler_key, method, params = {}, session: nil, deadline: 30)
      @calls << { handler: handler_key, method: method, params: params, session: session, deadline: deadline }
      raise Syrus::Host::RuntimeRelay::Disconnected, "worker is not connected" unless @connected

      target = handler_key == "runtime_source" ? @source_handler : @handler
      raise ArgumentError, "no #{handler_key} handler in this fake relay" unless target

      result = target.call(method, JSON.parse(JSON.generate(params)), FakeContext.new(session.to_s, emitted: @chunks))
      JSON.parse(JSON.generate(result))
    end

    def read_bytes(_session_ref, cursor: 0, limit: 200)
      page = @chunks.select { |c| c[:seq] > cursor }.first(limit)
      { chunks: page, cursor: page.last&.fetch(:seq) || cursor, truncated: false }
    end
  end

  InlineThread = Struct.new(:killed) do
    def kill = (self.killed = true)
  end

  # Runs the handler's log-stream thread body inline so specs are deterministic.
  INLINE_THREADS = lambda do |&block|
    block.call
    InlineThread.new(false)
  end
end
