require "rails_helper"
require_relative "../../support/browser_mcp"

RSpec.describe SyrusBrowser::RuntimeSessionProvider do
  include_context "browser MCP transport"

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let(:runtime_session) do
    RuntimeSession.create!(
      repository: repository, chat_session: chat_session,
      workspace_ref: "/workspace/chat-1", provider_key: "browser", display_name: "Browser", state: "running"
    )
  end
  let(:provider) { described_class.new }

  after { Mcp::Tools::AgentPreviewRegistry.reset! }

  describe ".provider_key and .display_name" do
    it "identifies itself as the browser provider" do
      expect(described_class.provider_key).to eq("browser")
      expect(described_class.display_name).to eq("Browser")
    end
  end

  def configure_preview(dir, logs: [])
    File.write(File.join(dir, ".syrus.yml"), { "preview" => { "start" => "npm run dev", "logs" => logs } }.to_yaml)
  end

  describe ".detect" do
    it "is true when PreviewCommandSource resolves a config for the workspace" do
      Dir.mktmpdir do |dir|
        configure_preview(dir)
        expect(described_class.detect(repository, workspace_path: dir)).to be_truthy
      end
    end

    it "is false when there is no resolvable preview config" do
      Dir.mktmpdir do |dir|
        expect(described_class.detect(repository, workspace_path: dir)).to be false
      end
    end

    it "is false when no workspace_path is given" do
      expect(described_class.detect(repository, {})).to be false
    end
  end

  describe ".capabilities" do
    it "matches DOC-17's RuntimeCapability shape" do
      expect(described_class.capabilities(repository, {})).to include(
        stream: "screenshot",
        input: include(*%w[click fill type hover keyboard pointer touch drag drop upload]),
        inspect: include(*%w[semantic_dom stable_refs screenshot wait]),
        build: include(*%w[dev_server hot_reload]),
        artifacts: include(*%w[screenshots logs]),
        interaction: include(*%w[click fill hover keyboard pointer touch drag drop upload evaluate]),
        viewport: include(*%w[resize emulate])
      )
    end
  end

  shared_context "preview processes" do
    let(:workspace) { Dir.mktmpdir("browser-preview") }
    let(:processes) { [] }

    before do
      runtime_session.update!(workspace_ref: workspace)
      configure_preview(workspace)
      allow(TcpPortAvailability).to receive(:available?).and_return(true)
      stub_request(:get, %r{\Ahttp://127\.0\.0\.1:\d+/\z}).to_return(status: 200)
      # Let the launcher prepare and register its preview, stopping at the
      # process boundary so no dev server is started.
      allow(ProcessRunner).to receive(:new).and_wrap_original do |constructor, **options|
        constructor.call(**options).tap do |runner|
          next unless options[:kind] == "preview"

          allow(runner).to receive(:start) do
            processes << options
            PreviewProcessLauncher::SpawnedPreview.new(pid: 424_245 + processes.size)
          end
        end
      end
    end

    after { FileUtils.remove_entry(workspace) }
  end

  describe "#start_session" do
    include_context "preview processes"

    it "launches the dev server via the shared PreviewProcessLauncher, keyed by workspace_ref" do
      metadata = provider.start_session(workspace, port: 3100)

      expect(metadata).to include(workspace_ref: workspace, port: 3100, url: "http://localhost:3100")
      expect(Mcp::Tools::AgentPreviewRegistry.get(workspace)).to include(pid: metadata.fetch(:pid), port: 3100)
      expect(processes.sole[:run]).to be_nil
    end

    it "attributes the preview's processes to the runtime session's Run" do
      run = Factories.job_with_run(repository: repository, step_attrs: { kind: "visual_review" }).runs.sole
      runtime_session.update!(run: run, job: run.job, workflow: run.workflow)
      provider.start_session(workspace, runtime_session: runtime_session)

      expect(processes.sole).to include(run: run)
    end

    it "defaults to port 3001 when no port is configured" do
      expect(provider.start_session(workspace, {})).to include(port: 3001)
    end

    it "allocates a distinct default port and opens the Runtime Session's app URL" do
      allow(TcpPortAvailability).to receive(:available?).with(3001).and_return(false)
      metadata = provider.start_session(workspace, runtime_session: runtime_session)

      expect(metadata).to include(port: 3002, url: "http://localhost:3002")
      expect(client).to have_received(:call_tool).with(name: "browser_navigate", arguments: { "url" => metadata.fetch(:url) }).at_least(:once)
    end

    it "cleans up the app process when the browser cannot open its URL" do
      allow(client).to receive(:call_tool).and_return("result" => { "isError" => true, "content" => [] })

      expect { provider.start_session(workspace, port: 3002, runtime_session: runtime_session) }
        .to raise_error(described_class::SessionNotFoundError)
      expect(client).to have_received(:call_tool).with(name: "browser_navigate", arguments: { "url" => "http://localhost:3002" })
      expect(Mcp::Tools::AgentPreviewRegistry.get(workspace)).to be_nil
    end

    it "reopens the same app URL when a repeated start reuses the preview" do
      first = provider.start_session(workspace, port: 3002, runtime_session: runtime_session)
      expect(client).to have_received(:call_tool).with(name: "browser_navigate", arguments: { "url" => first.fetch(:url) }).at_least(:once)

      navigations = []
      allow(client).to receive(:call_tool) do |name:, arguments:|
        navigations << arguments["url"] if name == "browser_navigate"
        { "result" => { "content" => [] } }
      end
      second = provider.start_session(workspace, port: 3002, runtime_session: runtime_session)

      expect(second).to eq(first)
      expect(navigations).to include("http://localhost:3002")
    end
  end

  describe "#session_live?" do
    it "returns true only while the registered provider process is reachable" do
      server = TCPServer.new("127.0.0.1", 0)
      Mcp::Tools::AgentPreviewRegistry.register(
        key: runtime_session.workspace_ref, pid: Process.pid, port: server.addr.fetch(1)
      )

      expect(provider.session_live?(runtime_session.id)).to be true

      server.close
      expect(provider.session_live?(runtime_session.id)).to be false
    ensure
      server&.close unless server&.closed?
    end

    it "reports dead when no preview is registered after a process restart" do
      expect(provider.session_live?(runtime_session.id)).to be(false)
    end
  end

  describe "#build_or_reload" do
    include_context "preview processes"

    it "kills the existing preview process and starts a fresh one" do
      stopped = false
      Mcp::Tools::AgentPreviewRegistry.register(key: workspace, pid: 424_244, port: 3001, cleanup: -> { stopped = true })

      metadata = provider.build_or_reload(runtime_session.id, {})

      expect(stopped).to be(true)
      expect(metadata).to include(workspace_ref: workspace, port: 3001, url: "http://localhost:3001")
      expect(metadata.fetch(:pid)).not_to eq(424_244)
      expect(Mcp::Tools::AgentPreviewRegistry.get(workspace)).to include(pid: metadata.fetch(:pid))
    end
  end

  describe "#launch" do
    it "raises when there is no running dev server for the session" do
      expect { provider.launch(runtime_session.id, {}) }.to raise_error(described_class::SessionNotFoundError)
    end

    it "navigates the session's browser to the dev server URL via NavigateTool" do
      Mcp::Tools::AgentPreviewRegistry.register(key: runtime_session.workspace_ref, pid: 424_246, port: 4000)
      allow(client).to receive(:call_tool).and_return("result" => { "content" => [ { "type" => "text", "text" => "navigated" } ] })

      result = provider.launch(runtime_session.id, {})

      expect(result).to include(error: false, content: [ { type: "text", text: "navigated" } ])
      expect(client).to have_received(:call_tool).with(name: "browser_navigate", arguments: { "url" => "http://127.0.0.1:4000/" }).at_least(:once)
    end

    it "honors an explicit path option" do
      Mcp::Tools::AgentPreviewRegistry.register(key: runtime_session.workspace_ref, pid: 424_246, port: 4000)
      provider.launch(runtime_session.id, { path: "/dashboard" })

      expect(client).to have_received(:call_tool).with(name: "browser_navigate", arguments: { "url" => "http://127.0.0.1:4000/dashboard" }).at_least(:once)
    end
  end

  describe "#snapshot" do
    it "captures the targeted screenshot in the session's chat" do
      image = { type: "image", data: Base64.strict_encode64("image"), mimeType: "image/png" }
      allow(client).to receive(:call_tool).with(name: "browser_take_screenshot", arguments: { "target" => "e1" })
        .and_return("result" => { "content" => [ image.stringify_keys ] })

      result = provider.snapshot(runtime_session.id, { target: "e1" })

      expect(result).to include(error: false, content: [ image ])
      expect(runtime_session.reload.latest_frame_url).to be_present
    end
  end

  describe "#inspect" do
    it "raises NotImplementedError when called with no session_id, like a bare Kernel#inspect" do
      expect { provider.inspect }.to raise_error(NotImplementedError)
    end

    it "returns the accessibility tree of the requested browser session" do
      other = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: "/workspace/chat-2",
        provider_key: "browser", display_name: "Other browser", state: "running"
      )
      trees = { runtime_session => "Dashboard", other => "Settings" }
      responses = trees.transform_keys { |session| "runtime_session:#{session.id}" }
      SyrusBrowser::SessionRegistry.session_factory = lambda do |key|
        browser = instance_spy(MCP::Client)
        connection = instance_spy(MCP::Client::Stdio)
        allow(MCP::Client).to receive(:new).with(transport: connection).and_return(browser)
        allow(browser).to receive(:call_tool).with(name: "browser_snapshot", arguments: {})
          .and_return("result" => { "content" => [ { "type" => "text", "text" => responses.fetch(key) } ] })
        SyrusBrowser::Session.new(key, transport: connection)
      end

      trees.each do |session, tree|
        expect(provider.inspect(session.id)).to include(error: false, content: [ { type: "text", text: tree } ])
      end
    end
  end

  describe "#input" do
    include_context "browser input control"

    it "rejects the event when the agent holds no active input lease" do
      result = provider.input(runtime_session.id, { type: "click" })

      expect(result[:error]).to eq("lease_required")
    end

    it "delegates target-based pointer input to the authoritative click tool" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "click a button")

      result = provider.input(
        runtime_session.id,
        { type: "pointer", action: "click", target: "e3", "_runtime_control_owner" => "agent" }
      )

      expect(result[:error]).to be false
      expect(result[:delivered]).to be true
      expect(client).to have_received(:call_tool).with(
        name: "browser_click",
        arguments: { "target" => "e3" }
      )
    end

    it "delegates target-based text input to Playwright for an operator lease" do
      RuntimeControlLease.acquire!(
        runtime_session: runtime_session,
        owner: "user",
        owner_ref: "operator:#{user.id}",
        mode: "input",
        reason: "manual input"
      )

      result = provider.input(runtime_session.id, { type: "text", target: "e4", text: "hello", "_runtime_control_owner" => "user" })

      expect(result[:error]).to be false
      expect(client).to have_received(:call_tool).with(name: "browser_type", arguments: { "target" => "e4", "text" => "hello" })
    end

    it "delegates keyboard input to Playwright instead of dispatching a DOM event" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "submit form")

      result = provider.input(runtime_session.id, { type: "key", key: "Enter", "_runtime_control_owner" => "agent" })

      expect(result[:error]).to be false
      expect(client).to have_received(:call_tool).with(name: "browser_press_key", arguments: { "key" => "Enter" })
    end

    it "delegates the remaining compatibility event types to their authoritative browser tools" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "interact with the page")

      events_and_calls = [
        [ { type: "hover", target: "e5" }, { name: "browser_hover", arguments: { "target" => "e5" } } ],
        [ { type: "drag", start_ref: "e6", end_ref: "e7" }, { name: "browser_drag", arguments: { "startTarget" => "e6", "endTarget" => "e7" } } ],
        [ { type: "drop", ref: "e8", data: { "text/plain" => "hello" } }, { name: "browser_drop", arguments: { "target" => "e8", "data" => { "text/plain" => "hello" } } } ],
        [ { type: "upload", paths: [ "/tmp/evidence.txt" ] }, { name: "browser_file_upload", arguments: { "paths" => [ "/tmp/evidence.txt" ] } } ]
      ]

      events_and_calls.each do |event, expected_call|
        result = provider.input(runtime_session.id, event.merge("_runtime_control_owner" => "agent"))

        expect(result[:error]).to be false
        expect(client).to have_received(:call_tool).with(expected_call)
      end
    end

    it "delivers advertised resize events idempotently at mobile and desktop dimensions" do
      lease = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "check responsive layouts")

      [ [ 390, 844 ], [ 390, 844 ], [ 1440, 900 ] ].each do |width, height|
        result = provider.input(runtime_session.id, {
          type: "resize", width: width, height: height, "_runtime_control_owner" => "agent"
        })
        expect(result).to include(error: false, delivered: true)
      end

      expect(client).to have_received(:call_tool)
        .with(name: "browser_resize", arguments: { "width" => 390, "height" => 844 }).twice
      expect(client).to have_received(:call_tool)
        .with(name: "browser_resize", arguments: { "width" => 1440, "height" => 900 })
      expect(inputs_for(lease)).to contain_exactly(
        include("type" => "resize", "width" => 390, "height" => 844),
        include("type" => "resize", "width" => 390, "height" => 844),
        include("type" => "resize", "width" => 1440, "height" => 900)
      )
    end

    it "delivers advertised emulation events through the authoritative emulation tool" do
      encoded = Base64.strict_encode64(JSON.generate(
        viewport: { width: 393, height: 852 }, device_scale_factor: 3,
        is_mobile: true, has_touch: true, user_agent: "", safe_area_insets: { top: 0, right: 0, bottom: 0, left: 0 },
        color_scheme: nil, reduced_motion: nil
      ))
      allow(client).to receive(:call_tool).and_return({
        "result" => { "content" => [ { "type" => "text", "text" => "#{SyrusBrowser::EmulateTool::STATE_MARKER}#{encoded}" } ] }
      })
      lease = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "check mobile emulation")

      result = provider.input(runtime_session.id, {
        type: "emulate", preset: "iphone-15-pro", "_runtime_control_owner" => "agent"
      })

      expect(inputs_for(lease)).to include(include("type" => "emulate", "preset" => "iphone-15-pro"))
      expect(result).to include(error: false, delivered: true)
      expect(client).to have_received(:call_tool).with(
        name: "browser_run_code_unsafe", arguments: { "code" => include('"width":393', '"height":852') }
      )
    end

    it "finishes an admitted viewport mutation before operator abort returns" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "check responsive layouts")

      result = deliver_during_abort do
        provider.input(runtime_session.id, {
          type: "resize", width: 390, height: 844, "_runtime_control_owner" => "agent"
        })
      end
      expect(result).to include(error: false, delivered: true)
      expect(runtime_session.active_agent_input_lease).to be_nil
      expect(provider.input(runtime_session.id, type: "resize", width: 1440, height: 900)).to include(error: "lease_required")
      expect(client).to have_received(:call_tool).once
    end

    it "rejects malformed resize events without mutating the browser" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "check responsive layouts")

      result = provider.input(runtime_session.id, {
        type: "resize", width: 390.5, height: 844, "_runtime_control_owner" => "agent"
      })

      expect(result).to include(error: true, delivered: false)
      expect(result[:content].first[:text]).to include("width must be an integer between 1 and 10000")
      expect(client).not_to have_received(:call_tool)
    end

    it "delivers coordinate pointer input through Playwright's mouse and records it on the lease" do
      lease = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "user", owner_ref: "operator:#{user.id}", mode: "input", reason: "manual input")

      result = provider.input(runtime_session.id, {
        type: "pointer", action: "click", x: 40, y: 60, normalized_x: 0.25, normalized_y: 0.5,
        pointer_type: "mouse", button: 0, ctrl_key: true, shift_key: true, "_runtime_control_owner" => "user"
      })

      expect(result[:error]).to be false
      expect(result[:delivered]).to be true
      expect(client).to have_received(:call_tool) do |name:, arguments:|
        expect(name).to eq("browser_run_code_unsafe")
        code = arguments.fetch("code")
        expect(code).to include("page.mouse.click", "page.keyboard.down", '"normalized_x":0.25', '"modifiers":["Control","Shift"]', '"button":"left"')
      end
      expect(inputs_for(lease)).to include(include("normalized_x" => 0.25, "tool" => "browser_pointer_at"))
    end

    it "taps through Playwright's touchscreen for touch pointer input" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "tap")

      result = provider.input(runtime_session.id, { type: "touch", action: "click", x: 5, y: 6, "_runtime_control_owner" => "agent" })

      expect(result[:error]).to be false
      expect(client).to have_received(:call_tool) do |name:, arguments:|
        expect(name).to eq("browser_run_code_unsafe")
        expect(arguments.fetch("code")).to include("page.touchscreen.tap", '"pointer_type":"touch"', '"x":5.0')
      end
    end

    it "pastes target-less text into the focused element through Playwright's keyboard" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "user", owner_ref: "operator:#{user.id}", mode: "input", reason: "manual input")

      result = provider.input(runtime_session.id, { type: "text", text: "he said \"hi\"", "_runtime_control_owner" => "user" })

      expect(result[:error]).to be false
      expect(client).to have_received(:call_tool) do |name:, arguments:|
        expect(name).to eq("browser_run_code_unsafe")
        expect(arguments.fetch("code")).to include('page.keyboard.insertText("he said \\"hi\\"")')
      end
    end

    it "carries held keyboard modifiers as a Playwright chord" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "save")

      provider.input(runtime_session.id, { type: "keyboard", key: "s", ctrl_key: true, shift_key: true, "_runtime_control_owner" => "agent" })
      provider.input(runtime_session.id, { type: "keyboard", key: "Shift", shift_key: true, "_runtime_control_owner" => "agent" })

      expect(client).to have_received(:call_tool).with(name: "browser_press_key", arguments: { "key" => "Control+Shift+s" })
      expect(client).to have_received(:call_tool).with(name: "browser_press_key", arguments: { "key" => "Shift" })
    end

    it "rejects pointer input with neither a target nor coordinates after recording it on the lease" do
      lease = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "click a button")

      result = provider.input(runtime_session, { type: "pointer", action: "click", "_runtime_control_owner" => "agent" })

      expect(result[:error]).to be true
      expect(inputs_for(lease)).to include(include("type" => "pointer"))
      expect(result[:content].first[:text]).to include("either a stable target/ref or viewport coordinates")
    end

    it "records unsupported input attempts on the active lease before returning an error" do
      lease = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "interact with the page")

      result = provider.input(runtime_session, { type: "scroll", delta_y: 100, "_runtime_control_owner" => "agent" })

      expect(result[:error]).to be true
      expect(inputs_for(lease)).to include(include("type" => "scroll", "delta_y" => 100))
      expect(result[:content].first[:text]).to include("unsupported_input_event: scroll")
    end

    it "does not allow an agent input call while only the operator holds the lease" do
      RuntimeControlLease.acquire!(
        runtime_session: runtime_session,
        owner: "user",
        owner_ref: "operator:#{user.id}",
        mode: "input",
        reason: "manual input"
      )

      result = provider.input(runtime_session.id, { type: "pointer", x: 1, y: 1, "_runtime_control_owner" => "agent" })

      expect(result[:error]).to eq("lease_required")
    end
  end

  describe "#logs" do
    it "returns an empty result when no log path is configured" do
      Dir.mktmpdir do |dir|
        runtime_session.update!(workspace_ref: dir)
        expect(provider.logs(runtime_session.id, 0, {})).to eq(entries: [], cursor: 0)
      end
    end

    it "returns lines after the cursor and advances it" do
      Dir.mktmpdir do |dir|
        runtime_session.update!(workspace_ref: dir)
        log_path = File.join(dir, "development.log")
        File.write(log_path, "line1\nline2\nline3\n")

        configure_preview(runtime_session.workspace_ref, logs: [ log_path ])
        expect(PreviewCommandSource.new(runtime_session.workspace_ref).resolve.log_paths).to eq([ log_path ])

        result = provider.logs(runtime_session.id, 1, {})

        expect(result).to eq(entries: %w[line2 line3], cursor: 3)
      end
    end

    it "ignores an absolute configured log path outside the workspace" do
      Dir.mktmpdir do |parent|
        workspace = File.join(parent, "workspace")
        FileUtils.mkdir_p(workspace)
        runtime_session.update!(workspace_ref: workspace)
        outside_path = File.join(parent, "outside.log")
        File.write(outside_path, "outside\n")

        configure_preview(runtime_session.workspace_ref, logs: [ outside_path ])
        expect(PreviewCommandSource.new(runtime_session.workspace_ref).resolve.log_paths).to eq([ outside_path ])

        expect(provider.logs(runtime_session.id, 0, {})).to eq(entries: [], cursor: 0)
      end
    end

    it "ignores a configured log path that traverses outside the workspace" do
      Dir.mktmpdir do |parent|
        workspace = File.join(parent, "workspace")
        FileUtils.mkdir_p(workspace)
        runtime_session.update!(workspace_ref: workspace)
        File.write(File.join(parent, "outside.log"), "outside\n")

        configure_preview(runtime_session.workspace_ref, logs: [ "../outside.log" ])
        expect(PreviewCommandSource.new(runtime_session.workspace_ref).resolve.log_paths).to eq([ "../outside.log" ])

        expect(provider.logs(runtime_session.id, 0, {})).to eq(entries: [], cursor: 0)
      end
    end

    it "ignores an in-workspace symlink that resolves outside the workspace" do
      Dir.mktmpdir do |parent|
        workspace = File.join(parent, "workspace")
        FileUtils.mkdir_p(workspace)
        runtime_session.update!(workspace_ref: workspace)
        outside_path = File.join(parent, "outside.log")
        File.write(outside_path, "outside\n")
        File.symlink(outside_path, File.join(workspace, "leak.log"))

        configure_preview(runtime_session.workspace_ref, logs: [ "leak.log" ])
        expect(PreviewCommandSource.new(runtime_session.workspace_ref).resolve.log_paths).to eq([ "leak.log" ])

        expect(provider.logs(runtime_session.id, 0, {})).to eq(entries: [], cursor: 0)
      end
    end
  end

  describe "#stop_session" do
    it "kills both the browser session and the preview process" do
      Mcp::Tools::AgentPreviewRegistry.register(key: runtime_session.workspace_ref, pid: 424_247, port: 3001)
      SyrusBrowser::SessionRegistry.fetch("runtime_session:#{runtime_session.id}")

      expect(provider.stop_session(runtime_session.id)).to be true

      expect(transport).to have_received(:close)
      expect(Mcp::Tools::AgentPreviewRegistry.get(runtime_session.workspace_ref)).to be_nil
    end
  end
end
