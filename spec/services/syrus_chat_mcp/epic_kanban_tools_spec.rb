require "rails_helper"

RSpec.describe "Mcp::Tools epic kanban tools", :full_chat_access do
  let!(:_bootstrap_admin) { Factories.user(admin: true) }
  let!(:_enabled_chat_providers) do
    %w[claude_agent codex_agent agy_agent].each do |plugin_name|
      PluginRecord.find_or_create_by!(name: plugin_name).update!(enabled: true)
    end
  end

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, chat_provider: "claude") }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [
        Mcp::Tools::ListEpicsTool,
        Mcp::Tools::ReadEpicTool,
        Mcp::Tools::StartEpicTool,
        Mcp::Tools::MoveEpicToBacklogTool,
        Mcp::Tools::ArchiveEpicTool,
        Mcp::Tools::UpdateEpicTool
      ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(name, arguments = {})
    raw = server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: name, arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def payload(response)
    JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
  end

  def error_text(response)
    response.dig(:result, :content, 0, :text)
  end

  it "excludes inaccessible fork Jobs from both Epic summaries and details while preserving admin access" do
    owner = Factories.user
    upstream = Factories.repository(user: owner)
    upstream.repository_memberships.create!(user: user, role: "read")
    fork = Factories.repository(user: owner, upstream_repository: upstream)
    epic = Factories.epic(repository: upstream, state: "in_progress")
    visible = Factories.job_record(repository: upstream, epic: epic, state: "queued")
    hidden = Factories.job_record(repository: fork, epic: epic, state: "landing", commits_behind_base: 7)
    visible.dependencies.create!(depends_on_job: hidden, source: "manual")

    summary = payload(call_tool("list_epics")).fetch(:epics).sole
    detail = payload(call_tool("read_epic", id: epic.id))
    expect(summary).to include(child_job_count: 1, open_job_count: 1, work_status: include(effective_state: "in_progress"))
    expect(detail.fetch(:child_jobs).pluck(:id)).to eq([ visible.id ])
    expect(detail.fetch(:child_jobs).sole.fetch(:depends_on_jobs)).to be_empty
    expect(detail.fetch(:epic)).to include(work_status: summary.fetch(:work_status), furthest_behind_job: nil)

    user.update!(global_role: "admin")
    expect(payload(call_tool("list_epics")).fetch(:epics).sole).to include(child_job_count: 2, work_status: include(effective_state: "landing"))
    expect(payload(call_tool("read_epic", id: epic.id)).fetch(:child_jobs).pluck(:id)).to contain_exactly(visible.id, hidden.id)
  end

  describe "list_epics" do
    it "allows an admin to list Epics owned by any user" do
      admin = Factories.user(admin: true)
      other_user = Factories.user
      other_epic = Factories.epic(user: other_user, repository: Factories.repository(user: other_user), title: "Other")
      admin_session = ChatSession.create!(user: admin, chat_provider: "claude")
      admin_server = MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [ Mcp::Tools::ListEpicsTool ],
        server_context: { chat_session: admin_session }
      )

      raw = admin_server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "list_epics", arguments: {} } }.to_json)
      result = payload(JSON.parse(raw, symbolize_names: true))

      expect(result[:epics].pluck(:id)).to include(other_epic.id)
    end

    it "lists non-archived Epics across the user's repositories by default with child Job counts" do
      backlog = Factories.epic(user: user, repository: repository, title: "Backlog", description: "a" * 250)
      ready = Factories.epic(user: user, repository: repository, title: "Ready", state: "ready")
      archived = Factories.epic(user: user, repository: repository, title: "Archived")
      archived.archive!
      other_repository = Factories.repository(user: user)
      other = Factories.epic(user: user, repository: other_repository, title: "Other")
      Factories.epic(title: "Outsider")
      Factories.job_record(user: user, repository: repository, epic: ready, state: "queued")
      Factories.job_record(user: user, repository: repository, epic: ready, state: "closed")

      result = payload(call_tool("list_epics", limit: 10))

      expect(result[:epics].pluck(:id)).to eq([ other.id, ready.id, backlog.id ])
      expect(result[:epics].find { |epic| epic[:id] == ready.id }).to include(
        repository_slug: repository.slug,
        title: "Ready",
        state: "ready",
        child_job_count: 2,
        open_job_count: 1
      )
      expect(result[:epics].find { |epic| epic[:id] == other.id }).to include(repository_slug: other_repository.slug)
      expect(result[:epics].find { |epic| epic[:id] == backlog.id }[:description].length).to eq(200)
      expect(result[:epics].pluck(:id)).not_to include(archived.id)
    end

    it "uses only visible children for landing and progress" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      Factories.job_record(repository: repository, epic: epic, state: "queued")
      Factories.job_record(repository: repository, epic: epic, issue_number: 43, state: "landing", origin: "private_tasks", origin_id: "7")

      with_job_visibility_restriction(origin: "private_tasks", visible_origin_ids: []) do
        row = payload(call_tool("list_epics")).fetch(:epics).sole
        expect(row).to include(child_job_count: 1, open_job_count: 1, work_status: include(effective_state: "in_progress"))
      end

      expect(payload(call_tool("list_epics")).fetch(:epics).sole.dig(:work_status, :effective_state)).to eq("landing")
    end

    it "filters by state" do
      ready = Factories.epic(user: user, repository: repository, title: "Ready", state: "ready")
      Factories.epic(user: user, repository: repository, title: "Backlog")

      result = payload(call_tool("list_epics", state: "ready"))

      expect(result[:epics].pluck(:id)).to eq([ ready.id ])
    end

    it "rejects unknown states" do
      response = call_tool("list_epics", state: "waiting")

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("state must be one of backlog, ready, in_progress, done, archived")
    end

    it "works without a repository pinned to the chat session" do
      chat_session.update!(repository: nil)
      epic = Factories.epic(user: user, repository: repository, title: "Backlog")

      result = payload(call_tool("list_epics"))

      expect(result[:epics].pluck(:id)).to eq([ epic.id ])
    end
  end

  describe "start_epic" do
    it "starts a ready Epic and claims it for the chat user" do
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")

      result = payload(call_tool("start_epic", epic_id: epic.id))

      expect(result).to include(epic_id: epic.id, previous_state: "ready", new_state: "in_progress")
      expect(epic.reload).to be_in_progress
      expect(epic.claimed_by?(user)).to be true
    end

    it "ignores Current.user and attributes the action to the chat user" do
      current_user = Factories.user(role: "product_owner")
      Current.api_user = current_user
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")

      result = payload(call_tool("start_epic", epic_id: epic.id))

      expect(result).to include(epic_id: epic.id, previous_state: "ready", new_state: "in_progress")
      expect(epic.reload).to be_in_progress
      expect(epic.claimed_by?(user)).to be true
      expect(epic.claimed_by?(current_user)).to be false
    ensure
      Current.reset
    end

    it "rejects Epics outside the chat repository" do
      epic = Factories.epic(user: user, repository: Factories.repository(user: user), state: "ready")

      response = call_tool("start_epic", epic_id: epic.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("epic not found in this repository")
    end

    it "allows an admin to start another user's Epic regardless of chat repository" do
      admin = Factories.user(admin: true)
      other_user = Factories.user
      other_epic = Factories.epic(user: other_user, repository: Factories.repository(user: other_user), state: "ready")
      Factories.job_record(user: other_user, repository: other_epic.repository, epic: other_epic, state: "blocked_by_epic")
      admin_session = ChatSession.create!(user: admin, chat_provider: "claude")
      admin_server = MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [ Mcp::Tools::StartEpicTool ],
        server_context: { chat_session: admin_session }
      )

      raw = admin_server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "start_epic", arguments: { epic_id: other_epic.id } } }.to_json)
      response = JSON.parse(raw, symbolize_names: true)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(other_epic.reload).to be_in_progress
    end

    it "starts backlog Epics with confirmed children" do
      epic = Factories.epic(user: user, repository: repository)
      Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")
      epic.move_to_backlog!

      result = payload(call_tool("start_epic", epic_id: epic.id))

      expect(result).to include(previous_state: "backlog", new_state: "in_progress")
      expect(epic.reload).to be_in_progress
    end

    it "rejects product owners" do
      user.update!(role: "product_owner")
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")

      response = call_tool("start_epic", epic_id: epic.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("Product owners cannot advance Epics beyond backlog.")
      expect(epic.reload).to be_ready
    end

    it "records start intent while Epic dependencies keep children blocked and is retry-safe" do
      blocker = Factories.epic(user: user, repository: repository, title: "Upstream", state: "in_progress")
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      child = Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")
      epic.dependencies.create!(depends_on_epic: blocker)

      first = payload(call_tool("start_epic", epic_id: epic.id))
      second = payload(call_tool("start_epic", epic_id: epic.id))

      expect(first).to include(previous_state: "ready", new_state: "in_progress")
      expect(second).to include(previous_state: "in_progress", new_state: "in_progress")
      expect(child.reload).to be_blocked_by_epic
    end
  end

  describe "move_epic_to_backlog" do
    it "moves a ready Epic to backlog" do
      epic = Factories.epic(user: user, repository: repository, state: "ready")

      result = payload(call_tool("move_epic_to_backlog", epic_id: epic.id))

      expect(result).to include(epic_id: epic.id, previous_state: "ready", new_state: "backlog")
      expect(epic.reload).to be_backlog
    end

    it "rejects Epics outside the chat repository" do
      epic = Factories.epic(user: user, repository: Factories.repository(user: user), state: "ready")

      response = call_tool("move_epic_to_backlog", epic_id: epic.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("epic not found in this repository")
    end

    it "allows an admin to move another user's Epic back to backlog regardless of chat repository" do
      admin = Factories.user(admin: true)
      other_user = Factories.user
      other_epic = Factories.epic(user: other_user, repository: Factories.repository(user: other_user), state: "ready")
      admin_session = ChatSession.create!(user: admin, chat_provider: "claude")
      admin_server = MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [ Mcp::Tools::MoveEpicToBacklogTool ],
        server_context: { chat_session: admin_session }
      )

      raw = admin_server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "move_epic_to_backlog", arguments: { epic_id: other_epic.id } } }.to_json)
      response = JSON.parse(raw, symbolize_names: true)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(other_epic.reload).to be_backlog
    end

    it "rejects Epics that are not ready" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")

      response = call_tool("move_epic_to_backlog", epic_id: epic.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("epic must be ready to move to backlog; current state is in_progress")
      expect(epic.reload).to be_in_progress
    end
  end

  describe "archive_epic" do
    it "creates a pending archive confirmation without cascading to child Jobs immediately" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      child_job = Factories.job_record(user: user, repository: repository, epic: epic, state: "running", issue_number: 101)

      result = payload(call_tool("archive_epic", epic_id: epic.id))
      pending_action = chat_session.pending_actions.find(result[:pending_action_id])

      expect(result).to include(state: "pending", message: "Archive #{epic.slug}? Open child Jobs will be cancelled and closed when confirmed.")
      expect(pending_action).to have_attributes(action: "archive_epic", requested_by: "agent")
      expect(pending_action.payload).to eq("epic_id" => epic.id)
      expect(epic.reload).to be_in_progress
      expect(child_job.reload).to be_running

      pending_action.confirm!(user: user)

      expect(epic.reload).to be_archived
      expect(child_job.reload).to be_closed
      expect(child_job.closure_reason).to eq("epic_archived")
    end

    it "rejects Epics outside the chat repository" do
      epic = Factories.epic(user: user, repository: Factories.repository(user: user), state: "ready")

      response = call_tool("archive_epic", epic_id: epic.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("epic not found in this repository")
    end

    it "allows an admin to request archiving another user's Epic regardless of chat repository" do
      admin = Factories.user(admin: true)
      other_user = Factories.user
      other_epic = Factories.epic(user: other_user, repository: Factories.repository(user: other_user), state: "in_progress")
      admin_session = ChatSession.create!(user: admin, chat_provider: "claude")
      admin_server = MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [ Mcp::Tools::ArchiveEpicTool ],
        server_context: { chat_session: admin_session }
      )

      raw = admin_server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "archive_epic", arguments: { epic_id: other_epic.id } } }.to_json)
      response = JSON.parse(raw, symbolize_names: true)

      expect(response.dig(:result, :isError)).to be_falsey
      pending_action = admin_session.pending_actions.find(payload(response)[:pending_action_id])
      expect(pending_action).to have_attributes(action: "archive_epic", requested_by: "agent")
      expect(other_epic.reload).to be_in_progress
    end

    it "rejects Epics that are already archived" do
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      epic.archive!

      response = call_tool("archive_epic", epic_id: epic.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("epic is already archived")
      expect(epic.reload).to be_archived
    end
  end

  describe "update_epic" do
    it "updates provided Epic fields" do
      epic = Factories.epic(user: user, repository: repository, title: "Old", description: "Old description")

      result = payload(call_tool("update_epic", epic_id: epic.id, title: "New", description: "New description"))

      expect(result).to include(epic_id: epic.id, title: "New", description: "New description", state: "backlog")
      expect(epic.reload).to have_attributes(title: "New", description: "New description")
    end

    it "updates Epics outside the chat repository when they belong to the chat user" do
      epic = Factories.epic(user: user, repository: Factories.repository(user: user), title: "Old")

      response = call_tool("update_epic", epic_id: epic.id, title: "New")

      expect(response.dig(:result, :isError)).to be_falsey
      expect(epic.reload.title).to eq("New")
    end

    it "rejects Epics owned by another user" do
      other_user = Factories.user
      other_epic = Factories.epic(user: other_user, repository: Factories.repository(user: other_user))

      response = call_tool("update_epic", epic_id: other_epic.id, title: "New")

      expect(response.dig(:result, :isError)).to be true
      expect(payload(response)).to eq(error: "not_authorized")
    end

    it "allows an admin to update another user's Epic" do
      admin = Factories.user(admin: true)
      grant_full_chat_access(admin)
      other_user = Factories.user
      other_epic = Factories.epic(user: other_user, repository: Factories.repository(user: other_user), title: "Old")
      admin_session = ChatSession.create!(user: admin, chat_provider: "claude")
      admin_server = MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [ Mcp::Tools::UpdateEpicTool ],
        server_context: { chat_session: admin_session }
      )

      raw = admin_server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "update_epic", arguments: { epic_id: other_epic.id, title: "Admin update" } } }.to_json)
      response = JSON.parse(raw, symbolize_names: true)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(other_epic.reload.title).to eq("Admin update")
    end

    it "rejects updates without a title or description" do
      epic = Factories.epic(user: user, repository: repository)

      response = call_tool("update_epic", epic_id: epic.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("title or description is required")
      expect(epic.reload.title).not_to be_empty
    end

    it "rejects archived Epics" do
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      epic.archive!

      response = call_tool("update_epic", epic_id: epic.id, title: "New")

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("archived epics cannot be updated")
    end
  end
end
