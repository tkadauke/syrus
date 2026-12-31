require "rails_helper"

RSpec.describe Mcp::Tools::ResetWorkspaceTool, full_chat_access: :all do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, default_branch: "main") }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }

  def enable_coding_mode!(enabled: true)
    feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
      record.category = "Labs"
      record.name = "Coding Mode"
    end
    feature.update!(enabled: enabled)
  end

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(**arguments)
    raw = server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "reset_workspace", arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def payload(response)
    JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
  end

  before { enable_coding_mode! }

  def checkout(repo, ahead: 0, dirty: false)
    user.update!(github_token: "ghp_test")
    chat_session.update!(workspace_path: @workspace)
    remote = File.join(@workspace, "remote")
    path = ChatWorkspace.repo_path_for(chat_session, repo)
    git = GitRunner.new
    git.run("init", "-b", repo.default_branch, remote, chdir: @workspace)
    commit = [ "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "--allow-empty", "-m", "fixture" ]
    git.run(*commit, chdir: remote)
    path.dirname.mkpath
    git.run("clone", remote, path.to_s, chdir: @workspace)
    ahead.times { git.run(*commit, chdir: path.to_s) }
    path.join("scratch.txt").write("unsaved") if dirty
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).and_return(remote)
    allow(ChatWorkspaceRelay).to receive(:ensure_running!).and_return(nil)
    path
  end

  around do |example|
    Dir.mktmpdir do |dir|
      @workspace = dir
      example.run
    end
  end

  it "returns status only by default when no destructive reset is required" do
    checkout(repository)

    response = call_tool
    body = payload(response)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(body).to include(reset: false)
    expect(body[:status]).to include(current_branch: "main", committed_ahead_count: 0)
    expect(body[:status]).to include(linked_coding_job: nil, valid_next_handoff_lanes: [ "submit_coding_changes" ])
    expect(chat_session.reload.coding_checkout_branch).to be_nil
  end

  it "refuses to discard dirty or committed-ahead work without explicit confirmation" do
    path = checkout(repository, ahead: 2, dirty: true)

    response = call_tool
    body = payload(response)

    expect(response.dig(:result, :isError)).to be(true)
    expect(body).to include(error: "confirmation_required")
    expect(body[:message]).to include("confirm_discard")
    expect(body[:status]).to include(dirty: true, committed_ahead_count: 2)
    expect(path.join("scratch.txt").read).to eq("unsaved")
  end

  it "resets the workspace when confirm_discard is true" do
    path = checkout(repository, ahead: 1, dirty: true)
    response = call_tool(confirm_discard: true)
    body = payload(response)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(body).to include(reset: true, path: path.to_s)
    expect(body[:before]).to include(dirty: true, committed_ahead_count: 1, destructive_reset_required: true)
    expect(body[:after]).to include(dirty: false, committed_ahead_count: 0, destructive_reset_required: false)
    expect(body[:message]).to include("preparation was queued")
    expect(path.join("scratch.txt")).not_to exist
    expect(chat_session.reload.coding_checkout_prepare_status).to eq("queued")
  end

  it "accepts an explicit accessible repository_id" do
    other_repo = Factories.repository(user: user, default_branch: "trunk")
    checkout(other_repo)

    response = call_tool(repository_id: other_repo.id)
    body = payload(response)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(body[:status]).to include(current_branch: "trunk")
  end

  it "returns an error when coding mode is disabled" do
    enable_coding_mode!(enabled: false)

    response = call_tool

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("not enabled")
  end

  it "returns an error when the repository is inaccessible" do
    response = call_tool(repository_id: 999_999_999)

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("not found")
  end
end
