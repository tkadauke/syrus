require "rails_helper"
require "tmpdir"
require_relative "fakes"

# Covered only against fake drivers and runners: no simulator, simctl, idb or
# xcodebuild is available to the suite.
RSpec.describe Ios::Simulator::RelayHandler do
  include IosSimulatorFakes

  let(:udid) { "AAAA-1111" }
  let(:other_udid) { "BBBB-2222" }
  let(:driver) do
    IosSimulatorFakes::FakeDriver.new(devices: [
      IosSimulatorFakes.device(udid, name: "iPhone 16", runtime: "iOS 18.2"),
      IosSimulatorFakes.device(other_udid, name: "iPhone 16", runtime: "iOS 17.5"),
      IosSimulatorFakes.device("CCCC-3333", name: "Apple Watch", runtime: "watchOS 11.0")
    ])
  end
  let(:runner) { IosSimulatorFakes::FakeRunner.new }
  let(:handler) { described_class.new(driver: driver, runner: runner, thread_factory: IosSimulatorFakes::INLINE_THREADS) }
  let(:context) { IosSimulatorFakes::FakeContext.new("77") }
  let(:workspace) { Dir.mktmpdir("ios-runtime-ws") }

  after { FileUtils.rm_rf(workspace) }

  def write_project(scheme_destination: nil)
    FileUtils.mkdir_p(File.join(workspace, "App.xcodeproj"))
    return unless scheme_destination

    File.write(File.join(workspace, ".syrus.yml"), YAML.dump(
      "grade" => [ { "type" => "xcodebuild", "project" => "App.xcodeproj", "scheme" => "App", "destination" => scheme_destination } ]
    ))
  end

  def remote_error
    yield
    nil
  rescue Syrus::Host::RuntimeRelay::RemoteError => e
    e
  end

  describe "start_session" do
    it "boots the newest matching iOS device and records that this session booted it" do
      result = handler.call("start_session", { "device_name" => "iPhone 16" }, context)

      expect(result).to include("simulator_udid" => udid, "booted_by_session" => true, "device_name" => "iPhone 16", "os" => "iOS 18.2")
      expect(driver.calls).to include([ :boot, udid ], [ :wait_booted, udid ])
      expect(driver.companions.running).to eq([ udid ])
    end

    it "honours the OS version and defaults to the xcodebuild grader's destination" do
      write_project(scheme_destination: "platform=iOS Simulator,name=iPhone 16,OS=17.5")

      result = handler.call("start_session", { "workspace_path" => workspace }, context)

      expect(result["simulator_udid"]).to eq(other_udid)
      expect(handler.call("start_session", { "os_version" => "18.2", "device_name" => "iPhone 16" }, context)["simulator_udid"]).to eq(udid)
    end

    it "reuses an already booted device without claiming ownership of it" do
      driver.boot(other_udid)
      driver.calls.clear

      result = handler.call("start_session", { "device_name" => "iPhone 16" }, context)

      expect(result).to include("simulator_udid" => other_udid, "booted_by_session" => false)
      expect(driver.calls).not_to include([ :boot, other_udid ])
    end

    it "reports a structured device_not_found error" do
      error = remote_error { handler.call("start_session", { "device_name" => "iPhone 99" }, context) }

      expect(error.code).to eq("device_not_found")
    end

    it "starts a log stream whose lines are buffered for flush_logs" do
      runner.on_stream(/log stream/) { [ "line one\nline ", "two\n" ] }
      handler.call("start_session", { "device_name" => "iPhone 16" }, context)

      expect(runner.streams.first.first).to eq([ "xcrun", "simctl", "spawn", udid, "log", "stream", "--style", "compact" ])
      expect(handler.call("flush_logs", {}, context)).to eq("flushed_lines" => 2)
      expect(context.emitted.map { |c| [ c[:stream], c[:data] ] }).to eq([ [ "log", "line one\nline two\n" ] ])
      expect(handler.call("flush_logs", {}, context)).to eq("flushed_lines" => 0)
    end

    it "serializes two starts so only one session records booting their shared device", :ci_only do
      contexts = [ IosSimulatorFakes::FakeContext.new("77"), IosSimulatorFakes::FakeContext.new("78") ]
      results = Queue.new

      callers = contexts.map do |session_context|
        ->(barrier) do
          barrier.wait(:start)
          results << handler.call("start_session", { "device_name" => "iPhone 16" }, session_context)
        end
      end
      run_concurrent_writers(callers, timeout: 60, barrier_timeout: 60, checkout_connections: false)

      starts = 2.times.map { results.pop }
      expect(starts.map { |result| result["simulator_udid"] }).to all(eq(udid))
      expect(starts.count { |result| result["booted_by_session"] }).to eq(1)
      expect(driver.calls.count { |call| call == [ :boot, udid ] }).to eq(1)
    end
  end

  it "never falls back to a shared device when review creation fails" do
    driver.boot(udid)
    allow(driver).to receive(:create_device).and_raise(Ios::Simulator::CommandFailed, "creation failed")
    expect(remote_error { handler.call("start_review_session", {}, context) }.code).to eq("command_failed")
    expect(driver.companions.running).to be_empty
  end

  it "removes the disposable device on failed review startup" do
    original_devices = driver.list_devices.dup
    driver.companions.fail_with = Ios::Simulator::CompanionNotRunning.new("failed to connect")
    expect(remote_error { handler.call("start_review_session", {}, context) }.code).to eq("idb_companion_not_running")
    expect(driver.list_devices).to match_array(original_devices)
    expect(driver.calls).not_to include([ :shutdown, udid ])
  end

  it "separates two reviews and preserves isolation across relay restarts" do
    first = handler.call("start_review_session", {}, context).fetch("simulator_udid")
    second = handler.call("start_review_session", {}, IosSimulatorFakes::FakeContext.new("78")).fetch("simulator_udid")
    expect(first).not_to eq(second)
    handler.reset!
    expect(remote_error { handler.call("start_session", { udid: first }, context) }.code).to eq("device_not_found")
    handler.call("stop_session", { simulator_udid: second, review: true }, context)
    expect(driver.list_devices.map(&:udid)).to include(first, second)
    handler.call("stop_session", { simulator_udid: first, review: true }, context)
    expect(driver.list_devices.map(&:udid)).to include(second)
    expect(driver.list_devices.map(&:udid)).not_to include(first)
  end

  it "rejects a project symlink that resolves outside the delivered tree" do
    File.symlink(File.dirname(workspace), File.join(workspace, "App.xcodeproj"))
    params = { workspace_path: workspace, simulator_udid: udid, project: "App.xcodeproj", scheme: "App" }
    expect(remote_error { handler.call("build", params, context) }.code).to eq("invalid_configuration")
    expect(runner.streams).to be_empty
  end

  describe "session_live" do
    it "is live when the device is booted and the companion answers" do
      driver.boot(udid)

      expect(handler.call("session_live", { "simulator_udid" => udid }, context)).to eq("booted" => true, "companion" => true, "live" => true)
    end

    it "is not live when the device is shut down or the companion cannot start" do
      expect(handler.call("session_live", { "simulator_udid" => udid }, context)["live"]).to be false

      driver.boot(udid)
      driver.companions.fail_with = Ios::Simulator::CompanionNotRunning.new("down")
      expect(handler.call("session_live", { "simulator_udid" => udid }, context)).to include("booted" => true, "live" => false)
    end
  end

  describe "log redaction" do
    it "redacts secrets in simulator log lines before they reach the byte channel" do
      runner.on_stream(/log stream/) { [ "app env GITHUB=ghp_logsecret999\n", "pass=hunter2 PASSWORD=abc\n" ] }
      handler.call("start_session", { "device_name" => "iPhone 16" }, context)
      handler.call("flush_logs", {}, context)

      data = context.emitted.map { |c| c[:data] }.join
      expect(data).not_to include("ghp_logsecret999")
      expect(data).to include("[REDACTED]")
    end
  end

  describe "build" do
    let(:derived) { File.join(workspace, ".syrus/DerivedData/ios-runtime-77") }

    before do
      write_project(scheme_destination: "platform=iOS Simulator,name=iPhone 16,OS=18.2")
      runner.on_stream("xcodebuild") do |_argv|
        app = File.join(derived, "Build/Products/Debug-iphonesimulator/App.app")
        FileUtils.mkdir_p(app)
        FileUtils.mkdir_p(File.join(derived, "Build/Products/Debug-iphonesimulator/AppUITests-Runner.app"))
        [ "Compiling A.swift\n", "** BUILD SUCCEEDED **\n" ]
      end
      runner.on_call("plutil", stdout: "com.example.App\n")
    end

    it "builds for the session's device into an isolated DerivedData path, installs, and streams output" do
      result = handler.call("build", { "workspace_path" => workspace, "simulator_udid" => udid }, context)

      argv = runner.streams.first.first
      expect(argv.first(2)).to eq(%w[xcodebuild build])
      expect(argv).to include("-project", File.join(workspace, "App.xcodeproj"), "-scheme", "App",
        "-destination", "platform=iOS Simulator,id=#{udid}", "-derivedDataPath", derived, "CODE_SIGNING_ALLOWED=NO")
      expect(result).to include("bundle_id" => "com.example.App", "installed" => true,
        "app_path" => File.join(derived, "Build/Products/Debug-iphonesimulator/App.app"))
      expect(driver.calls).to include([ :install, udid, result["app_path"] ])
      expect(context.emitted.map { |c| c[:stream] }.uniq).to eq([ "build" ])
      expect(context.emitted.map { |c| c[:data] }.join).to include("BUILD SUCCEEDED")
    end

    it "redacts secrets in build output, including ones split across runner chunks" do
      runner.on_stream("xcodebuild") do |_argv|
        FileUtils.mkdir_p(File.join(derived, "Build/Products/Debug-iphonesimulator/App.app"))
        [ "clone https://x-access-token:sekr", "et123@github.com/o/r.git\n", "token ghp_abcdefSECRET0123\n" ]
      end
      handler.call("build", { "workspace_path" => workspace, "simulator_udid" => udid }, context)

      emitted = context.emitted.map { |c| c[:data] }.join
      expect(emitted).not_to include("sekret123", "ghp_abcdefSECRET0123")
      expect(emitted).to include("[REDACTED]")
    end

    it "redacts the output tail carried by a build failure" do
      runner.define_singleton_method(:stream) do |argv, **opts, &block|
        @streams << [ argv, opts ]
        block.call("error: token ghp_leakedtoken123 rejected\n")
        raise Ios::Simulator::CommandFailed.new("exited with 65", exit_status: 65)
      end
      error = remote_error { handler.call("build", { "workspace_path" => workspace, "simulator_udid" => udid }, context) }

      expect(error.code).to eq("build_failed")
      expect(error.message).not_to include("ghp_leakedtoken123")
      expect(error.message).to include("[REDACTED]")
    end

    it "lets call options override the grader declaration" do
      handler.call("build", { "workspace_path" => workspace, "simulator_udid" => udid, "scheme" => "Other" }, context)

      expect(runner.streams.first.first).to include("Other")
    end

    it "surfaces a build failure as a structured error carrying the output tail, without installing" do
      runner.on_stream("xcodebuild") { |_argv| raise Ios::Simulator::CommandFailed.new("exited with 65", exit_status: 65) }
      error = remote_error { handler.call("build", { "workspace_path" => workspace, "simulator_udid" => udid }, context) }

      expect(error.code).to eq("build_failed")
      expect(error.cause.details).to include(exit_status: 65)
      expect(driver.calls.map(&:first)).not_to include(:install)
    end

    it "fails clearly when no scheme can be determined" do
      FileUtils.rm_f(File.join(workspace, ".syrus.yml"))
      error = remote_error { handler.call("build", { "workspace_path" => workspace, "simulator_udid" => udid }, context) }

      expect(error.code).to eq("invalid_configuration")
      expect(error.message).to include("scheme")
    end

    it "fails when the build produced no app" do
      runner.on_stream("xcodebuild") { |_argv| [ "ok\n" ] }
      FileUtils.rm_rf(derived)

      expect(remote_error { handler.call("build", { "workspace_path" => workspace, "simulator_udid" => udid }, context) }.code).to eq("build_failed")
    end
  end

  describe "launch" do
    it "terminates a running copy, then launches with args and env" do
      result = handler.call("launch", { "simulator_udid" => udid, "bundle_id" => "com.example.App", "args" => [ "-x", 1 ], "env" => { "MODE" => "ui" } }, context)

      expect(result).to include("bundle_id" => "com.example.App", "pid" => 4242, "launched" => true)
      expect(driver.calls.select { |action, *| %i[terminate launch].include?(action) }).to eq([ [ :terminate, udid, "com.example.App" ], [ :launch, udid, "com.example.App", [ "-x", "1" ], { "MODE" => "ui" } ] ])
    end

    it "launches even when nothing was running" do
      driver.terminate_error = Ios::Simulator::CommandFailed.new("not running")

      expect(handler.call("launch", { "simulator_udid" => udid, "bundle_id" => "a.b" }, context)["launched"]).to be true
    end

    it "discovers the bundle id from the built app" do
      runner.on_call("plutil", stdout: "com.example.Found\n")

      result = handler.call("launch", { "simulator_udid" => udid, "app_path" => "/x/App.app" }, context)

      expect(result["bundle_id"]).to eq("com.example.Found")
    end

    it "rejects invalid environment names and missing bundle ids" do
      bad_env = remote_error { handler.call("launch", { "simulator_udid" => udid, "bundle_id" => "a.b", "env" => { "BAD NAME" => "x" } }, context) }
      no_bundle = remote_error { handler.call("launch", { "simulator_udid" => udid }, context) }

      expect(bad_env.code).to eq("invalid_configuration")
      expect(no_bundle.code).to eq("invalid_configuration")
    end
  end

  describe "snapshot" do
    it "returns the PNG base64 encoded" do
      result = handler.call("snapshot", { "simulator_udid" => udid }, context)

      expect(Base64.strict_decode64(result["png_base64"])).to eq(driver.screenshot_bytes)
      expect(result).to include("content_type" => "image/png", "byte_size" => driver.screenshot_bytes.bytesize)
    end

    it "refuses a screenshot too large for the relay" do
      driver.screenshot_bytes = "x".b * (described_class::MAX_SCREENSHOT_BYTES + 1)

      expect(remote_error { handler.call("snapshot", { "simulator_udid" => udid }, context) }.code).to eq("output_too_large")
    end
  end

  describe "stop_session" do
    it "leaves a handler-booted device for the host-idle reaper" do
      started = handler.call("start_session", { "udid" => udid }, context)

      result = handler.call("stop_session", started, context)

      expect(result).to eq("stopped" => true, "shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
    end

    it "leaves a device the session did not boot running and only releases the companion" do
      driver.boot(udid)
      driver.calls.clear
      started = handler.call("start_session", { "udid" => udid }, context)

      result = handler.call("stop_session", started, context)

      expect(result).to eq("stopped" => true, "shutdown" => false)
      expect(driver.calls).to be_empty
      expect(driver.companions.stopped).to eq([ udid ])
    end

    it "stops the log stream and is idempotent" do
      runner.on_stream(/log stream/) { [] }
      started = handler.call("start_session", { "device_name" => "iPhone 16" }, context)

      2.times { expect(handler.call("stop_session", started, context)["stopped"]).to be true }
    end

    it "conservatively releases a session when its device claim is missing" do
      started = handler.call("start_session", { "device_name" => "iPhone 16" }, context)
      handler.instance_variable_get(:@device_claims).clear

      expect(handler.call("stop_session", started, context)).to eq("stopped" => true, "shutdown" => false)
      expect(driver.companions.stopped).to be_empty
    end

    it "keeps a handler-booted device and companion alive as sessions stop" do
      other_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "device_name" => "iPhone 16" }, context)
      second = handler.call("start_session", { "device_name" => "iPhone 16" }, other_context)

      first_stop = handler.call("stop_session", first, context)

      expect(first_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
      expect(driver.companions.stopped).to be_empty

      second_stop = handler.call("stop_session", second, other_context)

      expect(second_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
    end

    it "does not stop a shared companion when a non-booting session stops" do
      driver.boot(udid)
      first_context = IosSimulatorFakes::FakeContext.new("77")
      second_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "udid" => udid }, first_context)
      handler.call("start_session", { "udid" => udid }, second_context)

      result = handler.call("stop_session", first, first_context)

      expect(result).to include("shutdown" => false)
      expect(driver.companions.stopped).to be_empty
    end

    it "keeps a handler-booted device and companion alive as sessions stop" do
      other_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "device_name" => "iPhone 16" }, context)
      second = handler.call("start_session", { "device_name" => "iPhone 16" }, other_context)

      first_stop = handler.call("stop_session", first, context)

      expect(first_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
      expect(driver.companions.stopped).to be_empty

      second_stop = handler.call("stop_session", second, other_context)

      expect(second_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
    end

    it "does not stop a shared companion when a non-booting session stops" do
      driver.boot(udid)
      first_context = IosSimulatorFakes::FakeContext.new("77")
      second_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "udid" => udid }, first_context)
      handler.call("start_session", { "udid" => udid }, second_context)

      result = handler.call("stop_session", first, first_context)

      expect(result).to include("shutdown" => false)
      expect(driver.companions.stopped).to be_empty
    end

    it "keeps a handler-booted device and companion alive as sessions stop" do
      other_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "device_name" => "iPhone 16" }, context)
      second = handler.call("start_session", { "device_name" => "iPhone 16" }, other_context)

      first_stop = handler.call("stop_session", first, context)

      expect(first_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
      expect(driver.companions.stopped).to be_empty

      second_stop = handler.call("stop_session", second, other_context)

      expect(second_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
    end

    it "does not stop a shared companion when a non-booting session stops" do
      driver.boot(udid)
      first_context = IosSimulatorFakes::FakeContext.new("77")
      second_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "udid" => udid }, first_context)
      handler.call("start_session", { "udid" => udid }, second_context)

      result = handler.call("stop_session", first, first_context)

      expect(result).to include("shutdown" => false)
      expect(driver.companions.stopped).to be_empty
    end

    it "keeps a handler-booted device and companion alive as sessions stop" do
      other_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "device_name" => "iPhone 16" }, context)
      second = handler.call("start_session", { "device_name" => "iPhone 16" }, other_context)

      first_stop = handler.call("stop_session", first, context)

      expect(first_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
      expect(driver.companions.stopped).to be_empty

      second_stop = handler.call("stop_session", second, other_context)

      expect(second_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
    end

    it "does not stop a shared companion when a non-booting session stops" do
      driver.boot(udid)
      first_context = IosSimulatorFakes::FakeContext.new("77")
      second_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "udid" => udid }, first_context)
      handler.call("start_session", { "udid" => udid }, second_context)

      result = handler.call("stop_session", first, first_context)

      expect(result).to include("shutdown" => false)
      expect(driver.companions.stopped).to be_empty
    end

    it "keeps a handler-booted device and companion alive as sessions stop" do
      other_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "device_name" => "iPhone 16" }, context)
      second = handler.call("start_session", { "device_name" => "iPhone 16" }, other_context)

      first_stop = handler.call("stop_session", first, context)

      expect(first_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
      expect(driver.companions.stopped).to be_empty

      second_stop = handler.call("stop_session", second, other_context)

      expect(second_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
    end

    it "does not stop a shared companion when a non-booting session stops" do
      driver.boot(udid)
      first_context = IosSimulatorFakes::FakeContext.new("77")
      second_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "udid" => udid }, first_context)
      handler.call("start_session", { "udid" => udid }, second_context)

      result = handler.call("stop_session", first, first_context)

      expect(result).to include("shutdown" => false)
      expect(driver.companions.stopped).to be_empty
    end

    it "keeps a handler-booted device and companion alive as sessions stop" do
      other_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "device_name" => "iPhone 16" }, context)
      second = handler.call("start_session", { "device_name" => "iPhone 16" }, other_context)

      first_stop = handler.call("stop_session", first, context)

      expect(first_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
      expect(driver.companions.stopped).to be_empty

      second_stop = handler.call("stop_session", second, other_context)

      expect(second_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
    end

    it "does not stop a shared companion when a non-booting session stops" do
      driver.boot(udid)
      first_context = IosSimulatorFakes::FakeContext.new("77")
      second_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "udid" => udid }, first_context)
      handler.call("start_session", { "udid" => udid }, second_context)

      result = handler.call("stop_session", first, first_context)

      expect(result).to include("shutdown" => false)
      expect(driver.companions.stopped).to be_empty
    end

    it "keeps a handler-booted device and companion alive as sessions stop" do
      other_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "device_name" => "iPhone 16" }, context)
      second = handler.call("start_session", { "device_name" => "iPhone 16" }, other_context)

      first_stop = handler.call("stop_session", first, context)

      expect(first_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
      expect(driver.companions.stopped).to be_empty

      second_stop = handler.call("stop_session", second, other_context)

      expect(second_stop).to include("shutdown" => false)
      expect(driver.calls).not_to include([ :shutdown, udid ])
    end

    it "does not stop a shared companion when a non-booting session stops" do
      driver.boot(udid)
      first_context = IosSimulatorFakes::FakeContext.new("77")
      second_context = IosSimulatorFakes::FakeContext.new("78")
      first = handler.call("start_session", { "udid" => udid }, first_context)
      handler.call("start_session", { "udid" => udid }, second_context)

      result = handler.call("stop_session", first, first_context)

      expect(result).to include("shutdown" => false)
      expect(driver.companions.stopped).to be_empty
    end
  end

  describe "inspect and input" do
    it "need a started session's UDID (behaviour is covered in ui_input_spec)" do
      %w[inspect input].each do |method|
        expect(remote_error { handler.call(method, {}, context) }.code).to eq("invalid_configuration")
      end
    end
  end

  it "rejects unknown methods" do
    expect(remote_error { handler.call("rm_rf", {}, context) }.code).to eq("unknown_method")
  end

  describe "watch_video / stop_video" do
    # Threads are captured, not run: the stream starts only when a spec runs them.
    let(:video_threads) { [] }
    let(:deferred) do
      lambda do |&block|
        video_threads << block
        IosSimulatorFakes::InlineThread.new(false)
      end
    end
    let(:handler) do
      described_class.new(driver: driver, runner: runner, thread_factory: IosSimulatorFakes::INLINE_THREADS,
                          video_thread_factory: deferred, video_config: Ios::Simulator::VideoStreamer::Config.new(fps: 10, max_dimension: 960, quality: 0.6))
    end
    let(:params) { { "simulator_udid" => udid } }

    before { handler.call("start_session", { "udid" => udid }, context) }

    it "starts one streamer per session without blocking, and detaches the context from the request" do
      status = handler.call("watch_video", params, context)

      expect(status).to include("state" => "starting")
      expect(video_threads.size).to eq(1)
      expect(driver.calls).not_to include([ :video_stream, udid ])
      expect(context).to be_detached
    end

    it "renews the lease instead of starting a second stream" do
      handler.call("watch_video", params, context)
      handler.call("watch_video", params, IosSimulatorFakes::FakeContext.new("77"))

      expect(video_threads.size).to eq(1)
    end

    it "keeps streams of different sessions apart" do
      other_context = IosSimulatorFakes::FakeContext.new("78")
      handler.call("start_session", { "udid" => udid }, other_context)
      handler.call("watch_video", params, context)
      handler.call("watch_video", params, other_context)

      expect(video_threads.size).to eq(2)
    end

    it "replaces a streamer whose connection dropped" do
      handler.call("watch_video", params, context)
      context.cancelled = true
      handler.call("watch_video", params, IosSimulatorFakes::FakeContext.new("77"))

      expect(video_threads.size).to eq(2)
    end

    it "requires a started session" do
      expect { handler.call("watch_video", {}, context) }
        .to raise_error(Syrus::Host::RuntimeRelay::RemoteError) { |e| expect(e.code).to eq("invalid_configuration") }
    end

    it "stops the stream on stop_video and on stop_session" do
      handler.call("watch_video", params, context)
      handler.call("stop_video", params, context)
      video_threads.shift.call

      expect(driver.calls).not_to include([ :video_stream, udid ])

      handler.call("watch_video", params, context)
      handler.call("stop_session", params, context)
      video_threads.shift.call

      expect(driver.calls).not_to include([ :video_stream, udid ])
    end

    it "rejects a delayed watch that reaches the relay after session stop" do
      handler.call("watch_video", params, context)
      handler.call("stop_session", params, context)

      expect { handler.call("watch_video", params, context) }
        .to raise_error(Syrus::Host::RuntimeRelay::RemoteError) { |error| expect(error.code).to eq("invalid_configuration") }
      expect(video_threads.size).to eq(1)
    end

    it "streams frames to the media channel once the thread runs, then ends when stopped" do
      frame = "\xFF\xD8x\xFF\xD9".b
      driver.video_runs = [ [ frame, -> { handler.call("stop_video", params, context) }, frame ] ]
      handler.call("watch_video", params, context)

      video_threads.shift.call

      expect(context.media.map { |m| m[:data] }).to eq([ frame ])
    end
  end
end
