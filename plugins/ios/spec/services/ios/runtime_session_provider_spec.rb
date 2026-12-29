require "rails_helper"
require "tmpdir"
require_relative "../../simulator/fakes"

# Provider -> relay -> handler -> driver, end to end, with a fake relay (the real
# RelayHandler runs in process) and a fake driver/runner. No relay daemon,
# simulator, simctl, idb or xcodebuild is involved.
RSpec.describe Ios::RuntimeSessionProvider do
  include IosSimulatorFakes

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  # The web host's checkout (a git repo: the source is shipped to the worker).
  let(:workspace) { Dir.mktmpdir("ios-provider-ws").tap { |dir| system("git", "init", "-q", dir, exception: true) } }
  # The Mac worker's own filesystem, where delivered source lands.
  let(:worker_root) { Dir.mktmpdir("ios-provider-worker") }
  let(:source_handler) { RuntimeRelay::SourceHandler.new(store: RuntimeRelay::SourceStore.new(root: worker_root)) }
  let(:worker_tree) { File.join(worker_root, runtime_session.id.to_s, "tree") }
  let(:udid) { "AAAA-1111" }
  let(:driver) do
    IosSimulatorFakes::FakeDriver.new(devices: [ IosSimulatorFakes.device(udid, name: "iPhone 16", runtime: "iOS 18.2") ])
  end
  let(:runner) { IosSimulatorFakes::FakeRunner.new }
  let(:video_threads) { [] }
  let(:handler) do
    Ios::Simulator::RelayHandler.new(
      driver: driver, runner: runner, thread_factory: IosSimulatorFakes::INLINE_THREADS,
      video_thread_factory: ->(&block) { video_threads << block && IosSimulatorFakes::InlineThread.new(false) }
    )
  end
  let(:relay) { IosSimulatorFakes::FakeRelay.new(handler, source_handler: source_handler) }
  let(:runtime_session) do
    RuntimeSession.create!(
      repository: repository, chat_session: chat_session, workspace_ref: workspace, provider_key: "ios_simulator",
      display_name: "iOS Simulator", state: "starting", capabilities: described_class.capabilities(repository, {}),
      metadata: { "relay_worker_key" => "mac-1" }
    )
  end
  let(:provider) { described_class.new }

  before { allow(Syrus::Host::RuntimeRelay).to receive(:for_worker).with("mac-1").and_return(relay) }
  after { FileUtils.rm_rf([ workspace, worker_root ]) }

  def start!
    provider.start_session(workspace, relay_worker_key: "mac-1", runtime_session: runtime_session, device_name: "iPhone 16")
  end

  describe "Job visual review" do
    let(:job) { Factories.job(repository: repository) }
    let(:workflow) { job.workflows.last }
    let(:review_run) do
      step = Step.create!(workflow: workflow, kind: "visual_review", position: 90)
      Run.create!(job: job, step: step, trigger_kind: workflow.trigger_kind)
    end
    let(:context) { { run_id: review_run.id } }
    let(:target) do
      App::VisualReviewRuntimeTargets.call(workspace_path: workspace, changed_files: [], preview_projects: nil).sole
    end
    let(:lifecycle) { VisualReviewRuntimeSession.new(run: review_run, target: target) }
    let(:runtime_session) { lifecycle.runtime_session }
    let(:daemon) do
      RuntimeRelayDaemon.create!(
        worker_key: "mac-1", connection_id: "connected", last_seen_at: Time.current,
        capabilities: { "os" => %w[macos], "runtime" => %w[ios_simulator], "toolchain" => %w[idb idb_companion] }
      )
    end

    before do
      File.write(File.join(workspace, ".syrus.yml"), <<~YAML)
        visual_review:
          enabled: true
          targets:
            - name: App
              provider: ios_simulator
              build: { project: App.xcodeproj, scheme: App }
              launch: { args: ["-ui"] }
              captures: ["Home"]
      YAML
      FileUtils.mkdir_p(File.join(workspace, "App.xcodeproj"))
      File.write(File.join(workspace, "App.xcodeproj/project.pbxproj"), "// project")
      runner.on_stream("xcodebuild") do
        FileUtils.mkdir_p(File.join(worker_tree, ".syrus/DerivedData/ios-runtime-#{runtime_session.id}/Build/Products/Debug-iphonesimulator/App.app"))
        [ "BUILD SUCCEEDED\n" ]
      end
      runner.on_call("plutil", stdout: "com.example.App\n")
      driver.elements = IosSimulatorFakes.fixture_elements
      driver.screenshot_bytes = Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
    end

    def capture
      Mcp::Tools::RuntimeCaptureArtifactTool.call(server_context: context, checkpoint_label: target.captures.sole)
    end

    it "keeps an unrelated chat and a review on separate devices until cleanup" do
      daemon
      chat = relay.call("ios_simulator", "start_session", {}, session: "chat")
      session = lifecycle.start!
      private_id = session.metadata.fetch("simulator_udid")
      expect(private_id).not_to eq(chat.fetch("simulator_udid"))
      expect { relay.call("ios_simulator", "start_session", { udid: private_id }, session: "other") }
        .to raise_error(RuntimeRelay::RemoteError, /no available simulator/)
      expect(relay.call("ios_simulator", "start_session", {}, session: "other")["simulator_udid"]).to eq(udid)
      expect(capture).not_to be_error
      expect(driver.calls).to include([ :screenshot, private_id ])
      lifecycle.stop!
      expect(driver.list_devices.map(&:udid)).to eq([ udid ])
      expect(driver.list_devices.first).to be_booted
    end

    [ [ "project", "../outside.xcodeproj" ], [ "workspace", "/tmp/outside.xcworkspace" ] ].each do |key, path|
      it "rejects an external #{key} before xcodebuild" do
        daemon
        target.build.replace(key => path, "scheme" => "App")
        expect { lifecycle.start! }.to raise_error(/inside the delivered workspace/)
        expect(runner.streams.map(&:first).flatten).not_to include("xcodebuild")
        lifecycle.stop!
      end
    end

    it "delivers, builds, launches, inspects and saves a single labeled PNG on the review Run" do
      daemon
      expect(Syrus::Host::ChatMediaLibrary).not_to receive(:materialize_captured_image!)
      session = lifecycle.start!
      private_id = session.metadata.fetch("simulator_udid")
      expect(private_id).not_to eq(udid)
      expect(session.reload).to have_attributes(job: job, run: review_run, chat_session: nil, relay_worker_key: "mac-1")
      expect(session.metadata).to include("worker_source_path" => worker_tree, "scheme" => "App")
      expect(File.read(File.join(worker_tree, "App.xcodeproj/project.pbxproj"))).to eq("// project")
      expect(relay.calls.find { |call| call[:method] == "build" }.fetch(:params)).to include(
        workspace_path: worker_tree, project: "App.xcodeproj", scheme: "App", simulator_udid: private_id
      )
      expect(driver.calls).to include([ :launch, private_id, "com.example.App", [ "-ui" ], {} ])
      inspection = Mcp::Tools::RuntimeInspectTool.call(server_context: context)
      expect(JSON.parse(inspection.content.first[:text])).to include("element_count" => 3)
      expect(Mcp::Tools::RuntimeSnapshotTool.call(server_context: context).content).to include(
        hash_including(type: "image", mimeType: "image/png", data: Base64.strict_encode64(driver.screenshot_bytes))
      )
      expect(capture).not_to be_error
      expect(Mcp::Tools::SubmitVisualReviewTool.call(server_context: context, critique: "Home loaded", verdict: "approved")).not_to be_error
      evidence = workflow.reload.artifact("visual_review_iterations").sole.fetch("artifacts").sole
      expect(evidence).to include(
        "title" => "Home", "checkpoint_label" => "Home", "content_type" => "image/png",
        "provider_key" => "ios_simulator", "target_name" => "App"
      )
      expect(workflow.artifact("typed_artifacts").sole).to include("run_id" => review_run.id, "type" => evidence.fetch("type"))
      expect(workflow.visual_artifacts.count).to eq(1)
      expect(workflow.visual_artifact_for(evidence.fetch("type")).download).to eq(driver.screenshot_bytes)

      lifecycle.stop!
      expect(session.reload).to be_stopped
      expect(relay.calls.last(2).pluck(:method)).to eq(%w[stop_session cleanup])
      expect(File).not_to exist(worker_tree)
    end

    it "explains why no connected Mac qualifies before sending source" do
      daemon.update!(capabilities: daemon.capabilities.merge("toolchain" => %w[idb]))
      expect { lifecycle.start! }.to raise_error(RuntimeSessionProviders::ConfigurationError, /no connected.*idb_companion/)
      expect(runtime_session.reload).to be_failed
      expect(relay.calls).to be_empty
    end

    it "releases the assigned worker after a build failure" do
      daemon
      runner.on_stream("xcodebuild") { raise Ios::Simulator::CommandFailed.new("exit", exit_status: 65) }
      expect { lifecycle.start! }.to raise_error(/runtime build failed/)
      lifecycle.stop!
      expect(relay.calls.last(2).pluck(:method)).to eq(%w[stop_session cleanup])
      expect(File).not_to exist(worker_tree)
    end

    it "reports storage failure instead of returning the captured image as saved evidence" do
      daemon
      lifecycle.start!
      allow_any_instance_of(Workflow).to receive(:attach_visual_artifact!).and_raise("storage unavailable")

      response = capture
      expect(response).to be_error
      expect(response.content.first[:text]).to include("storage unavailable")
      expect(workflow.reload.artifact("typed_artifacts")).to be_blank
      expect(workflow.visual_artifacts).to be_empty
      lifecycle.stop!
    end

    {
      "a broken signature" => ->(_png) { "broken" },
      "only the signature and dimensions" => ->(png) { png.byteslice(0, 24) },
      "corrupt compressed pixels" => ->(png) { png.dup.tap { |data| data.setbyte(data.index("IDAT") + 4, 0) } }
    }.each do |damage, corrupt|
      it "rejects a screenshot with #{damage} without filing evidence" do
        daemon
        lifecycle.start!
        driver.screenshot_bytes = corrupt.call(driver.screenshot_bytes)
        response = capture
        expect(response).to be_error
        expect(response.content.first[:text]).to include("invalid PNG")
        expect(workflow.reload.artifact("typed_artifacts")).to be_blank
        expect(workflow.visual_artifacts).to be_empty
        lifecycle.stop!
      end
    end

    it "localizes the invalid screenshot message while keeping the provider error code stable" do
      daemon
      session = lifecycle.start!
      driver.screenshot_bytes = "broken"
      { de: "ungültigen PNG-Screenshot", la: "imaginem PNG invalidam" }.each do |locale, phrase|
        result = I18n.with_locale(locale) { provider.snapshot(session.id) }
        expect(result).to include(error: "invalid_screenshot", message: a_string_including(phrase))
      end
      lifecycle.stop!
    end

    it "reports missing image support without filing evidence" do
      daemon
      lifecycle.start!
      allow(described_class).to receive(:new).and_return(provider)
      allow(provider).to receive(:require).with("vips").and_raise(LoadError, "cannot load vips")

      response = capture
      expect(response).to be_error
      expect(response.content.first[:text]).to include("requires libvips")
      expect(workflow.reload.artifact("typed_artifacts")).to be_blank
      expect(workflow.visual_artifacts).to be_empty
      lifecycle.stop!
    end

    it "returns a capture failure without filing evidence" do
      daemon
      lifecycle.start!
      allow(driver).to receive(:screenshot).and_raise(RuntimeRelay::RemoteError.new("simulator unavailable"))
      response = capture
      expect(response).to be_error
      expect(response.content.first[:text]).to include("simulator unavailable")
      expect(workflow.reload.artifact("typed_artifacts")).to be_blank
      expect(workflow.visual_artifacts).to be_empty
      lifecycle.stop!
    end
  end

  describe "identity" do
    it "is the iOS Simulator provider and is registered by the ios plugin" do
      expect(described_class.provider_key).to eq("ios_simulator")
      expect(described_class.display_name).to eq("iOS Simulator")
      expect(RuntimeSessionProviders.for("ios_simulator")).to eq(described_class)
    end

    it "requires a macOS worker with the simulator runtime and every tool used at startup" do
      expect(described_class.worker_requirements(repository, {})).to eq(
        "os" => "macos", "runtime" => "ios_simulator", "toolchain" => %w[idb idb_companion]
      )
    end

    it "advertises the canonical capability shape, with live MJPEG video" do
      expect(described_class.capabilities(repository, {})).to eq(
        stream: "mjpeg", input: %w[tap click long_press swipe scroll type text key button],
        inspect: %w[accessibility_tree stable_refs screenshot wait], build: %w[xcodebuild install], artifacts: %w[screenshots logs]
      )
    end
  end

  describe ".detect" do
    def detect(files) = Dir.mktmpdir { |dir| files.each { |f, c| FileUtils.mkdir_p(File.dirname(File.join(dir, f))); File.write(File.join(dir, f), c) }; described_class.detect(repository, workspace_path: dir) }

    it "is true for Xcode projects and workspaces, at the root or one level down" do
      expect(detect("App.xcodeproj/project.pbxproj" => "")).to be true
      expect(detect("App.xcworkspace/contents.xcworkspacedata" => "")).to be true
      expect(detect("ios/App.xcodeproj/project.pbxproj" => "")).to be true
    end

    it "is true for a Swift package with an iOS app product and false for platform-only or other packages" do
      expect(detect("Package.swift" => "let package = Package(name: \"A\", products: [.iOSApplication(name: \"A\", targets: [\"A\"])])")).to be true
      expect(detect("Package.swift" => "let package = Package(name: \"A\", platforms: [.iOS(.v17)])")).to be false
      expect(detect("Package.swift" => "let package = Package(name: \"A\", platforms: [.macOS(.v14)])")).to be false
    end

    it "is false for other repositories and without a workspace" do
      expect(detect("package.json" => "{}")).to be false
      expect(described_class.detect(repository, {})).to be false
    end

    it "lets runtime_start auto-select it for a pure iOS repository" do
      FileUtils.mkdir_p(File.join(workspace, "App.xcodeproj"))

      expect(RuntimeSessionProviders.all.select { |p| p.detect(repository, workspace_path: workspace) }.map(&:provider_key)).to eq([ "ios_simulator" ])
    end
  end

  describe "#start_session" do
    it "boots the device through the relay and records the simulator on the session" do
      result = start!

      start_call = relay.calls.find { |call| call[:handler] == "ios_simulator" }
      expect(start_call).to include(method: "start_session", session: runtime_session.id)
      expect(start_call[:params]).to include(device_name: "iPhone 16", workspace_path: worker_tree)
      expect(start_call[:params][:workspace_path]).not_to eq(workspace)
      expect(result).to include(simulator_udid: udid, relay_worker_key: "mac-1")
      expect(runtime_session.reload.metadata).to include(
        "relay_worker_key" => "mac-1", "simulator_udid" => udid, "booted_by_session" => true, "simulator_name" => "iPhone 16"
      )
      expect(relay.calls.select { |call| call[:handler] == "runtime_source" }.last(2).map { |call| call[:method] })
        .to eq(%w[sweep_marker sweep])
    end

    it "fails clearly without a relay worker" do
      session = RuntimeSession.create!(repository: repository, workspace_ref: workspace, provider_key: "ios_simulator", display_name: "x", state: "starting")

      expect { provider.start_session(workspace, runtime_session: session) }
        .to raise_error(Syrus::Host::RuntimeSessionRegistry::ConfigurationError, /relay worker/)
    end

    it "fails start clearly when the initial source tree is too large" do
      stub_const("RuntimeRelay::SourceTree::MAX_FILE_BYTES", 4)
      File.write(File.join(workspace, "Big.swift"), "0123456789")

      expect { start! }.to raise_error(Syrus::Host::RuntimeSessionRegistry::ConfigurationError, /source delivery failed/)
    end

    it "propagates a structured device error" do
      expect { provider.start_session(workspace, relay_worker_key: "mac-1", runtime_session: runtime_session, device_name: "iPhone 99") }
        .to raise_error(Syrus::Host::RuntimeRelay::RemoteError) { |e| expect(e.code).to eq("device_not_found") }
    end
  end

  describe "#session_live?" do
    it "is false before the session has a device" do
      expect(provider.session_live?(runtime_session.id)).to be false
    end

    it "is true while the device is booted and the companion is up" do
      start!

      expect(provider.session_live?(runtime_session.id)).to be true
    end

    it "is false when the device was shut down behind the session's back" do
      start!
      driver.shutdown(udid)

      expect(provider.session_live?(runtime_session.id)).to be false
    end

    it "is false when the relay daemon is gone" do
      start!
      relay.connected = false

      expect(provider.session_live?(runtime_session.id)).to be false
    end
  end

  describe "#build_or_reload and #launch" do
    let(:derived) { File.join(worker_tree, ".syrus/DerivedData/ios-runtime-#{runtime_session.id}") }

    before do
      File.write(File.join(workspace, ".syrus.yml"), YAML.dump("grade" => [ { "type" => "xcodebuild", "project" => "App.xcodeproj", "scheme" => "App" } ]))
      FileUtils.mkdir_p(File.join(workspace, "App.xcodeproj"))
      File.write(File.join(workspace, "App.xcodeproj", "project.pbxproj"), "// project")
      runner.on_stream("xcodebuild") do
        FileUtils.mkdir_p(File.join(derived, "Build/Products/Debug-iphonesimulator/App.app"))
        [ "BUILD SUCCEEDED\n" ]
      end
      runner.on_call("plutil", stdout: "com.example.App\n")
      start!
    end

    it "builds, installs, and stores the built app on the session" do
      result = provider.build_or_reload(runtime_session.id, {})

      expect(result).to include(built: true, bundle_id: "com.example.App", installed: true)
      expect(runtime_session.reload.metadata).to include("bundle_id" => "com.example.App", "scheme" => "App")
      expect(relay.calls.last[:deadline]).to eq(described_class::BUILD_DEADLINE)
    end

    it "roots the build at the worker-local copy of the source so Swift packages are found" do
      provider.build_or_reload(runtime_session.id, {})

      argv, opts = runner.streams.find { |a, _| a.first == "xcodebuild" }
      expect(argv.first).to eq("xcodebuild")
      expect(opts[:workdir]).to eq(worker_tree)
    end

    it "ships uncommitted edits made after the session started before building" do
      File.write(File.join(workspace, "Feature.swift"), "let a = 1")
      provider.build_or_reload(runtime_session.id, {})
      File.write(File.join(workspace, "Feature.swift"), "let a = 2")

      result = provider.build_or_reload(runtime_session.id, {})

      expect(File.read(File.join(worker_tree, "Feature.swift"))).to eq("let a = 2")
      expect(result[:source]).to include(unchanged: false)
      expect(runtime_session.reload.metadata).to include("worker_source_path" => worker_tree)
      expect(relay.calls.select { |c| c[:method] == "build" }.map { |c| c[:params][:workspace_path] }.uniq).to eq([ worker_tree ])
    end

    it "keeps worker-local DerivedData across a source update" do
      provider.build_or_reload(runtime_session.id, {})
      File.write(File.join(workspace, "New.swift"), "let b = 1")

      provider.build_or_reload(runtime_session.id, {})

      expect(File).to exist(File.join(derived, "Build/Products/Debug-iphonesimulator/App.app"))
    end

    it "does not re-send an unchanged tree" do
      provider.build_or_reload(runtime_session.id, {})
      before = relay.calls.count { |c| c[:method] == "put_part" }

      result = provider.build_or_reload(runtime_session.id, {})

      expect(result[:source]).to include(unchanged: true, sent_bytes: 0)
      expect(relay.calls.count { |c| c[:method] == "put_part" }).to eq(before)
    end

    it "returns an oversized tree as a structured, non-retryable error" do
      stub_const("RuntimeRelay::SourceTree::MAX_FILE_BYTES", 4)
      File.write(File.join(workspace, "Big.swift"), "0123456789")

      expect(provider.build_or_reload(runtime_session.id, {})).to include(error: "source_too_large", retryable: false)
    end

    it "returns a build failure as a structured error" do
      runner.on_stream("xcodebuild") { raise Ios::Simulator::CommandFailed.new("exit", exit_status: 65) }

      expect(provider.build_or_reload(runtime_session.id, {})).to include(error: "build_failed", retryable: false)
    end

    it "launches the built bundle with args and env, relaunching when running" do
      provider.build_or_reload(runtime_session.id, {})

      result = provider.launch(runtime_session.id, args: [ "-ui" ], env: { "MODE" => "test" })

      expect(result).to include(launched: true, bundle_id: "com.example.App", pid: 4242)
      expect(driver.calls.last(2)).to eq([ [ :terminate, udid, "com.example.App" ], [ :launch, udid, "com.example.App", [ "-ui" ], { "MODE" => "test" } ] ])
    end

    it "returns launch problems as structured errors" do
      result = provider.launch(runtime_session.id, {})

      expect(result).to include(error: "invalid_configuration")
    end
  end

  describe "#snapshot" do
    before { start! }

    it "files the screenshot as a chat document and stamps latest_frame_url" do
      allow(Syrus::Host::ChatMediaLibrary).to receive(:materialize_captured_image!)
        .with(chat_session, hash_including(bytes: driver.screenshot_bytes, content_type: "image/png"))
        .and_return(instance_double(Document, id: 321))

      result = provider.snapshot(runtime_session.id, {})

      frame_url = "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{runtime_session.id}/frame"
      expect(result).to include(captured: true, document_id: 321, latest_frame_url: frame_url)
      expect(result).not_to have_key(:content)
      expect(runtime_session.reload).to have_attributes(latest_frame_url: frame_url)
      expect(runtime_session.latest_frame_at).to be_present
      expect(runtime_session.metadata["latest_frame_document_id"]).to eq(321)
    end
  end

  describe "#logs" do
    before { start! }

    it "reads build output and flushed log-stream lines through one byte-channel cursor" do
      relay.chunks << { seq: 1, stream: "build", encoding: "text", data: "Compiling\n" }

      first = provider.logs(runtime_session.id, 0, {})
      expect(first).to include(entries: [ "Compiling" ], cursor: 1, truncated: false)

      relay.chunks << { seq: 2, stream: "log", encoding: "text", data: "app: hello\napp: world\n" }
      second = provider.logs(runtime_session.id, first[:cursor], {})

      expect(second[:entries]).to eq([ "app: hello", "app: world" ])
      expect(second[:cursor]).to eq(2)
      expect(provider.logs(runtime_session.id, 2, {})).to include(entries: [], cursor: 2)
    end

    it "still returns channelled output when the worker cannot flush" do
      relay.chunks << { seq: 1, stream: "build", encoding: "text", data: "x\n" }
      relay.connected = false

      expect(provider.logs(runtime_session.id, 0, {})[:entries]).to eq([ "x" ])
    end
  end

  describe "#inspect and #input" do
    def start_booted!
      driver.elements = IosSimulatorFakes.fixture_elements
      start!
    end

    def acquire_agent_lease = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "drive the app")

    it "inspects without a lease and returns refs and screen geometry" do
      start_booted!
      result = provider.inspect(runtime_session.id, { "wait_for_text" => "bogus", "ignored" => 1, "timeout_ms" => 0 })
      expect(result).to include(snapshot_token: a_string_starting_with("snapshot-"), element_count: 3)
      expect(result[:screen]).to include("width" => 393.0)
      expect(relay.calls.last[:params]).to include(wait_for_text: "bogus", timeout_ms: 0)
      expect(relay.calls.last[:params]).not_to have_key(:ignored)
    end

    it "returns inspect failures as structured errors" do
      start_booted!
      driver.elements = []
      expect(provider.inspect(runtime_session.id, {})).to include(error: "invalid_output")
    end

    it "raises NotImplementedError for a bare #inspect" do
      expect { provider.inspect }.to raise_error(NotImplementedError)
    end

    it "refuses agent input without an active input lease, audits it, and never reaches the worker" do
      start_booted!
      calls_before = relay.calls.size
      expect(RuntimeControlLease).to receive(:audit_input_rejected!).with(runtime_session: runtime_session, event: { "type" => "tap", "x" => 1, "y" => 1 })
      result = provider.input(runtime_session.id, { "type" => "tap", "x" => 1, "y" => 1 })
      expect(result).to include(error: "lease_required", delivered: false)
      expect(relay.calls.size).to eq(calls_before)
      expect(driver.calls.map(&:first)).not_to include(:tap)
    end

    it "delivers agent input under the lease, records it on the lease, and strips the owner tag" do
      start_booted!
      acquire_agent_lease
      result = provider.input(runtime_session.id, { "type" => "tap", "x" => 100, "y" => 200, "_runtime_control_owner" => "agent" })
      expect(result).to include(delivered: true, action: "tap", clamped: false)
      expect(driver.calls).to include([ :tap, udid, 100.0, 200.0 ])
      expect(RuntimeControlLease.last.runtime_session_id).to eq(runtime_session.id)
      expect(relay.calls.last[:params][:event]).not_to have_key("_runtime_control_owner")
    end

    it "round-trips inspect refs into taps" do
      start_booted!
      acquire_agent_lease
      ref = provider.inspect(runtime_session.id, {})[:elements].last["ref"]
      expect(provider.input(runtime_session.id, { "type" => "tap", "ref" => ref })).to include(delivered: true)
      expect(provider.input(runtime_session.id, { "type" => "tap", "ref" => ref })).to include(delivered: false, error: "stale_ref")
    end

    it "returns malformed and unknown events as structured errors, still under the lease" do
      start_booted!
      acquire_agent_lease
      expect(provider.input(runtime_session.id, { "type" => "tap", "x" => "nope", "y" => 1 })).to include(error: "invalid_input_event", delivered: false)
      expect(provider.input(runtime_session.id, { "type" => "warp" })).to include(error: "unsupported_input_event", delivered: false)
      expect(provider.input(runtime_session.id, nil)).to include(error: "invalid_input_event", delivered: false)
    end

    it "does not let user-tagged input ride an agent lease, and accepts it under the operator's lease" do
      start_booted!
      acquire_agent_lease
      event = {
        "type" => "tap", "x" => 5, "y" => 6,
        "_runtime_control_owner" => "user", "_runtime_control_owner_ref" => user.id.to_s
      }
      expect(provider.input(runtime_session.id, event)).to include(error: "lease_required")
      RuntimeControlLease.abort_agent_control!(runtime_session: runtime_session)
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "user", owner_ref: user.id.to_s, mode: "input", reason: "operator")
      expect(provider.input(runtime_session.id, event)).to include(delivered: true)
      expect(driver.calls).to include([ :tap, udid, 5.0, 6.0 ])
    end

    it "finishes admitted operator input before another controller can take the lease", :ci_only do
      start_booted!
      RuntimeControlLease.acquire!(
        runtime_session: runtime_session, owner: "user", owner_ref: user.id.to_s,
        mode: "input", reason: "operator"
      )
      order = Queue.new
      takeover_acquired = Queue.new
      input_result = nil
      callers = [
        lambda do |barrier|
          allow(relay).to receive(:call).and_wrap_original do |original, *args, **kwargs|
            if args[1] == "input"
              barrier.wait(:checked_lease)
              # Before the fix, takeover can acquire here and signal before
              # delivery. With the session lock held, it cannot signal until
              # this synchronous delivery returns.
              begin
                Timeout.timeout(0.05) { takeover_acquired.pop }
              rescue Timeout::Error
                nil
              end
            end
            original.call(*args, **kwargs).tap { order << :delivered if args[1] == "input" }
          end
          input_result = provider.input(runtime_session.id, {
            "type" => "tap", "x" => 5, "y" => 6,
            "_runtime_control_owner" => "user", "_runtime_control_owner_ref" => user.id.to_s
          })
        end,
        lambda do |barrier|
          barrier.wait(:checked_lease)
          RuntimeControlLease.release_control!(
            runtime_session: runtime_session, owner: "user", owner_ref: user.id.to_s
          )
          RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "agent takeover")
          takeover_acquired << true
          order << :takeover
        end
      ]

      run_concurrent_writers(callers) do
        expect(input_result).to include(delivered: true)
        expect([ order.pop, order.pop ]).to eq(%i[delivered takeover])
        expect(runtime_session.reload.active_agent_input_lease).to be_present
      end
    end

    it "rejects delayed operator input after a different operator replaces its lease", :ci_only do
      start_booted!
      first_owner_ref = "operator:1"
      second_owner_ref = "operator:2"
      RuntimeControlLease.acquire!(
        runtime_session: runtime_session, owner: "user", owner_ref: first_owner_ref,
        mode: "input", reason: "first operator"
      )
      replacement_complete = Queue.new
      input_result = nil
      callers = [
        lambda do |barrier|
          barrier.wait(:controller_check_complete)
          replacement_complete.pop
          input_result = provider.input(runtime_session.id, {
            "type" => "tap", "x" => 5, "y" => 6,
            "_runtime_control_owner" => "user", "_runtime_control_owner_ref" => first_owner_ref
          })
        end,
        lambda do |barrier|
          barrier.wait(:controller_check_complete)
          RuntimeControlLease.release_control!(
            runtime_session: runtime_session, owner: "user", owner_ref: first_owner_ref
          )
          RuntimeControlLease.acquire!(
            runtime_session: runtime_session, owner: "user", owner_ref: second_owner_ref,
            mode: "input", reason: "second operator"
          )
          replacement_complete << true
        end
      ]

      run_concurrent_writers(callers) do
        expect(input_result).to include(error: "lease_required", delivered: false)
        expect(driver.calls.map(&:first)).not_to include(:tap)
        expect(runtime_session.runtime_control_leases.active.for_mode("input").first.owner_ref).to eq(second_owner_ref)
      end
    end
  end

  describe "#stop_session" do
    it "leaves a device the session booted for the host-idle reaper" do
      start!

      expect(provider.stop_session(runtime_session.id)).to be true
      expect(driver.calls).not_to include([ :shutdown, udid ])
      expect(driver.companions.stopped).to be_empty
    end

    it "removes the worker-local source and DerivedData with the session" do
      start!
      FileUtils.mkdir_p(File.join(worker_tree, ".syrus/DerivedData/x"))

      provider.stop_session(runtime_session.id)

      expect(File).not_to exist(File.join(worker_root, runtime_session.id.to_s))
    end

    it "leaves a pre-booted device running" do
      driver.boot(udid)
      driver.calls.clear
      start!

      provider.stop_session(runtime_session.id)

      expect(driver.calls).not_to include([ :shutdown, udid ])
      expect(driver.companions.stopped).to eq([ udid ])
    end

    it "releases the session even when the worker is unreachable" do
      start!
      relay.connected = false

      expect(provider.stop_session(runtime_session.id)).to be false
    end
  end

  describe "#stream_keepalive" do
    before { start! }

    it "starts the worker's video streamer on the first call and renews it afterwards" do
      status = provider.stream_keepalive(runtime_session.id)
      provider.stream_keepalive(runtime_session.id)

      expect(status).to include("state" => "starting")
      expect(relay.calls.map { |c| c[:method] }.count("watch_video")).to eq(2)
      expect(video_threads.size).to eq(1)
      expect(runtime_session.reload.metadata["video"]).to eq("state" => "starting", "level" => 0, "fps" => 10, "restarts" => 0)
    end

    it "records a degraded state and files a fallback screenshot, at most every few seconds" do
      allow(handler).to receive(:call).and_wrap_original do |original, method, *rest|
        method == "watch_video" ? { "state" => "degraded", "last_error" => "idb video-stream failed" } : original.call(method, *rest)
      end
      driver.screenshot_bytes = IosSimulatorFakes.png(1170, 2532)

      provider.stream_keepalive(runtime_session.id)

      runtime_session.reload
      expect(runtime_session.metadata["video"]).to include("state" => "degraded", "last_error" => "idb video-stream failed")
      expect(runtime_session.latest_frame_url).to end_with("/runtime_sessions/#{runtime_session.id}/frame")
      first_frame_at = runtime_session.latest_frame_at

      provider.stream_keepalive(runtime_session.id)

      expect(driver.calls.count { |c| c.first == :screenshot }).to eq(1)
      expect(runtime_session.reload.latest_frame_at).to eq(first_frame_at)

      travel_to(Ios::RuntimeSessionProvider::FALLBACK_SCREENSHOT_INTERVAL.seconds.from_now + 1) { provider.stream_keepalive(runtime_session.id) }

      expect(driver.calls.count { |c| c.first == :screenshot }).to eq(2)
    end

    it "does not capture screenshots while video is live" do
      provider.stream_keepalive(runtime_session.id)

      expect(driver.calls.map(&:first)).not_to include(:screenshot)
    end

    it "does nothing for a stopped session and swallows an unreachable worker" do
      relay.connected = false
      expect(provider.stream_keepalive(runtime_session.id)).to be_nil

      relay.connected = true
      runtime_session.update!(state: "stopped")
      expect { provider.stream_keepalive(runtime_session.id) }.not_to change { relay.calls.size }
    end

    it "does not start or renew video while the session is stopping" do
      runtime_session.update!(state: "stopping")

      expect { provider.stream_keepalive(runtime_session.id) }.not_to change { relay.calls.size }
      expect(video_threads).to be_empty
    end
  end
end
