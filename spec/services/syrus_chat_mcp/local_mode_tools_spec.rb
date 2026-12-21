require "rails_helper"

RSpec.describe "Local Mode MCP tools" do
  let(:user) { Factories.user }
  let(:chat_session) { ChatSession.create!(user: user, mode: "local") }
  let(:daemon_session) do
    chat_session.create_local_daemon_session!(
      user: user,
      auth_token: "tok"
    )
  end

  def server_with(*tools)
    turn_message = chat_session.messages.create!(
      role: "user", content: { "text" => "Work locally" }, sender_user: user
    )
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: tools,
      server_context: { chat_session: chat_session, current_message: turn_message }
    )
  end

  def call_tool(server, name, arguments = {})
    raw = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: arguments } }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def stub_dispatch(tool_name, arguments, result: nil, error: nil)
    call = instance_double(LocalToolCall)
    outcome = result
    allow(daemon_session).to receive(:dispatch_tool_call!).with(tool_name, arguments).and_return(call)
    allow(call).to receive(:wait_for_result).and_return(outcome)
    allow(call).to receive(:reload).and_return(call)
    allow(call).to receive(:error).and_return(error)
  end

  def grant_session_authority(tool_name, arguments)
    Permissions::LocalModeAuthorization.grant_after_confirmation(chat_session: chat_session, tool_name: tool_name, arguments: arguments)
  end

  def grant_local_tool_access(tool)
    management = Permissions::Management.new(user)
    operation = McpToolRegistry.entry_for(tool).descriptor.operation
    plan = management.profile_plan(profile_key: "full_access@v1", subject_selector_type: "local_chat")
    plan[:replacements].select! { |replacement| replacement[:descriptor].operation == operation }
    management.apply_profile!(plan:, actor: user)
  end

  shared_examples "disconnected daemon" do |tool_name, arguments = {}|
    it "returns an error when no daemon session exists" do
      server = server_with(described_class)
      response = call_tool(server, tool_name, arguments)

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("not connected")
    end

    it "returns an error when the daemon session is not connected" do
      session = chat_session.create_local_daemon_session!(user: user, auth_token: "tok")
      session.update!(disconnected_at: Time.current)
      server = server_with(described_class)

      response = call_tool(server, tool_name, arguments)

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("not connected")
    end
  end

  describe Mcp::Tools::ReadFileTool do
    include_examples "disconnected daemon", "read_file", { path: "README.md" }

    it "dispatches read_file to the daemon and returns the result" do
      stub_dispatch("read_file", { path: "README.md" }, result: { content: "# Project" })
      allow(chat_session).to receive(:local_daemon_session).and_return(daemon_session)
      server = server_with(described_class)

      expect {
        response = call_tool(server, "read_file", { path: "README.md" })

        expect(response.dig(:result, :isError)).to be_falsey
        payload = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
        expect(payload[:content]).to eq("# Project")
      }.not_to change(ChatPendingAction, :count)
    end

    it "does not turn daemon results into null" do
      stub_dispatch("read_file", { path: "README.md" }, result: { content: "# Project" })
      allow(chat_session).to receive(:local_daemon_session).and_return(daemon_session)
      server = server_with(described_class)

      response = call_tool(server, "read_file", { path: "README.md" })

      expect(response.dig(:result, :content, 0, :text)).not_to eq("null")
    end
  end

  describe Mcp::Tools::WriteFileTool do
    include_examples "disconnected daemon", "write_file", { path: "foo.rb", content: "# hello" }

    it "creates a pending action and does not dispatch write_file until confirmed" do
      daemon_session
      allow_any_instance_of(LocalToolCall).to receive(:wait_for_result).and_return({ written: true })
      server = server_with(described_class)

      expect {
        response = call_tool(server, "write_file", { path: "app/foo.rb", content: "class Foo; end" })

        expect(response.dig(:result, :isError)).to be_falsey
        payload = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
        expect(payload).to include(pending_action_id: be_present, state: "pending")
      }.to change(ChatPendingAction, :count).by(1)
        .and change(LocalToolCall, :count).by(0)

      action = ChatPendingAction.last
      expect(action).to have_attributes(
        action: "local_tool_call",
        payload: include(
          "tool_name" => "write_file",
          "arguments" => include("path" => "app/foo.rb", "content" => "class Foo; end"),
          "daemon_session_id" => daemon_session.id,
          "turn_author_id" => user.id
        )
      )
      expect(PendingActions::LocalToolCall.new(action).presentation_detail).to include("app/foo.rb")

      expect {
        action.confirm!(user: user)
      }.to change(LocalToolCall, :count).by(1)
      expect(action.reload).to be_confirmed
    end

    it "refuses confirmation after the connected daemon workspace changes" do
      daemon_session.update!(connection_id: "shown-connection", daemon_workspace_root: "/shown", daemon_repo: "owner/shown", daemon_branch: "main")
      allow_any_instance_of(LocalToolCall).to receive(:wait_for_result).and_return({ written: true })
      server = server_with(described_class)
      call_tool(server, "write_file", { path: "app/foo.rb", content: "changed" })
      action = ChatPendingAction.last

      daemon_session.update!(connection_id: "replacement-connection", daemon_workspace_root: "/other", daemon_repo: "owner/other")

      expect {
        action.confirm!(user: user)
      }.to raise_error(ArgumentError, /daemon or workspace changed/)
        .and change(LocalToolCall, :count).by(0)
      expect(action.reload).to be_failed
      expect(action.execution_error).to include("daemon or workspace changed")
    end
  end

  describe Mcp::Tools::ListFilesTool do
    include_examples "disconnected daemon", "list_files", {}

    it "dispatches list_files to the daemon with a default path" do
      stub_dispatch("list_files", { path: "." }, result: { files: %w[README.md Gemfile] })
      allow(chat_session).to receive(:local_daemon_session).and_return(daemon_session)
      server = server_with(described_class)

      expect {
        response = call_tool(server, "list_files", {})

        expect(response.dig(:result, :isError)).to be_falsey
        payload = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
        expect(payload[:files]).to include("README.md")
      }.not_to change(ChatPendingAction, :count)
    end
  end

  describe Mcp::Tools::RunCommandTool do
    include_examples "disconnected daemon", "run_command", { command: "echo hi" }

    it "creates a pending action and does not dispatch run_command until confirmed" do
      daemon_session
      allow_any_instance_of(LocalToolCall).to receive(:wait_for_result).and_return({ exit_code: 0, output: "1 example, 0 failures" })
      server = server_with(described_class)

      expect {
        response = call_tool(server, "run_command", { command: "bundle exec rspec" })

        expect(response.dig(:result, :isError)).to be_falsey
        payload = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
        expect(payload).to include(pending_action_id: be_present, state: "pending")
      }.to change(ChatPendingAction, :count).by(1)
        .and change(LocalToolCall, :count).by(0)

      action = ChatPendingAction.last
      expect(action).to have_attributes(
        action: "local_tool_call",
        payload: include("tool_name" => "run_command", "arguments" => include("command" => "bundle exec rspec"))
      )

      expect {
        action.confirm!(user: user)
      }.to change(LocalToolCall, :count).by(1)
      expect(action.reload).to be_confirmed
    end

    it "refuses Local Mode tools on a participant-started group-chat turn" do
      participant = Factories.user
      chat_session.update_column(:conversation_kind, "group")
      chat_session.chat_participants.create!(user: participant, role: "member", joined_at: Time.current)
      message = chat_session.messages.create!(role: "user", content: { "text" => "run it" }, sender_user: participant)
      server = MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [ described_class ],
        server_context: { chat_session: chat_session, current_message: message }
      )

      expect {
        response = call_tool(server, "run_command", { command: "bundle exec rspec" })
        expect(response.dig(:result, :isError)).to be(true)
        expect(response.dig(:result, :content, 0, :text)).to include("only on turns started by the chat owner")
      }.to change(ChatPendingAction, :count).by(0)
        .and change(LocalToolCall, :count).by(0)
    end

    it "does not dispatch a rejected run_command action and asks again on the next call" do
      daemon_session
      server = server_with(described_class)
      call_tool(server, "run_command", { command: "bundle exec rspec" })
      action = ChatPendingAction.last

      expect {
        action.reject!
      }.not_to change(LocalToolCall, :count)

      expect {
        response = call_tool(server, "run_command", { command: "bundle exec rspec" })
        payload = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
        expect(payload).to include(pending_action_id: be_present, state: "pending")
      }.to change(ChatPendingAction, :count).by(1)
        .and change(LocalToolCall, :count).by(0)
    end

    it "anchors the pending action when persistent MCP provides a current-message wrapper" do
      daemon_session
      message = chat_session.messages.create!(role: "user", content: { "text" => "Working..." }, sender_user: user)
      server_context = {
        chat_session: chat_session,
        current_message: message
      }

      response = described_class.call(command: "bundle exec rspec", server_context: server_context)

      expect(response.error?).to be(false)
      action = ChatPendingAction.last
      expect(action).to have_attributes(action: "local_tool_call")
      expect(message.reload.pending_action_id).to eq(action.id)
    end

    it "reuses a confirmed exact command approval only within the same chat session" do
      daemon_session
      allow_any_instance_of(LocalToolCall).to receive(:wait_for_result).and_return({ exit_code: 0, output: "ok" })
      server = server_with(described_class)
      call_tool(server, "run_command", { command: "bundle exec rspec" })
      ChatPendingAction.last.confirm!(user: user)

      expect {
        response = call_tool(server, "run_command", { command: "bundle exec rspec" })
        expect(response.dig(:result, :isError)).to be_falsey
      }.to change(LocalToolCall, :count).by(1)
        .and change(ChatPendingAction, :count).by(0)

      other_chat = ChatSession.create!(user: user, mode: "local")
      other_chat.create_local_daemon_session!(user: user, auth_token: "other")
      other_turn = other_chat.messages.create!(role: "user", content: { "text" => "Run it" }, sender_user: user)
      other_server = MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [ described_class ],
        server_context: { chat_session: other_chat, current_message: other_turn }
      )

      expect {
        response = call_tool(other_server, "run_command", { command: "bundle exec rspec" })
        payload = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
        expect(payload).to include(pending_action_id: be_present, state: "pending")
      }.to change(ChatPendingAction, :count).by(1)
        .and change(LocalToolCall, :count).by(0)
    end

    it "covers a session repeat only when the confirmed call was plain, and records a revocable lease" do
      daemon_session
      allow_any_instance_of(LocalToolCall).to receive(:wait_for_result).and_return({ exit_code: 0, output: "ok" })
      server = server_with(described_class)
      call_tool(server, "run_command", { command: "rm -rf tmp/cache" })
      ChatPendingAction.last.confirm!(user: user)
      expect(PermissionLease.count).to eq(0)

      call_tool(server, "run_command", { command: "bin/test" })
      action = ChatPendingAction.last
      action.confirm!(user: user)
      lease = PermissionLease.last
      expect(lease).to have_attributes(chat_session_id: chat_session.id, source: action, capability: "syrus.local_mode@v1")

      lease.revoke!(actor: user)
      expect {
        response = call_tool(server, "run_command", { command: "bin/test" })
        expect(JSON.parse(response.dig(:result, :content, 0, :text))).to include("state" => "pending")
      }.to change(ChatPendingAction, :count).by(1)
    end

    it "does not ask or dispatch when a deny rule applies" do
      daemon_session
      Permissions::Management.new(user).deny!(
        { "capability" => "syrus.local_mode@v1", "operation" => "syrus.local_mode/run_command@v1",
          "role" => AgentRole::CHAT_LOCAL, "subject_selector_type" => "local_chat" },
        actor: user
      )
      server = server_with(described_class)

      expect {
        response = call_tool(server, "run_command", { command: "bin/test" })
        expect(response.dig(:result, :isError)).to be(true)
        expect(response.dig(:result, :content, 0, :text)).to include("denied")
      }.to change(ChatPendingAction, :count).by(0).and change(LocalToolCall, :count).by(0)
    end

    it "propagates daemon-side errors" do
      grant_session_authority("run_command", { command: "bad-cmd" })
      stub_dispatch("run_command", { command: "bad-cmd" }, error: "command not found")
      allow(chat_session).to receive(:local_daemon_session).and_return(daemon_session)
      server = server_with(described_class)

      response = call_tool(server, "run_command", { command: "bad-cmd" })

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("command not found")
    end

    it "treats daemon error payloads as tool errors" do
      grant_session_authority("run_command", { command: "bad-cmd" })
      stub_dispatch("run_command", { command: "bad-cmd" }, result: { error: "command not found" })
      allow(chat_session).to receive(:local_daemon_session).and_return(daemon_session)
      server = server_with(described_class)

      response = call_tool(server, "run_command", { command: "bad-cmd" })

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("command not found")
    end
  end

  describe Mcp::Tools::GitDiffTool do
    include_examples "disconnected daemon", "git_diff", {}

    it "dispatches git_diff to the daemon" do
      stub_dispatch("git_diff", {}, result: { diff: "diff --git a/foo.rb..." })
      allow(chat_session).to receive(:local_daemon_session).and_return(daemon_session)
      server = server_with(described_class)

      expect {
        response = call_tool(server, "git_diff", {})

        expect(response.dig(:result, :isError)).to be_falsey
        payload = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
        expect(payload[:diff]).to start_with("diff")
      }.not_to change(ChatPendingAction, :count)
    end
  end

  describe Mcp::Tools::GitStatusTool do
    include_examples "disconnected daemon", "git_status", {}

    it "dispatches git_status to the daemon" do
      stub_dispatch("git_status", {}, result: { status: "On branch main\nnothing to commit" })
      allow(chat_session).to receive(:local_daemon_session).and_return(daemon_session)
      server = server_with(described_class)

      expect {
        response = call_tool(server, "git_status", {})

        expect(response.dig(:result, :isError)).to be_falsey
        payload = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
        expect(payload[:status]).to include("On branch")
      }.not_to change(ChatPendingAction, :count)
    end

    it "marks completed daemon responses as operator-host execution" do
      stub_dispatch("git_status", {}, result: { status: "On branch main\nnothing to commit" })
      allow(chat_session).to receive(:local_daemon_session).and_return(daemon_session)

      turn = chat_session.messages.create!(role: "user", content: { "text" => "Status" }, sender_user: user)
      response = described_class.call(server_context: { chat_session: chat_session, current_message: turn })

      expect(response.execution_authority).to eq("operator_host")
    end
  end

  describe Mcp::Tools::OpenInLocalModeTool do
    let(:repository) { Factories.repository(user: user) }

    before do
      grant_local_tool_access(described_class)
      allow(Feature).to receive(:local_mode_enabled?).and_return(true)
    end

    it "takes over an implemented job and enters coding state" do
      job = Factories.job_record(repository: repository, state: "implemented", branch_name: "syrus/job-99")
      server = server_with(described_class)

      response = call_tool(server, "open_in_local_mode", job_id: job.id)
      result = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)

      expect(result).to include(job_id: job.id, job_state: "coding", branch_name: "syrus/job-99")
      expect(job.reload).to be_coding
      expect(job.linked_chat_id).to eq(chat_session.id)
    end

    it "unapproves an approved job before entering local mode" do
      job = Factories.job_record(repository: repository, state: "approved", branch_name: "syrus/job-88")
      allow(Job::ApprovalPropagator).to receive(:dismiss).and_return(double(message: nil))
      server = server_with(described_class)

      call_tool(server, "open_in_local_mode", job_id: job.id)

      expect(job.reload).to be_coding
    end

    it "rejects jobs not in implemented or approved state" do
      job = Factories.job_record(repository: repository, state: "running")
      server = server_with(described_class)

      response = call_tool(server, "open_in_local_mode", job_id: job.id)

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("implemented or approved")
    end

    it "rejects a job already linked to another chat" do
      other_chat = ChatSession.create!(user: user, mode: "local")
      job = Factories.job_record(repository: repository, state: "implemented")
      job.update_columns(linked_chat_id: other_chat.id, state: "coding")
      server = server_with(described_class)

      response = call_tool(server, "open_in_local_mode", job_id: job.id)

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("already linked")
    end
  end

  describe Mcp::Tools::CancelLocalModeTool do
    let(:repository) { Factories.repository(user: user) }

    before { grant_local_tool_access(described_class) }

    it "returns a taken-over job (with pr) to implemented state" do
      job = Factories.job_record(repository: repository, state: "implemented", branch_name: "syrus/job-1", pr_number: 77)
      job.update_columns(linked_chat_id: chat_session.id, state: "coding")
      server = server_with(described_class)

      response = call_tool(server, "cancel_local_mode", job_id: job.id)
      result = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)

      expect(result).to include(job_id: job.id, job_state: "implemented")
      expect(job.reload).to be_implemented
      expect(job.linked_chat_id).to be_nil
    end

    it "closes a new coding job with no pr" do
      job = Factories.job_record(repository: repository, state: "running", kind: "direct", issue_number: nil)
      job.update_columns(linked_chat_id: chat_session.id, state: "coding", pr_number: nil)
      server = server_with(described_class)

      call_tool(server, "cancel_local_mode", job_id: job.id)

      expect(job.reload).to be_closed
      expect(job.closure_reason).to eq("local_mode_cancelled")
      expect(job.linked_chat_id).to be_nil
    end

    it "rejects when the job is not in coding state" do
      job = Factories.job_record(repository: repository, state: "implemented")
      server = server_with(described_class)

      response = call_tool(server, "cancel_local_mode", job_id: job.id)

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("not in coding state")
    end

    it "rejects when the job is linked to a different chat" do
      other_chat = ChatSession.create!(user: user, mode: "local")
      job = Factories.job_record(repository: repository, state: "implemented")
      job.update_columns(linked_chat_id: other_chat.id, state: "coding")
      server = server_with(described_class)

      response = call_tool(server, "cancel_local_mode", job_id: job.id)

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("not linked to this chat session")
    end
  end

  describe Mcp::Tools::CompleteImplementStepTool do
    let(:repository) { Factories.repository(user: user) }

    before { allow(StepDispatcher).to receive(:start_workflow) }

    it "creates a pending local_mode_handoff confirmation and keeps the chat link during review" do
      job = Factories.job_record(repository: repository, state: "implemented", branch_name: "syrus/job-2", pr_number: 10)
      job.update_columns(linked_chat_id: chat_session.id, state: "coding")
      server = server_with(described_class)

      response = call_tool(server, "complete_implement_step", job_id: job.id)
      result = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)

      pending_action = ChatPendingAction.find(result[:pending_action_id])
      expect(pending_action.action).to eq("complete_implement_step")
      expect(pending_action.payload).to eq("job_id" => job.id)
      expect(job.reload).to be_coding
      expect(job.linked_chat_id).to eq(chat_session.id)
      expect(StepDispatcher).not_to have_received(:start_workflow)
    end

    it "stores branch_name on the pending action without mutating the Job immediately" do
      job = Factories.job_record(repository: repository, state: "running", kind: "direct", issue_number: nil, branch_name: "syrus/stale")
      job.update_columns(linked_chat_id: chat_session.id, state: "coding", pr_number: nil)
      server = server_with(described_class)

      response = call_tool(server, "complete_implement_step", job_id: job.id, branch_name: "syrus/my-feature")
      result = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)

      pending_action = ChatPendingAction.find(result[:pending_action_id])
      expect(pending_action.payload["branch_name"]).to eq("syrus/my-feature")
      expect(job.reload.branch_name).to eq("syrus/stale")
    end

    it "requires branch_name for new jobs without a pr" do
      job = Factories.job_record(repository: repository, state: "running", kind: "direct", issue_number: nil)
      job.update_columns(linked_chat_id: chat_session.id, state: "coding", pr_number: nil)
      server = server_with(described_class)

      response = call_tool(server, "complete_implement_step", job_id: job.id)

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("branch_name is required")
      expect(job.reload).to be_coding
    end

    it "rejects when the job is not in coding state" do
      job = Factories.job_record(repository: repository, state: "implemented")
      server = server_with(described_class)

      response = call_tool(server, "complete_implement_step", job_id: job.id)

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("not in coding state")
    end

    it "rejects when the job is linked to a different chat" do
      other_chat = ChatSession.create!(user: user, mode: "local")
      job = Factories.job_record(repository: repository, state: "implemented", pr_number: 99)
      job.update_columns(linked_chat_id: other_chat.id, state: "coding")
      server = server_with(described_class)

      response = call_tool(server, "complete_implement_step", job_id: job.id)

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("not linked to this chat session")
    end
  end

  describe Mcp::Tools::CreateCodingJobTool do
    let(:repository) { Factories.repository(user: user) }

    before do
      grant_local_tool_access(described_class)
      chat_session.chat_attachments.create!(attachable: repository)
    end

    it "advertises natural-language Local Mode job triggers" do
      expect(described_class.description_value).to include('"local job", "do a local job", "make a local job", "start a local job"')
      expect(described_class.description_value).to include('"minimal local job"')
    end

    it "creates a direct job in coding state linked to the chat" do
      server = server_with(described_class)

      response = call_tool(server, "create_coding_job", title: "Fix the widget", body: "The widget is broken.")
      result = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)

      job = Job.find(result[:job_id])
      expect(job).to be_coding
      expect(job.linked_chat_id).to eq(chat_session.id)
      expect(job.kind).to eq("direct")
      expect(job.issue_title).to eq("Fix the widget")
    end

    it "rejects creating a second coding job for the same chat" do
      existing = Factories.job_record(repository: repository, state: "running", kind: "direct", issue_number: nil)
      existing.update_columns(state: "coding", linked_chat_id: chat_session.id)
      server = server_with(described_class)

      response = call_tool(server, "create_coding_job", title: "Fix the widget", body: "The widget is broken.")

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("active coding Job")
    end

    it "uses an explicit repository_id when provided" do
      other_repo = Factories.repository(user: user)
      server = server_with(described_class)

      response = call_tool(server, "create_coding_job", title: "Fix it", body: "Break it.", repository_id: other_repo.id)
      result = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)

      job = Job.find(result[:job_id])
      expect(job.repository_id).to eq(other_repo.id)
    end

    it "returns an error when no repository is found" do
      chat_session.chat_attachments.destroy_all
      server = server_with(described_class)

      response = call_tool(server, "create_coding_job", title: "Fix it", body: "Break it.")

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("Repository not found")
    end
  end
end
