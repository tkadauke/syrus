require "rails_helper"
require_relative "../../../fixtures/terminal_app_transcripts"

# Calls the runtime_* tools as the chat sidecar does: through the authorization
# dispatch, with the coding chat owner holding Full access. The dispatch is
# prepended lazily (Mcp::Sidecar.authorize_tool) the first time any sidecar
# tool list is built in the process, so calling the bare classes made this spec
# order-dependent -- ungated alone, but gated (and asking for permission) after
# any chat turn had run earlier in the same process.
RSpec.describe "runtime_terminal lifecycle through runtime_* MCP tools", full_chat_access: :all do
  include ActiveJob::TestHelper

  RUNTIME_TOOLS = [
    Mcp::Tools::RuntimeAcquireControlTool, Mcp::Tools::RuntimeCaptureArtifactTool, Mcp::Tools::RuntimeInputTool,
    Mcp::Tools::RuntimeInspectTool, Mcp::Tools::RuntimeReleaseControlTool, Mcp::Tools::RuntimeStartTool,
    Mcp::Tools::RuntimeStopTool
  ].freeze

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }

  before do
    enable_coding_mode!
    PluginRecord.find_or_create_by!(name: "terminal").update!(enabled: true, disableable: true)
    PluginRecord.find_or_create_by!(name: "runtime_terminal").update!(enabled: true, disableable: true)
    RUNTIME_TOOLS.each { |tool| Mcp::Sidecar.authorize_tool(tool) }
  end

  after { Syrus::PluginRegistry.reset! }

  # refresh_runtime_source! requires the runtime workspace to be a real git
  # checkout with a HEAD revision.
  def init_git_checkout(path)
    git = ["git", "-C", path, "-c", "user.name=Spec", "-c", "user.email=spec@example.com"]
    system(*git, "init", "-q", exception: true)
    system(*git, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
  end

  def parse_tool_response(response)
    JSON.parse(response.content.first[:text])
  end

  it "starts and stops a mapped terminal session without using the terminal HTTP API" do
    clear_enqueued_jobs
    Dir.mktmpdir do |workspace|
      init_git_checkout(workspace)
      allow(ChatWorkspace).to receive(:repo_path_for).with(chat_session, repository).and_return(Pathname.new(workspace))

      start_response = Mcp::Tools::RuntimeStartTool.call(
        provider: "cli_tui",
        server_context: { chat_session: chat_session }
      )

      expect(start_response).not_to be_error
      runtime_payload = parse_tool_response(start_response)
      runtime_session = RuntimeSession.find(runtime_payload.fetch("id"))
      terminal_session = RuntimeTerminal::SessionLink.find_by!(runtime_session: runtime_session).terminal_session

      expect(runtime_session).to have_attributes(
        provider_key: "cli_tui",
        display_name: "Terminal",
        state: "running",
        workspace_ref: workspace
      )
      expect(runtime_session.metadata).to include("terminal_session_id" => terminal_session.id)
      expect(terminal_session).to have_attributes(user_id: user.id, workflow_id: nil, working_directory: workspace)
      expect(TerminalSessionJob).to have_been_enqueued.with(
        terminal_session.id,
        runtime_session_id: runtime_session.id,
        provider_key: "cli_tui"
      ).on_queue("chat")

      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent",
                                   owner_ref: "coding_mode_chat:#{chat_session.id}", mode: "lifecycle", reason: "stop")
      stop_response = Mcp::Tools::RuntimeStopTool.call(
        session_id: runtime_session.id,
        server_context: { chat_session: chat_session }
      )

      expect(stop_response).not_to be_error
      expect(parse_tool_response(stop_response).fetch("state")).to eq("stopped")
      expect(runtime_session.reload.state).to eq("stopped")
      expect(terminal_session.reload.outcome).to eq("killed")
      expect(terminal_session.finished_at).to be_present
    end
  end

  it "routes runtime_inspect and runtime_input through the terminal relay with lease enforcement" do
    relay = RuntimeTerminalFakeRelay.new(replay: "ready\n")

    Dir.mktmpdir do |workspace|
      init_git_checkout(workspace)
      allow(ChatWorkspace).to receive(:repo_path_for).with(chat_session, repository).and_return(Pathname.new(workspace))

      start_response = Mcp::Tools::RuntimeStartTool.call(
        provider: "cli_tui",
        server_context: { chat_session: chat_session }
      )
      runtime_session = RuntimeSession.find(parse_tool_response(start_response).fetch("id"))
      terminal_session = RuntimeTerminal::SessionLink.find_by!(runtime_session: runtime_session).terminal_session
      terminal_session.update!(relay_address: relay.address)

      inspect_response = Mcp::Tools::RuntimeInspectTool.call(
        session_id: runtime_session.id,
        server_context: { chat_session: chat_session }
      )

      expect(parse_tool_response(inspect_response)).to include(
        "kind" => "terminal_screen",
        "generation" => 1,
        "cols" => 80,
        "rows" => 24
      )
      expect(parse_tool_response(inspect_response).fetch("lines").first).to eq("ready")

      scrollback_response = Mcp::Tools::RuntimeInspectTool.call(
        session_id: runtime_session.id,
        options: { mode: "scrollback" },
        server_context: { chat_session: chat_session }
      )
      expect(parse_tool_response(scrollback_response)).to include(
        "kind" => "terminal_scrollback",
        "scrollback" => "ready\n"
      )

      rejected_input = Mcp::Tools::RuntimeInputTool.call(
        session_id: runtime_session.id,
        event: { type: "stdin", data: "whoami\n" },
        server_context: { chat_session: chat_session }
      )
      expect(parse_tool_response(rejected_input)).to include("error" => "lease_required")

      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "typing")
      accepted_input = Mcp::Tools::RuntimeInputTool.call(
        session_id: runtime_session.id,
        event: { type: "stdin", data: "whoami\n" },
        server_context: { chat_session: chat_session }
      )

      expect(parse_tool_response(accepted_input)).to eq("delivered" => true)
      expect(relay.next_control).to eq("type" => "input", "data" => "whoami\n")
    end
  ensure
    RuntimeTerminal::Provider.reset_relay_clients!
    relay&.stop
  end


  it "drives plain and alternate-screen checkpoints through the complete visual evidence loop" do
    relay = RuntimeTerminalFakeRelay.new(replay: TerminalAppTranscripts::PLAIN_INITIAL)

    Dir.mktmpdir do |workspace|
      init_git_checkout(workspace)
      allow(ChatWorkspace).to receive(:repo_path_for).with(chat_session, repository).and_return(Pathname.new(workspace))
      started = Mcp::Tools::RuntimeStartTool.call(
        provider: "cli_tui", options: { columns: 96, rows: 30 }, server_context: { chat_session: chat_session }
      )
      runtime_session = RuntimeSession.find(parse_tool_response(started).fetch("id"))
      terminal_session = RuntimeTerminal::SessionLink.find_by!(runtime_session: runtime_session).terminal_session
      terminal_session.update!(relay_address: relay.address)

      acquired = Mcp::Tools::RuntimeAcquireControlTool.call(
        session_id: runtime_session.id, mode: "input", reason: "terminal checkpoint workflow",
        server_context: { chat_session: chat_session }
      )
      expect(parse_tool_response(acquired)).to include("owner" => "agent", "state" => "active")

      first = parse_tool_response(Mcp::Tools::RuntimeInspectTool.call(
        session_id: runtime_session.id, server_context: { chat_session: chat_session }
      ))
      expect(first).to include("cols" => 96, "rows" => 30, "alternate" => false)
      expect(first.fetch("lines").first).to eq("Name:")
      expect(relay.next_control).to eq("type" => "resize", "cols" => 96, "rows" => 30)

      [
        { type: "stdin", data: "Ada" }, { type: "key", key: "Enter" },
        { type: "key", key: "Shift+Tab" }, { type: "key", key: "F1" },
        { type: "key", key: "Escape" }, { type: "key", key: "Ctrl+L" },
        { type: "resize", cols: 110, rows: 36 }
      ].each do |event|
        response = Mcp::Tools::RuntimeInputTool.call(
          session_id: runtime_session.id, event: event, server_context: { chat_session: chat_session }
        )
        expect(parse_tool_response(response)).to eq("delivered" => true)
      end
      7.times { expect(relay.next_control).to be_present }

      relay.write_output(TerminalAppTranscripts::PLAIN_COMPLETE)
      plain = parse_tool_response(Mcp::Tools::RuntimeInspectTool.call(
        session_id: runtime_session.id,
        options: { after_generation: first.fetch("generation"), wait_for_text: "Hello, Ada!", quiet_ms: 5, timeout_ms: 500 },
        server_context: { chat_session: chat_session }
      ))
      expect(plain).to include("settled" => true, "cols" => 110, "rows" => 36)

      relay.write_output(TerminalAppTranscripts::ALTERNATE_SCREEN)
      tui = parse_tool_response(Mcp::Tools::RuntimeInspectTool.call(
        session_id: runtime_session.id,
        options: { after_generation: plain.fetch("generation"), wait_for_text: "verify visual evidence", timeout_ms: 500 },
        server_context: { chat_session: chat_session }
      ))
      expect(tui).to include("settled" => true, "alternate" => true)

      capture = parse_tool_response(Mcp::Tools::RuntimeCaptureArtifactTool.call(
        session_id: runtime_session.id, checkpoint_label: "task selected",
        server_context: { chat_session: chat_session }
      ))
      runtime_session.reload
      expect(capture).to include(
        "screen_generation" => tui.fetch("generation"), "checkpoint_label" => "task selected",
        "latest_frame_url" => runtime_session.latest_frame_url
      )
      document = Document.find(capture.fetch("document_id"))
      png = document.file.download
      expect(png).to start_with("\x89PNG\r\n\x1a\n".b)
      expect(png.byteslice(16, 8).unpack("N2")).to eq([ 1_100, 720 ])
      expect(chat_session.chat_attachments.find_by(attachable: document)).to be_present
      expect(runtime_session.active_agent_input_lease).to be_present

      released = parse_tool_response(Mcp::Tools::RuntimeReleaseControlTool.call(
        session_id: runtime_session.id, server_context: { chat_session: chat_session }
      ))
      expect(released.fetch("released").sole.fetch("state")).to eq("released")

      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input")
      RuntimeControlLease.abort_agent_control!(runtime_session: runtime_session, reason: "operator takeover")
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "user", mode: "input")
      preempted = parse_tool_response(Mcp::Tools::RuntimeInputTool.call(
        session_id: runtime_session.id, event: { type: "key", key: "Enter" },
        server_context: { chat_session: chat_session }
      ))
      expect(preempted).to include("error" => "lease_required")

      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent",
                                   owner_ref: "coding_mode_chat:#{chat_session.id}", mode: "lifecycle", reason: "stop")
      stopped = Mcp::Tools::RuntimeStopTool.call(
        session_id: runtime_session.id, server_context: { chat_session: chat_session }
      )
      expect(parse_tool_response(stopped)).to include("state" => "stopped")
      expect(terminal_session.reload).to have_attributes(outcome: "killed")
    end
  ensure
    RuntimeTerminal::Provider.reset_relay_clients!
    relay&.stop
  end
end
