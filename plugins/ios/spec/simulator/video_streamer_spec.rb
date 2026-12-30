require "rails_helper"
require_relative "fakes"

# Live video against a fake driver that scripts what `idb video-stream` would
# produce, and a fake clock. Real idb video was not exercised.
RSpec.describe Ios::Simulator::VideoStreamer do
  include IosSimulatorFakes

  lease_cases = FormalConformance.cases("video_lease")

  FRAME = "\xFF\xD8frame\xFF\xD9".b

  # A clock the streamer's sleeper advances, so backoff and lease lapse run instantly.
  let(:time) { [ 0.0 ] }
  let(:clock) { -> { time.first } }
  let(:sleeper) { ->(seconds) { time[0] += seconds } }
  let(:driver) { IosSimulatorFakes::FakeDriver.new(devices: []) }
  let(:context) { IosSimulatorFakes::FakeContext.new("77") }
  let(:config) { described_class::Config.new(fps: 10, max_dimension: 960, quality: 0.6) }
  let(:pixel_size) { -> { [ 1170, 2532 ] } } # a portrait iPhone
  let(:streamer) do
    described_class.new(driver: driver, udid: "U", context: context, config: config, pixel_size: pixel_size,
                        thread_factory: IosSimulatorFakes::INLINE_THREADS, clock: clock, sleeper: sleeper)
  end

  def advance(seconds) = -> { time[0] += seconds }

  describe "Config.from_env" do
    it "uses defaults, parses the knobs and clamps out-of-range values" do
      expect(described_class::Config.from_env({})).to eq(described_class::Config.new(fps: 10, max_dimension: 960, quality: 0.6))
      parsed = described_class::Config.from_env("SYRUS_IOS_VIDEO_FPS" => "24", "SYRUS_IOS_VIDEO_MAX_DIMENSION" => "1280", "SYRUS_IOS_VIDEO_QUALITY" => "0.8")
      expect(parsed).to eq(described_class::Config.new(fps: 24, max_dimension: 1280, quality: 0.8))
      clamped = described_class::Config.from_env("SYRUS_IOS_VIDEO_FPS" => "500", "SYRUS_IOS_VIDEO_MAX_DIMENSION" => "10", "SYRUS_IOS_VIDEO_QUALITY" => "junk")
      expect(clamped).to eq(described_class::Config.new(fps: 30, max_dimension: 240, quality: 0.6))
    end
  end

  it "pushes JPEG frames with codec metadata, asking idb for a bounded size and quality" do
    driver.video_runs = [ [ FRAME, advance(0.2), FRAME ] ]

    streamer.start

    expect(context).to be_detached
    expect(context.media.map { |m| m.slice(:codec, :key, :data) }).to eq([ { codec: "mjpeg", key: true, data: FRAME } ] * 2)
    expect(context.media.map { |m| m[:ts] }).to all(eq(1_700_000_000_000))
    # 960 / 2532 long edge, JPEG quality as configured, rate as configured.
    expect(driver.video_calls.first).to include(fps: 10, quality: 0.6, codec: :mjpeg)
    expect(driver.video_calls.first[:scale]).to be_within(0.001).of(0.379)
  end

  it "omits the scale when the screen already fits, or its size is unknown" do
    driver.video_runs = [ [ FRAME ], [ FRAME ] ]
    small = described_class.new(driver: driver, udid: "U", context: context, config: config, pixel_size: -> { [ 640, 480 ] },
                                thread_factory: IosSimulatorFakes::INLINE_THREADS, clock: clock, sleeper: sleeper)
    small.start
    expect(driver.video_calls.first[:scale]).to be_nil

    driver.video_runs = [ [ FRAME ] ]
    broken = described_class.new(driver: driver, udid: "U", context: context, config: config, pixel_size: -> { raise Ios::Simulator::CommandFailed, "idb" },
                                 thread_factory: IosSimulatorFakes::INLINE_THREADS, clock: clock, sleeper: sleeper)
    broken.start
    expect(driver.video_calls.last[:scale]).to be_nil
  end

  it "discards frames that arrive faster than the frame-rate cap" do
    config5 = described_class::Config.new(fps: 5, max_dimension: 960, quality: 0.6)
    capped = described_class.new(driver: driver, udid: "U", context: context, config: config5, pixel_size: pixel_size,
                                 thread_factory: IosSimulatorFakes::INLINE_THREADS, clock: clock, sleeper: sleeper)
    # 20 frames/s offered to a 5 fps cap: every fourth frame is kept.
    driver.video_runs = [ Array.new(8) { [ FRAME, advance(0.05) ] }.flatten ]

    capped.start

    expect(context.media.size).to eq(2)
  end

  it "drops oversize frames instead of queueing them" do
    driver.video_runs = [ [ "\xFF\xD8".b + ("x" * (described_class::MAX_FRAME_BYTES + 1)).b + "\xFF\xD9".b, advance(0.2), FRAME ] ]

    streamer.start

    expect(context.media.map { |m| m[:data] }).to eq([ FRAME ])
    expect(streamer.status["dropped"]).to eq(1)
  end

  it "reports live while frames flow, and stopped once the lease lapses" do
    states = []
    driver.video_runs = [ [ FRAME, -> { states << streamer.state } ] ]

    streamer.start

    expect(states).to eq([ "live" ])
    expect(streamer.state).to eq("stopped")
    expect(time.first).to be >= described_class::LEASE_TTL
  end

  describe "backpressure" do
    it "drops frames, never queues them, while the relay's media outbox is half full" do
      context.pressure = { queued: 16, capacity: 32, dropped: 0 }
      driver.video_runs = [ [ FRAME, advance(0.2), FRAME, advance(0.2), FRAME ] ]

      streamer.start

      expect(context.media).to be_empty
      expect(streamer.status["dropped"]).to eq(3)
    end

    it "steps down fps, size and quality after a run of drops, then recovers frames at the lower level" do
      context.pressure = { queued: 30, capacity: 32, dropped: 5 }
      congested = Array.new(described_class::DROPS_BEFORE_DOWNSHIFT) { [ FRAME, advance(0.2) ] }.flatten
      driver.video_runs = [ congested, [ -> { context.pressure = nil }, FRAME ] ]

      streamer.start

      first, second = driver.video_calls
      expect(second[:fps]).to be < first[:fps]
      expect(second[:quality]).to be < first[:quality]
      expect(second[:scale]).to be < first[:scale]
      expect(context.media.map { |m| m[:data] }).to eq([ FRAME ])
    end

    it "never steps below the last level" do
      context.pressure = { queued: 30, capacity: 32, dropped: 5 }
      congested = Array.new(described_class::DROPS_BEFORE_DOWNSHIFT) { [ FRAME, advance(0.2) ] }.flatten
      driver.video_runs = Array.new(8) { congested }

      streamer.start

      expect(streamer.level).to eq(described_class::MAX_LEVEL)
    end
  end

  describe "failures" do
    it "restarts with exponential backoff and resumes streaming" do
      starts = []
      record_start = -> { starts << clock.call }
      driver.video_runs = [
        [ record_start, Ios::Simulator::CommandFailed.new("idb died") ],
        [ record_start, Ios::Simulator::CommandTimeout.new("stalled") ],
        [ record_start, FRAME ]
      ]

      streamer.start

      expect(context.media.pluck(:data)).to eq([ FRAME ])
      expect(starts.each_cons(2).map { |earlier, later| later - earlier }).to eq([ 1.0, 2.0 ])
      expect(streamer.status["restarts"]).to be >= 2
      expect(streamer.status).not_to have_key("last_error")
    end

    it "turns degraded after repeated failures and keeps retrying until the lease lapses" do
      states = []
      failing = Ios::Simulator::DeviceNotBooted.new("device U is not booted")
      driver.video_runs = Array.new(10) { [ failing ] }
      keeper = nil
      sleeper_with_state = ->(seconds) { states << keeper.state; time[0] += seconds }
      keeper = described_class.new(driver: driver, udid: "U", context: context, config: config, pixel_size: pixel_size,
                                   thread_factory: IosSimulatorFakes::INLINE_THREADS, clock: clock, sleeper: sleeper_with_state)
      keeper.start

      expect(states.uniq).to eq([ "restarting", "degraded" ])
      expect(states.first).to eq("restarting")
      expect(driver.video_calls.size).to be > described_class::FAST_RESTARTS
      expect(keeper.status["last_error"]).to eq(failing.message)
    end

    it "stops retrying when the context is cancelled (connection lost)" do
      driver.video_runs = [ [ FRAME, -> { context.cancelled = true }, FRAME ] ]

      streamer.start

      expect(context.media.size).to eq(1)
      expect(driver.video_calls.size).to eq(1)
      expect(streamer).not_to be_running
    end
  end

  describe "lifecycle" do
    it "stops promptly on stop!" do
      driver.video_runs = [ [ FRAME, -> { streamer.stop! }, advance(0.2), FRAME ] ]

      streamer.start

      expect(context.media.size).to eq(1)
      expect(driver.video_calls.size).to eq(1)
    end

    it "keeps running while the lease is renewed" do
      driver.video_runs = [ [ FRAME, advance(20), -> { streamer.renew! }, advance(20), FRAME ] ]

      streamer.start

      expect(context.media.size).to eq(2)
    end

    it "stops by the lease deadline plus the driver's idle timeout" do
      driver_idle_timeout = 7.0
      driver.video_runs = [ [ FRAME, advance(described_class::LEASE_TTL), advance(driver_idle_timeout) ] ]

      streamer.start

      expect(streamer.state).to eq("stopped")
      expect(time.first).to be <= described_class::LEASE_TTL + driver_idle_timeout
      expect(driver.video_calls.size).to eq(1)
    end

    lease_cases.each do |example|
      it "matches the lease oracle for a final keepalive at #{example.fetch('lastKeepalive')}" do
        time[0] = example.fetch("lastKeepalive").to_f
        bounded = described_class.new(
          driver: driver, udid: "U", context: context,
          config: config, pixel_size: pixel_size,
          thread_factory: IosSimulatorFakes::INLINE_THREADS,
          clock: clock, sleeper: sleeper
        )
        elapsed = example.fetch("driverReturnedAt") - example.fetch("lastKeepalive")
        driver.video_runs = [ [ advance(elapsed) ] ]

        bounded.start

        expect(bounded.state == "stopped").to eq(example.fetch("stopped"))
        expect(time.first.to_i).to eq(example.fetch("stoppedAt"))
        expect(driver.video_calls.size).to eq(example.fetch("driverCalls"))
      end
    end
  end
end
