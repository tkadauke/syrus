require "rails_helper"
require "tmpdir"
require_relative "fakes"

# Verified only against recorded fixtures and a fake runner / fake executables.
# No real simulator, simctl or idb is available.
RSpec.describe Ios::Simulator::IdbSimctlDriver do
  R = Ios::Simulator::CommandRunner::Result

  # Records argv and answers from a queue of canned results keyed by argv matcher.
  class FakeRunner
    attr_reader :calls, :streams

    def initialize
      @calls = []
      @streams = []
      @rules = []
      @stream_chunks = []
      @stream_error = nil
    end

    def on(matcher, stdout: "", stderr: "", exit_status: 0, truncated: false, &block)
      @rules << [ matcher, block || ->(_argv) { R.new(argv: [], stdout: stdout, stderr: stderr, exit_status: exit_status, truncated: truncated) } ]
    end

    def stream_chunks(chunks, error: nil)
      @stream_chunks = chunks
      @stream_error = error
    end

    def call(argv, **opts)
      @calls << [ argv, opts ]
      _, rule = @rules.find { |matcher, _| matcher.is_a?(Regexp) ? argv.join(" ").match?(matcher) : argv.include?(matcher) }
      rule ? rule.call(argv) : R.new(argv: argv, stdout: "", stderr: "", exit_status: 0, truncated: false)
    end

    def stream(argv, **opts)
      @streams << [ argv, opts ]
      @stream_chunks.each { |chunk| yield chunk }
      raise @stream_error if @stream_error
    end
  end

  let(:udid) { "6B1E0C1A-0000-4000-8000-000000000001" }
  let(:runner) { FakeRunner.new }
  let(:companions) { IosSimulatorFakes::FakeDriver::Companions.new([], [], nil) }
  let(:now) { Time.utc(2026, 1, 2, 3, 4, 5) }
  let(:driver) { described_class.new(runner: runner, companions: companions, clock: -> { now }) }

  def fixture(name) = File.read(File.expand_path("../fixtures/simulator/#{name}", __dir__))

  def last_argv = runner.calls.last.first

  it "lists devices through simctl" do
    runner.on("list", stdout: fixture("simctl_list_devices.json"))

    expect(driver.list_devices.map(&:name)).to include("iPhone 15")
    expect(last_argv).to eq(%w[xcrun simctl list -j devices])
  end

  it "creates a blank device of the template type and runtime, then removes only that device" do
    runner.on("list", stdout: fixture("simctl_list_devices.json"))
    fresh = "6B1E0C1A-0000-4000-8000-000000000099"
    runner.on("create", stdout: "#{fresh}\n")
    device = driver.create_device(driver.list_devices.first, name: "Review")
    expect(last_argv).to eq(%w[xcrun simctl create Review com.apple.CoreSimulator.SimDeviceType.iPhone-15 com.apple.CoreSimulator.SimRuntime.iOS-17-5])
    expect(device.udid).to eq(fresh)
    expect(device).not_to be_booted
    driver.delete_device(fresh)
    expect(runner.calls.last(2).map(&:first)).to eq([ %w[xcrun simctl shutdown] << fresh, %w[xcrun simctl delete] << fresh ])
  end

  describe "lifecycle" do
    it "boots, tolerates an already-booted device, and waits with bootstatus" do
      expect(driver.boot(udid)).to be(true)
      runner.on("boot", stderr: "Unable to boot device in current state: Booted", exit_status: 149)
      expect(driver.boot(udid)).to be(true)

      driver.wait_booted(udid, timeout: 90)
      expect(last_argv).to eq([ "xcrun", "simctl", "bootstatus", udid, "-b" ])
      expect(runner.calls.last.last[:timeout]).to eq(90)
    end

    it "stops the companion before shutting down and tolerates a shut-down device" do
      runner.on("shutdown", stderr: "Unable to shutdown device in current state: Shutdown", exit_status: 164)

      expect(driver.shutdown(udid)).to be(true)
      expect(companions.stopped).to include(udid)
    end

    it "installs, launches (returning the pid) and terminates" do
      driver.install(udid, "/tmp/App.app")
      expect(last_argv).to eq([ "xcrun", "simctl", "install", udid, "/tmp/App.app" ])
      expect(runner.calls.last.last[:timeout]).to eq(300)

      runner.on("launch", stdout: "com.example.app: 777\n")
      expect(driver.launch(udid, "com.example.app", args: [ "-flag", 1 ])).to eq(777)
      expect(last_argv).to eq([ "xcrun", "simctl", "launch", udid, "com.example.app", "-flag", "1" ])

      driver.terminate(udid, "com.example.app")
      expect(last_argv).to eq([ "xcrun", "simctl", "terminate", udid, "com.example.app" ])
    end
  end

  describe "idb operations" do
    it "taps and swipes against the device's companion" do
      driver.tap(udid, 100.0, 200.5)
      expect(last_argv).to eq([ "idb", "ui", "tap", "100", "200.5", "--udid", udid, "--companion", "localhost:9000" ])

      driver.swipe(udid, 1, 2, 3, 4, duration: 0.5)
      expect(last_argv).to eq([ "idb", "ui", "swipe", "1", "2", "3", "4", "--duration", "0.5", "--udid", udid, "--companion", "localhost:9000" ])
    end

    it "passes typed text after `--` so leading dashes are not flags" do
      driver.type_text(udid, "-hello world")

      expect(last_argv).to eq([ "idb", "ui", "text", "--udid", udid, "--companion", "localhost:9000", "--", "-hello world" ])
    end

    it "presses known buttons and rejects unknown ones" do
      driver.press_button(udid, :home)
      expect(last_argv.first(4)).to eq(%w[idb ui button HOME])
      expect { driver.press_button(udid, "volume") }.to raise_error(ArgumentError)
    end

    it "presses hardware keyboard keys by HID code and rejects out-of-range codes" do
      driver.press_key(udid, 40)
      expect(last_argv.first(4)).to eq(%w[idb ui key 40])
      expect { driver.press_key(udid, 999) }.to raise_error(ArgumentError)
    end

    it "describes the accessibility tree from recorded output" do
      runner.on("describe-all", stdout: fixture("idb_describe_all.json"))

      expect(driver.describe_ui(udid).map(&:label)).to eq(%w[Settings Search General])
    end

    it "returns screenshot bytes written by idb and removes the temp file" do
      png = "\x89PNG\r\n\x1a\nDATA".b
      path = nil
      runner.on("screenshot") do |argv|
        path = argv[2]
        File.binwrite(path, png)
        R.new(argv: argv, stdout: "", stderr: "", exit_status: 0, truncated: false)
      end

      expect(driver.screenshot(udid)).to eq(png)
      expect(File.exist?(path)).to be(false)
    end

    it "raises InvalidOutput when idb produced no screenshot" do
      expect { driver.screenshot(udid) }.to raise_error(Ios::Simulator::InvalidOutput)
    end
  end

  describe "video_stream" do
    it "yields complete MJPEG frames with codec metadata" do
      a = "\xFF\xD8aa\xFF\xD9".b
      b = "\xFF\xD8bbb\xFF\xD9".b
      runner.stream_chunks([ a.byteslice(0, 3), a.byteslice(3..) + b ])

      frames = driver.video_stream(udid, codec: :mjpeg, fps: 10).to_a

      expect(frames.map(&:data)).to eq([ a, b ])
      expect(frames.map(&:sequence)).to eq([ 1, 2 ])
      expect(frames.map(&:codec)).to all(eq(:mjpeg))
      expect(frames.first.at).to eq(now)
      expect(runner.streams.last.first).to eq([ "idb", "video-stream", "--fps", "10", "--format", "mjpeg", "--udid", udid, "--companion", "localhost:9000" ])
    end

    it "passes idb's scale and JPEG quality when asked" do
      runner.stream_chunks([ "\xFF\xD8a\xFF\xD9".b ])

      driver.video_stream(udid, codec: :mjpeg, fps: 8, scale: 0.4, quality: 0.5).to_a

      expect(runner.streams.last.first).to eq([ "idb", "video-stream", "--fps", "8", "--format", "mjpeg", "--scale-factor", "0.4",
                                                "--compression-quality", "0.5", "--udid", udid, "--companion", "localhost:9000" ])
    end

    it "passes h264 chunks through untouched" do
      runner.stream_chunks([ "\x00\x00\x00\x01abc".b ])

      frame = driver.video_stream(udid, codec: :h264).first

      expect(frame.codec).to eq(:h264)
      expect(frame.data).to eq("\x00\x00\x00\x01abc".b)
    end

    it "rejects unsupported codecs" do
      expect { driver.video_stream(udid, codec: :vp9) }.to raise_error(ArgumentError)
    end

    it "maps a stream failure on a shut-down device to DeviceNotBooted" do
      runner.stream_chunks([], error: Ios::Simulator::CommandFailed.new("x", stderr: "Invalid device state"))

      expect { driver.video_stream(udid) { |_| } }.to raise_error(Ios::Simulator::DeviceNotBooted)
    end
  end

  describe "logs" do
    it "bounds output and passes the start time" do
      runner.on("log", stdout: "line one\nline two\n", truncated: true)

      result = driver.logs(udid, since: Time.utc(2026, 1, 2, 3, 0, 0), limit_bytes: 1000)

      expect(result).to eq(lines: [ "line one", "line two" ], truncated: true)
      expect(last_argv).to eq([ "xcrun", "simctl", "spawn", udid, "log", "show", "--style", "compact", "--start", "2026-01-02 03:00:00" ])
      expect(runner.calls.last.last).to include(max_output: 1000, overflow: :truncate)
    end
  end

  describe "structured errors" do
    it "maps a shut-down device to DeviceNotBooted" do
      runner.on("launch", stderr: "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):\nUnable to lookup in current state: Shutdown", exit_status: 1)

      expect { driver.launch(udid, "com.example.app") }.to raise_error(Ios::Simulator::DeviceNotBooted) { |e| expect(e.code).to eq("device_not_booted") }
    end

    it "maps an unreachable companion to CompanionNotRunning" do
      runner.on("tap", stderr: "grpc._channel._InactiveRpcError: failed to connect to all addresses", exit_status: 1)

      expect { driver.tap(udid, 1, 1) }.to raise_error(Ios::Simulator::CompanionNotRunning)
    end

    it "reports a companion that cannot start on a shut-down device as DeviceNotBooted" do
      companions.fail_with = Ios::Simulator::CompanionNotRunning.new("exited")
      runner.on("list", stdout: fixture("simctl_list_devices.json"))

      expect { driver.tap("6B1E0C1A-0000-4000-8000-000000000002", 1, 1) }.to raise_error(Ios::Simulator::DeviceNotBooted)
    end

    it "keeps other failures as CommandFailed with exit status and stderr" do
      runner.on("terminate", stderr: "something else", exit_status: 7)

      expect { driver.terminate(udid, "x") }.to raise_error(Ios::Simulator::CommandFailed) { |e| expect(e.details).to include(exit_status: 7, stderr: "something else") }
    end

    it "propagates ToolMissing from the runner" do
      allow(runner).to receive(:call).and_raise(Ios::Simulator::ToolMissing.new("no xcrun"))

      expect { driver.list_devices }.to raise_error(Ios::Simulator::ToolMissing)
    end
  end

  describe "with fake executables on disk" do
    it "drives a fake xcrun end to end through the real CommandRunner" do
      Dir.mktmpdir do |dir|
        xcrun = File.join(dir, "xcrun")
        File.write(xcrun, "#!/bin/sh\ncat #{File.expand_path('../fixtures/simulator/simctl_list_devices.json', __dir__)}\n")
        File.chmod(0o755, xcrun)
        real = described_class.new(xcrun_path: xcrun, companions: companions)

        devices = JSON.parse(fixture("simctl_list_devices.json")).fetch("devices").values.grep(Array).flatten
        expect(real.list_devices.map(&:udid)).to match_array(devices.filter_map { |device| device["udid"] })
      end
    end

    it "reports a missing idb binary as ToolMissing" do
      real = described_class.new(idb_path: "/nonexistent/idb", companions: companions)

      expect { real.tap(udid, 1, 1) }.to raise_error(Ios::Simulator::ToolMissing)
    end
  end

  it "keeps the base driver interface unimplemented rather than silently succeeding" do
    expect { Ios::Simulator::Driver.new.tap(udid, 1, 1) }.to raise_error(Ios::Simulator::UnsupportedOperation)
  end
end
