require "rails_helper"

RSpec.describe SyrusBrowser::RuntimeSessionProvider do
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

  describe ".detect" do
    it "is true when PreviewCommandSource resolves a config for the workspace" do
      allow(PreviewCommandSource).to receive(:new).with("/workspace").and_return(double(resolve: double))

      expect(described_class.detect(repository, workspace_path: "/workspace")).to be_truthy
    end

    it "is false when there is no resolvable preview config" do
      allow(PreviewCommandSource).to receive(:new).with("/workspace").and_return(double(resolve: nil))

      expect(described_class.detect(repository, workspace_path: "/workspace")).to be false
    end

    it "is false when no workspace_path is given" do
      expect(described_class.detect(repository, {})).to be false
    end
  end

  describe ".capabilities" do
    it "matches DOC-17's RuntimeCapability shape" do
      expect(described_class.capabilities(repository, {})).to eq(
        stream: "screenshot",
        input: %w[click fill type hover keyboard pointer touch drag drop upload],
        inspect: %w[semantic_dom stable_refs screenshot wait],
        build: %w[dev_server hot_reload],
        artifacts: %w[screenshots logs],
        interaction: %w[click fill hover keyboard pointer touch drag drop upload evaluate],
        viewport: %w[resize emulate]
      )
    end
  end

  describe "#start_session" do
    it "launches the dev server via the shared PreviewProcessLauncher, keyed by workspace_ref" do
      result = PreviewProcessLauncher::Result.new(pid: 123, port: 3001, url: "http://localhost:3001", reused: false)
      launcher = instance_double(PreviewProcessLauncher)
      allow(PreviewProcessLauncher).to receive(:new).with("/workspace/chat-1", run: nil).and_return(launcher)
      expect(launcher).to receive(:launch!).with(key: "/workspace/chat-1", port: 3001).and_return(result)

      metadata = provider.start_session("/workspace/chat-1", { port: 3001 })

      expect(metadata).to eq(workspace_ref: "/workspace/chat-1", pid: 123, port: 3001, url: "http://localhost:3001")
    end

    it "attributes the preview's processes to the runtime session's Run" do
      review_run = instance_double(Run)
      review_session = instance_double(RuntimeSession, id: 123, run: review_run)
      launcher = instance_double(PreviewProcessLauncher)
      allow(PreviewProcessLauncher).to receive(:new).with("/workspace/chat-1", run: review_run).and_return(launcher)
      allow(launcher).to receive(:launch!).and_return(
        PreviewProcessLauncher::Result.new(pid: 424_246, port: 3001, url: "http://localhost:3001", reused: false)
      )
      allow(provider).to receive(:launch).with(123, url: "http://localhost:3001").and_return(error: false)
      provider.start_session("/workspace/chat-1", { runtime_session: review_session })

      expect(PreviewProcessLauncher).to have_received(:new).with("/workspace/chat-1", run: review_run)
    end

    it "defaults to port 3001 when no port is configured" do
      launcher = instance_double(PreviewProcessLauncher)
      allow(PreviewProcessLauncher).to receive(:new).and_return(launcher)
      allow(Mcp::Tools::AgentPreviewRegistry).to receive(:with_available_port).with(3001).and_yield(3001)
      expect(launcher).to receive(:launch!).with(key: "/workspace/chat-1", port: 3001).and_return(
        PreviewProcessLauncher::Result.new(pid: 424_243, port: 3001, url: "http://localhost:3001", reused: false)
      )

      provider.start_session("/workspace/chat-1", {})
    end

    it "allocates a distinct default port and opens the Runtime Session's app URL" do
      launcher = instance_double(PreviewProcessLauncher)
      allow(PreviewProcessLauncher).to receive(:new).with("/workspace/chat-1", run: nil).and_return(launcher)
      allow(Mcp::Tools::AgentPreviewRegistry).to receive(:with_available_port).with(3001).and_yield(3002)
      expect(launcher).to receive(:launch!).with(key: "/workspace/chat-1", port: 3002).and_return(
        PreviewProcessLauncher::Result.new(pid: 424_248, port: 3002, url: "http://localhost:3002", reused: false)
      )
      expect(provider).to receive(:launch).with(runtime_session.id, url: "http://localhost:3002")
        .and_return(error: false, content: [])

      metadata = provider.start_session("/workspace/chat-1", runtime_session: runtime_session)

      expect(metadata).to include(port: 3002, url: "http://localhost:3002")
    end

    it "cleans up the app process when the browser cannot open its URL" do
      launcher = instance_double(PreviewProcessLauncher)
      allow(PreviewProcessLauncher).to receive(:new).and_return(launcher)
      allow(launcher).to receive(:launch!).and_return(
        PreviewProcessLauncher::Result.new(pid: 424_249, port: 3002, url: "http://localhost:3002", reused: false)
      )
      allow(provider).to receive(:launch).and_return(error: true, content: [])
      expect(Mcp::Tools::AgentPreviewRegistry).to receive(:kill).with("/workspace/chat-1")

      expect { provider.start_session("/workspace/chat-1", port: 3002, runtime_session: runtime_session) }
        .to raise_error(described_class::SessionNotFoundError, /failed to open/)
    end

    it "reopens the same app URL when a repeated start reuses the preview" do
      launcher = instance_double(PreviewProcessLauncher)
      result = PreviewProcessLauncher::Result.new(
        pid: 424_250, port: 3002, url: "http://localhost:3002", reused: true
      )
      allow(PreviewProcessLauncher).to receive(:new).and_return(launcher)
      expect(launcher).to receive(:launch!).twice.and_return(result)
      expect(provider).to receive(:launch)
        .with(runtime_session.id, url: "http://localhost:3002").twice
        .and_return(error: false, content: [])

      first = provider.start_session("/workspace/chat-1", port: 3002, runtime_session: runtime_session)
      second = provider.start_session("/workspace/chat-1", port: 3002, runtime_session: runtime_session)

      expect(second).to eq(first)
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
    it "kills the existing preview process and starts a fresh one" do
      Mcp::Tools::AgentPreviewRegistry.register(key: runtime_session.workspace_ref, pid: 424_244, port: 3001)
      allow(Mcp::Tools::AgentPreviewRegistry).to receive(:kill).with(runtime_session.workspace_ref).and_call_original

      result = PreviewProcessLauncher::Result.new(pid: 424_245, port: 3001, url: "http://localhost:3001", reused: false)
      launcher = instance_double(PreviewProcessLauncher, launch!: result)
      allow(PreviewProcessLauncher).to receive(:new).and_return(launcher)
      allow(provider).to receive(:launch).with(runtime_session.id, url: "http://localhost:3001").and_return(error: false)

      metadata = provider.build_or_reload(runtime_session.id, {})

      expect(Mcp::Tools::AgentPreviewRegistry).to have_received(:kill).with(runtime_session.workspace_ref)
      expect(metadata).to eq(
        workspace_ref: runtime_session.workspace_ref, pid: 424_245, port: 3001, url: "http://localhost:3001"
      )
    end
  end

  describe "#launch" do
    it "raises when there is no running dev server for the session" do
      expect { provider.launch(runtime_session.id, {}) }.to raise_error(described_class::SessionNotFoundError)
    end

    it "navigates the session's browser to the dev server URL via NavigateTool" do
      Mcp::Tools::AgentPreviewRegistry.register(key: runtime_session.workspace_ref, pid: 424_246, port: 4000)
      response = MCP::Tool::Response.new([ { type: "text", text: "navigated" } ])
      expect(SyrusBrowser::NavigateTool).to receive(:call)
        .with(server_context: { runtime_session: runtime_session }, url: "http://127.0.0.1:4000/")
        .and_return(response)

      result = provider.launch(runtime_session.id, {})

      expect(result).to eq(error: false, content: response.content)
    end

    it "honors an explicit path option" do
      Mcp::Tools::AgentPreviewRegistry.register(key: runtime_session.workspace_ref, pid: 424_246, port: 4000)
      response = MCP::Tool::Response.new([])
      expect(SyrusBrowser::NavigateTool).to receive(:call)
        .with(server_context: { runtime_session: runtime_session }, url: "http://127.0.0.1:4000/dashboard")
        .and_return(response)

      provider.launch(runtime_session.id, { path: "/dashboard" })
    end
  end

  describe "#snapshot" do
    it "delegates to ScreenshotTool instead of re-driving Playwright" do
      response = MCP::Tool::Response.new([ { type: "image", data: "abc", mimeType: "image/png" } ])
      expect(SyrusBrowser::ScreenshotTool).to receive(:call)
        .with(server_context: { runtime_session: runtime_session }, target: "e1")
        .and_return(response)

      result = provider.snapshot(runtime_session.id, { target: "e1" })

      expect(result).to eq(error: false, content: response.content)
    end
  end

  describe "#inspect" do
    it "raises NotImplementedError when called with no session_id, like a bare Kernel#inspect" do
      expect { provider.inspect }.to raise_error(NotImplementedError)
    end

    it "delegates to SnapshotTool when given a session_id" do
      response = MCP::Tool::Response.new([ { type: "text", text: "tree" } ])
      expect(SyrusBrowser::SnapshotTool).to receive(:call)
        .with(server_context: { runtime_session: runtime_session })
        .and_return(response)

      result = provider.inspect(runtime_session.id)

      expect(result).to eq(error: false, content: response.content)
    end
  end

  describe "#input" do
    it "rejects the event when the agent holds no active input lease" do
      result = provider.input(runtime_session.id, { type: "click" })

      expect(result[:error]).to eq("lease_required")
    end

    it "delegates target-based pointer input to the authoritative click tool" do
      browser_session = instance_double(SyrusBrowser::Session, call_tool: { "result" => { "content" => [] } })
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "click a button")

      result = provider.input(
        runtime_session.id,
        { type: "pointer", action: "click", target: "e3", "_runtime_control_owner" => "agent" }
      )

      expect(result[:error]).to be false
      expect(result[:delivered]).to be true
      expect(browser_session).to have_received(:call_tool).with(
        name: "browser_click",
        arguments: { "target" => "e3" }
      )
    ensure
      SyrusBrowser::SessionRegistry.reset!
    end

    it "delegates target-based text input to Playwright for an operator lease" do
      browser_session = instance_double(SyrusBrowser::Session, call_tool: { "result" => { "content" => [] } })
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
      RuntimeControlLease.acquire!(
        runtime_session: runtime_session,
        owner: "user",
        owner_ref: "operator:#{user.id}",
        mode: "input",
        reason: "manual input"
      )

      result = provider.input(runtime_session.id, { type: "text", target: "e4", text: "hello", "_runtime_control_owner" => "user" })

      expect(result[:error]).to be false
      expect(browser_session).to have_received(:call_tool).with(name: "browser_type", arguments: { "target" => "e4", "text" => "hello" })
    ensure
      SyrusBrowser::SessionRegistry.reset!
    end

    it "delegates keyboard input to Playwright instead of dispatching a DOM event" do
      browser_session = instance_double(SyrusBrowser::Session, call_tool: { "result" => { "content" => [] } })
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "submit form")

      result = provider.input(runtime_session.id, { type: "key", key: "Enter", "_runtime_control_owner" => "agent" })

      expect(result[:error]).to be false
      expect(browser_session).to have_received(:call_tool).with(name: "browser_press_key", arguments: { "key" => "Enter" })
    ensure
      SyrusBrowser::SessionRegistry.reset!
    end

    it "delegates the remaining compatibility event types to their authoritative browser tools" do
      browser_session = instance_double(SyrusBrowser::Session, call_tool: { "result" => { "content" => [] } })
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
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
        expect(browser_session).to have_received(:call_tool).with(expected_call)
      end
    ensure
      SyrusBrowser::SessionRegistry.reset!
    end

    it "delivers advertised resize events idempotently at mobile and desktop dimensions" do
      browser_session = instance_double(SyrusBrowser::Session, call_tool: { "result" => { "content" => [] } })
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
      lease = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "check responsive layouts")
      recorded = []
      allow_any_instance_of(RuntimeControlLease).to receive(:record_input!) { |record, event| recorded << [ record.id, event ] }

      [ [ 390, 844 ], [ 390, 844 ], [ 1440, 900 ] ].each do |width, height|
        result = provider.input(runtime_session.id, {
          type: "resize", width: width, height: height, "_runtime_control_owner" => "agent"
        })
        expect(result).to include(error: false, delivered: true)
      end

      expect(browser_session).to have_received(:call_tool)
        .with(name: "browser_resize", arguments: { "width" => 390, "height" => 844 }).twice
      expect(browser_session).to have_received(:call_tool)
        .with(name: "browser_resize", arguments: { "width" => 1440, "height" => 900 })
      expect(recorded).to contain_exactly(
        [ lease.id, hash_including("type" => "resize", "width" => 390, "height" => 844) ],
        [ lease.id, hash_including("type" => "resize", "width" => 390, "height" => 844) ],
        [ lease.id, hash_including("type" => "resize", "width" => 1440, "height" => 900) ]
      )
    ensure
      SyrusBrowser::SessionRegistry.reset!
    end

    it "delivers advertised emulation events through the authoritative emulation tool" do
      encoded = Base64.strict_encode64(JSON.generate(
        viewport: { width: 393, height: 852 }, device_scale_factor: 3,
        is_mobile: true, has_touch: true, user_agent: "", safe_area_insets: { top: 0, right: 0, bottom: 0, left: 0 },
        color_scheme: nil, reduced_motion: nil
      ))
      browser_session = instance_double(SyrusBrowser::Session, call_tool: {
        "result" => { "content" => [ { "type" => "text", "text" => "#{SyrusBrowser::EmulateTool::STATE_MARKER}#{encoded}" } ] }
      })
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
      lease = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "check mobile emulation")
      expect_any_instance_of(RuntimeControlLease).to receive(:record_input!).with(
        hash_including("type" => "emulate", "preset" => "iphone-15-pro"), sensitive: false
      ) do |record|
        expect(record.id).to eq(lease.id)
      end

      result = provider.input(runtime_session.id, {
        type: "emulate", preset: "iphone-15-pro", "_runtime_control_owner" => "agent"
      })

      expect(result).to include(error: false, delivered: true)
      expect(browser_session).to have_received(:call_tool).with(
        name: "browser_run_code_unsafe", arguments: { "code" => include('"width":393', '"height":852') }
      )
    ensure
      SyrusBrowser::SessionRegistry.reset!
    end

    it "finishes an admitted viewport mutation before operator abort returns" do
      mutation_started = Queue.new
      finish_mutation = Queue.new
      abort_finished = Queue.new
      browser_session = instance_double(SyrusBrowser::Session)
      allow(browser_session).to receive(:call_tool) do
        mutation_started << true
        finish_mutation.pop
        { "result" => { "content" => [] } }
      end
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "check responsive layouts")

      mutation = Thread.new do
        provider.input(runtime_session.id, {
          type: "resize", width: 390, height: 844, "_runtime_control_owner" => "agent"
        })
      end
      mutation_started.pop
      abort = Thread.new do
        RuntimeControlLease.abort_agent_control!(runtime_session: runtime_session, reason: "operator takeover")
        abort_finished << true
      end

      expect { Timeout.timeout(0.05) { abort_finished.pop } }.to raise_error(Timeout::Error)
      finish_mutation << true
      expect(mutation.value).to include(error: false, delivered: true)
      abort.value
      expect(abort_finished.pop).to be(true)
      expect(runtime_session.active_agent_input_lease).to be_nil
      expect(provider.input(runtime_session.id, type: "resize", width: 1440, height: 900)).to include(error: "lease_required")
      expect(browser_session).to have_received(:call_tool).once
    ensure
      finish_mutation << true if finish_mutation && finish_mutation.empty?
      mutation&.join
      abort&.join
      SyrusBrowser::SessionRegistry.reset!
    end

    it "rejects malformed resize events without mutating the browser" do
      browser_session = instance_double(SyrusBrowser::Session, call_tool: { "result" => { "content" => [] } })
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "check responsive layouts")

      result = provider.input(runtime_session.id, {
        type: "resize", width: 390.5, height: 844, "_runtime_control_owner" => "agent"
      })

      expect(result).to include(error: true, delivered: false)
      expect(result[:content].first[:text]).to include("width must be an integer between 1 and 10000")
      expect(browser_session).not_to have_received(:call_tool)
    ensure
      SyrusBrowser::SessionRegistry.reset!
    end

    it "delivers coordinate pointer input through Playwright's mouse and records it on the lease" do
      browser_session = instance_double(SyrusBrowser::Session, call_tool: { "result" => { "content" => [] } })
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
      lease = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "user", owner_ref: "operator:#{user.id}", mode: "input", reason: "manual input")
      recorded = []
      allow_any_instance_of(RuntimeControlLease).to receive(:record_input!) { |record, event| recorded << [ record.id, event ] }

      result = provider.input(runtime_session.id, {
        type: "pointer", action: "click", x: 40, y: 60, normalized_x: 0.25, normalized_y: 0.5,
        pointer_type: "mouse", button: 0, ctrl_key: true, shift_key: true, "_runtime_control_owner" => "user"
      })

      expect(result[:error]).to be false
      expect(result[:delivered]).to be true
      expect(browser_session).to have_received(:call_tool) do |name:, arguments:|
        expect(name).to eq("browser_run_code_unsafe")
        code = arguments.fetch("code")
        expect(code).to include("page.mouse.click", "page.keyboard.down", '"normalized_x":0.25', '"modifiers":["Control","Shift"]', '"button":"left"')
      end
      expect(recorded).to include([ lease.id, hash_including(normalized_x: 0.25, tool: "browser_pointer_at") ])
    ensure
      SyrusBrowser::SessionRegistry.reset!
    end

    it "taps through Playwright's touchscreen for touch pointer input" do
      browser_session = instance_double(SyrusBrowser::Session, call_tool: { "result" => { "content" => [] } })
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "tap")

      result = provider.input(runtime_session.id, { type: "touch", action: "click", x: 5, y: 6, "_runtime_control_owner" => "agent" })

      expect(result[:error]).to be false
      expect(browser_session).to have_received(:call_tool) do |name:, arguments:|
        expect(name).to eq("browser_run_code_unsafe")
        expect(arguments.fetch("code")).to include("page.touchscreen.tap", '"pointer_type":"touch"', '"x":5.0')
      end
    ensure
      SyrusBrowser::SessionRegistry.reset!
    end

    it "pastes target-less text into the focused element through Playwright's keyboard" do
      browser_session = instance_double(SyrusBrowser::Session, call_tool: { "result" => { "content" => [] } })
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "user", owner_ref: "operator:#{user.id}", mode: "input", reason: "manual input")

      result = provider.input(runtime_session.id, { type: "text", text: "he said \"hi\"", "_runtime_control_owner" => "user" })

      expect(result[:error]).to be false
      expect(browser_session).to have_received(:call_tool) do |name:, arguments:|
        expect(name).to eq("browser_run_code_unsafe")
        expect(arguments.fetch("code")).to include('page.keyboard.insertText("he said \\"hi\\"")')
      end
    ensure
      SyrusBrowser::SessionRegistry.reset!
    end

    it "carries held keyboard modifiers as a Playwright chord" do
      browser_session = instance_double(SyrusBrowser::Session, call_tool: { "result" => { "content" => [] } })
      SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "save")

      provider.input(runtime_session.id, { type: "keyboard", key: "s", ctrl_key: true, shift_key: true, "_runtime_control_owner" => "agent" })
      provider.input(runtime_session.id, { type: "keyboard", key: "Shift", shift_key: true, "_runtime_control_owner" => "agent" })

      expect(browser_session).to have_received(:call_tool).with(name: "browser_press_key", arguments: { "key" => "Control+Shift+s" })
      expect(browser_session).to have_received(:call_tool).with(name: "browser_press_key", arguments: { "key" => "Shift" })
    ensure
      SyrusBrowser::SessionRegistry.reset!
    end

    it "rejects pointer input with neither a target nor coordinates after recording it on the lease" do
      lease = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "click a button")
      # Input control resolves the lease under the session row lock, so the
      # recorded attempt lands on that locked copy of the same lease.
      expect_any_instance_of(RuntimeControlLease).to receive(:record_input!) do |recorded, event|
        expect(recorded.id).to eq(lease.id)
        expect(event).to include("type" => "pointer")
      end

      result = provider.input(runtime_session, { type: "pointer", action: "click", "_runtime_control_owner" => "agent" })

      expect(result[:error]).to be true
      expect(result[:content].first[:text]).to include("either a stable target/ref or viewport coordinates")
    end

    it "records unsupported input attempts on the active lease before returning an error" do
      lease = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "interact with the page")
      # Input control resolves the lease under the session row lock, so the
      # recorded attempt lands on that locked copy of the same lease.
      expect_any_instance_of(RuntimeControlLease).to receive(:record_input!) do |recorded, event|
        expect(recorded.id).to eq(lease.id)
        expect(event).to include("type" => "scroll", "delta_y" => 100)
      end

      result = provider.input(runtime_session, { type: "scroll", delta_y: 100, "_runtime_control_owner" => "agent" })

      expect(result[:error]).to be true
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
      allow(PreviewCommandSource).to receive(:new).with(runtime_session.workspace_ref).and_return(double(resolve: nil))

      expect(provider.logs(runtime_session.id, 0, {})).to eq(entries: [], cursor: 0)
    end

    it "returns lines after the cursor and advances it" do
      Dir.mktmpdir do |dir|
        runtime_session.update!(workspace_ref: dir)
        log_path = File.join(dir, "development.log")
        File.write(log_path, "line1\nline2\nline3\n")

        source = double(log_paths: [ log_path ])
        allow(PreviewCommandSource).to receive(:new).with(runtime_session.workspace_ref).and_return(double(resolve: source))

        result = provider.logs(runtime_session.id, 1, {})

        expect(result).to eq(entries: %w[line2 line3], cursor: 3)
      end
    end

    it "ignores an absolute configured log path outside the workspace" do
      Dir.mktmpdir do |workspace|
        runtime_session.update!(workspace_ref: workspace)
        outside_path = File.join(Dir.tmpdir, "browser-runtime-session-outside.log")
        File.write(outside_path, "outside\n")

        source = double(log_paths: [ outside_path ])
        allow(PreviewCommandSource).to receive(:new).with(runtime_session.workspace_ref).and_return(double(resolve: source))

        expect(provider.logs(runtime_session.id, 0, {})).to eq(entries: [], cursor: 0)
      ensure
        FileUtils.rm_f(outside_path) if outside_path
      end
    end

    it "ignores a configured log path that traverses outside the workspace" do
      Dir.mktmpdir do |parent|
        workspace = File.join(parent, "workspace")
        FileUtils.mkdir_p(workspace)
        runtime_session.update!(workspace_ref: workspace)
        File.write(File.join(parent, "outside.log"), "outside\n")

        source = double(log_paths: [ "../outside.log" ])
        allow(PreviewCommandSource).to receive(:new).with(runtime_session.workspace_ref).and_return(double(resolve: source))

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

        source = double(log_paths: [ "leak.log" ])
        allow(PreviewCommandSource).to receive(:new).with(runtime_session.workspace_ref).and_return(double(resolve: source))

        expect(provider.logs(runtime_session.id, 0, {})).to eq(entries: [], cursor: 0)
      end
    end
  end

  describe "#stop_session" do
    it "kills both the browser session and the preview process" do
      Mcp::Tools::AgentPreviewRegistry.register(key: runtime_session.workspace_ref, pid: 424_247, port: 3001)
      allow(SyrusBrowser::SessionRegistry).to receive(:kill)

      expect(provider.stop_session(runtime_session.id)).to be true

      expect(SyrusBrowser::SessionRegistry).to have_received(:kill).with("runtime_session:#{runtime_session.id}")
      expect(Mcp::Tools::AgentPreviewRegistry.get(runtime_session.workspace_ref)).to be_nil
    end
  end
end
