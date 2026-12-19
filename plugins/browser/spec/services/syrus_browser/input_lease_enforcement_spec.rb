require "rails_helper"

RSpec.describe "SyrusBrowser input-lease enforcement (DOC-17)" do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let(:runtime_session) do
    RuntimeSession.create!(
      repository: repository, chat_session: chat_session,
      workspace_ref: "/workspace/chat-1", provider_key: "browser", display_name: "Browser", state: "running"
    )
  end
  let(:session) { instance_double(SyrusBrowser::Session, call_tool: { "result" => { "content" => [] } }, close: nil) }

  before { SyrusBrowser::SessionRegistry.session_factory = ->(_key) { session } }
  after { SyrusBrowser::SessionRegistry.reset! }

  describe "requires_input_lease?" do
    it "classifies every registered tool as lease-enforced or explicitly exempt" do
      enforced, exempt = SyrusBrowser::McpToolSet::TOOL_CLASSES.partition(&:requires_input_lease?)

      expect(enforced & SyrusBrowser::McpToolSet::INPUT_LEASE_EXEMPT_TOOL_CLASSES).to be_empty
      expect(exempt).to match_array(SyrusBrowser::McpToolSet::INPUT_LEASE_EXEMPT_TOOL_CLASSES)
    end

    it "flags the pointer/keyboard input tools" do
      expect(SyrusBrowser::ClickTool.requires_input_lease?).to be true
      expect(SyrusBrowser::FillTool.requires_input_lease?).to be true
      expect(SyrusBrowser::HoverTool.requires_input_lease?).to be true
      expect(SyrusBrowser::PressKeyTool.requires_input_lease?).to be true
      expect(SyrusBrowser::DragTool.requires_input_lease?).to be true
      expect(SyrusBrowser::DropTool.requires_input_lease?).to be true
      expect(SyrusBrowser::FileUploadTool.requires_input_lease?).to be true
      expect(SyrusBrowser::EvaluateTool.requires_input_lease?).to be true
      expect(SyrusBrowser::ResizeTool.requires_input_lease?).to be true
      expect(SyrusBrowser::EmulateTool.requires_input_lease?).to be true
    end

    it "leaves navigation, observation, and lifecycle tools ungated" do
      expect(SyrusBrowser::NavigateTool.requires_input_lease?).to be false
      expect(SyrusBrowser::SnapshotTool.requires_input_lease?).to be false
      expect(SyrusBrowser::ScreenshotTool.requires_input_lease?).to be false
      expect(SyrusBrowser::WaitForTool.requires_input_lease?).to be false
      expect(SyrusBrowser::CloseTool.requires_input_lease?).to be false
    end
  end

  describe "against a Coding Mode RuntimeSession" do
    it "rejects browser_click without an active agent input lease" do
      response = SyrusBrowser::ClickTool.call(target: "e1", server_context: { runtime_session: runtime_session })

      expect(response).to be_error
      expect(response.content.first[:text]).to include("lease_required")
      expect(session).not_to have_received(:call_tool)
    end

    it "rejects browser_fill and browser_hover the same way" do
      fill_response = SyrusBrowser::FillTool.call(target: "e1", text: "hi", server_context: { runtime_session: runtime_session })
      hover_response = SyrusBrowser::HoverTool.call(target: "e1", server_context: { runtime_session: runtime_session })

      expect(fill_response).to be_error
      expect(fill_response.content.first[:text]).to include("lease_required")
      expect(hover_response).to be_error
      expect(hover_response.content.first[:text]).to include("lease_required")
      expect(session).not_to have_received(:call_tool)
    end

    it "rejects browser_drag without an active agent input lease" do
      response = SyrusBrowser::DragTool.call(
        start_target: "e1", end_target: "e2", server_context: { runtime_session: runtime_session }
      )

      expect(response).to be_error
      expect(response.content.first[:text]).to include("lease_required")
      expect(session).not_to have_received(:call_tool)
    end

    it "rejects browser_evaluate without an active agent input lease" do
      response = SyrusBrowser::EvaluateTool.call(
        function: "() => document.title", server_context: { runtime_session: runtime_session }
      )

      expect(response).to be_error
      expect(response.content.first[:text]).to include("lease_required")
      expect(session).not_to have_received(:call_tool)
    end

    it "rejects viewport mutations without an active agent input lease" do
      resize = SyrusBrowser::ResizeTool.call(width: 390, height: 844, server_context: { runtime_session: runtime_session })
      emulate = SyrusBrowser::EmulateTool.call(preset: "iphone-15-pro", server_context: { runtime_session: runtime_session })

      expect(resize).to be_error
      expect(resize.content.first[:text]).to include("lease_required")
      expect(emulate).to be_error
      expect(emulate.content.first[:text]).to include("lease_required")
      expect(session).not_to have_received(:call_tool)
    end

    it "rejects browser_drop without an active agent input lease" do
      response = SyrusBrowser::DropTool.call(
        target: "e1", paths: [ "/tmp/screenshot.png" ], server_context: { runtime_session: runtime_session }
      )

      expect(response).to be_error
      expect(response.content.first[:text]).to include("lease_required")
      expect(session).not_to have_received(:call_tool)
    end

    it "rejects browser_file_upload without an active agent input lease" do
      response = SyrusBrowser::FileUploadTool.call(
        paths: [ "/tmp/screenshot.png" ], server_context: { runtime_session: runtime_session }
      )

      expect(response).to be_error
      expect(response.content.first[:text]).to include("lease_required")
      expect(session).not_to have_received(:call_tool)
    end

    it "allows browser_click once the agent holds an active input lease" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "click a button")

      response = SyrusBrowser::ClickTool.call(target: "e1", server_context: { runtime_session: runtime_session })

      expect(response).not_to be_error
      expect(session).to have_received(:call_tool).with(name: "browser_click", arguments: { "target" => "e1" })
    end

    it "records and serializes a granular viewport mutation with operator abort" do
      mutation_started = Queue.new
      finish_mutation = Queue.new
      abort_finished = Queue.new
      allow(session).to receive(:call_tool) do
        mutation_started << true
        finish_mutation.pop
        { "result" => { "content" => [] } }
      end
      lease = RuntimeControlLease.acquire!(
        runtime_session: runtime_session, owner: "agent", mode: "input", reason: "check responsive layout"
      )
      expect_any_instance_of(RuntimeControlLease).to receive(:record_input!).with(
        hash_including(width: 390, height: 844, tool: "browser_resize"), sensitive: false
      ) do |record|
        expect(record.id).to eq(lease.id)
      end

      mutation = Thread.new do
        SyrusBrowser::ResizeTool.call(width: 390, height: 844, server_context: { runtime_session: runtime_session })
      end
      mutation_started.pop
      abort = Thread.new do
        RuntimeControlLease.abort_agent_control!(runtime_session: runtime_session, reason: "operator takeover")
        abort_finished << true
      end

      expect { Timeout.timeout(0.05) { abort_finished.pop } }.to raise_error(Timeout::Error)
      finish_mutation << true
      expect(mutation.value).not_to be_error
      abort.value
      expect(abort_finished.pop).to be(true)
      expect(runtime_session.active_agent_input_lease).to be_nil

      rejected = SyrusBrowser::ResizeTool.call(
        width: 1440, height: 900, server_context: { runtime_session: runtime_session }
      )
      expect(rejected).to be_error
      expect(rejected.content.first[:text]).to include("lease_required")
      expect(session).to have_received(:call_tool).once
    ensure
      finish_mutation << true if finish_mutation && finish_mutation.empty?
      mutation&.join
      abort&.join
    end

    describe "recorded fill text" do
      let(:run) { Factories.run }
      let(:runtime_session) do
        RuntimeSession.create!(
          repository: repository, chat_session: chat_session, job: run.job, workflow: run.workflow, run: run,
          workspace_ref: "/workspace/chat-1", provider_key: "browser", display_name: "Browser", state: "running"
        )
      end
      let(:field) { { "type" => "text", "autocomplete" => "" } }
      let(:session) { instance_double(SyrusBrowser::Session, close: nil) }

      before do
        allow(session).to receive(:call_tool) do |name:, arguments:|
          next { "result" => { "content" => [] } } unless name == "browser_evaluate"

          { "result" => { "content" => [ { "type" => "text", "text" => "### Result\n#{field.to_json}" } ] } }
        end
        RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "sign in")
      end

      def audit_chunks = run.reload.job_logs.order(:sequence).map(&:chunk).join("\n")

      it "records a password field's text as a redaction marker and length" do
        field.merge!("type" => "password")

        response = SyrusBrowser::FillTool.call(target: "e7", element: "Field", text: "hunter2!", server_context: { runtime_session: runtime_session })

        expect(response).not_to be_error
        expect(session).to have_received(:call_tool).with(name: "browser_type", arguments: hash_including("text" => "hunter2!"))
        expect(audit_chunks).to include('"text":"[redacted]"', '"text_length":8')
        expect(audit_chunks).not_to include("hunter2!")
      end

      it "redacts a credential-autocomplete field reached through runtime_input" do
        field.merge!("autocomplete" => "one-time-code")

        SyrusBrowser::RuntimeSessionProvider.new.input(runtime_session.id, { "type" => "fill", "target" => "e8", "text" => "424242" })

        expect(audit_chunks).not_to include("424242")
        expect(audit_chunks).to include('"text":"[redacted]"', '"text_length":6')
      end

      it "keeps ordinary field text readable" do
        SyrusBrowser::FillTool.call(target: "e9", element: "Search", text: "kittens", server_context: { runtime_session: runtime_session })

        expect(audit_chunks).to include('"text":"kittens"')
      end
    end

    it "allows browser_drag and browser_evaluate once the agent holds an active input lease" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "reorder a list")

      drag_response = SyrusBrowser::DragTool.call(
        start_target: "e1", end_target: "e2", server_context: { runtime_session: runtime_session }
      )
      evaluate_response = SyrusBrowser::EvaluateTool.call(
        function: "() => document.title", server_context: { runtime_session: runtime_session }
      )

      expect(drag_response).not_to be_error
      expect(evaluate_response).not_to be_error
    end

    it "allows browser_drop and browser_file_upload once the agent holds an active input lease" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "attach a file")

      drop_response = SyrusBrowser::DropTool.call(
        target: "e1", paths: [ "/tmp/screenshot.png" ], server_context: { runtime_session: runtime_session }
      )
      upload_response = SyrusBrowser::FileUploadTool.call(
        paths: [ "/tmp/screenshot.png" ], server_context: { runtime_session: runtime_session }
      )

      expect(drop_response).not_to be_error
      expect(upload_response).not_to be_error
    end

    it "does not accept a build/lifecycle lease as a substitute for an input lease" do
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "build", reason: "reloading")

      response = SyrusBrowser::ClickTool.call(target: "e1", server_context: { runtime_session: runtime_session })

      expect(response).to be_error
      expect(response.content.first[:text]).to include("lease_required")
    end

    it "does not require a lease to navigate, since runtime_launch drives navigation without one" do
      response = SyrusBrowser::NavigateTool.call(url: "http://127.0.0.1:3001/", server_context: { runtime_session: runtime_session })

      expect(response).not_to be_error
      expect(session).to have_received(:call_tool).with(name: "browser_navigate", arguments: { "url" => "http://127.0.0.1:3001/" })
    end
  end

  describe "against the workflow Run path (visual_review)" do
    let(:run) { instance_double(Run, id: 99) }

    before { allow(Mcp::Tools).to receive(:run_from_context).and_return(run) }

    it "does not require a lease -- there is no Shared Control concept for a single-agent Run" do
      response = SyrusBrowser::ClickTool.call(target: "e1", server_context: { run_id: 99 })

      expect(response).not_to be_error
      expect(session).to have_received(:call_tool).with(name: "browser_click", arguments: { "target" => "e1" })
    end
  end
end
