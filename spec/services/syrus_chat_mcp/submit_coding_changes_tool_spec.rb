require "rails_helper"

RSpec.describe Mcp::Tools::SubmitCodingChangesTool do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def enable_coding_mode!
    feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
      record.category = "Labs"
      record.name = "Coding Mode"
    end
    feature.update!(enabled: true)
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
      params: { name: "submit_coding_changes", arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def payload(response)
    JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
  end

  before do
    enable_coding_mode!
    allow(CodingHandoffCapture).to receive(:capture!) do |chat_session:, repository:, user:, source_branch:, handoff_branch:|
      {
        "source_branch" => source_branch,
        "handoff_branch" => handoff_branch,
        "head_sha" => "abc123",
        "base_sha" => "def456",
        "default_branch" => repository.default_branch,
        "changed_files" => [ "app/frontend/App.tsx" ],
        "captured_at" => Time.current.iso8601,
        "chat_session_id" => chat_session.id
      }
    end
  end

  it "documents deferred checkout validation and both confirmation policies" do
    description = described_class.description_value
    branch_description = described_class.input_schema_value.to_h.fetch(:properties).fetch(:branch).fetch(:description)

    expect(description).to include(
      "Request time does not prove",
      "active checkout",
      "worker requires that checkout",
      "waits for operator confirmation",
      "auto-enqueues confirmation immediately",
      "returns state `confirming`"
    )
    expect(branch_description).to include("Expected local checkout branch", "validated during worker-side capture")
  end

  it "creates a pending action for the chat session's repository" do
    response = call_tool(branch: "feature/my-work", title: "Add user profile page", description: "Adds a user profile page with avatar and bio fields.")
    body = payload(response)
    pending_action = chat_session.pending_actions.find(body[:pending_action_id])

    expect(response.dig(:result, :isError)).to be_falsey
    expect(body).to include(state: "pending")
    expect(body[:message]).to include("pending operator confirmation")
    expect(body[:message]).to include("feature/my-work")
    expect(pending_action).to have_attributes(
      action: "submit_coding_changes",
      state: "pending",
      requested_by: "agent"
    )
    expect(pending_action.payload).to eq(
      "repository_id" => repository.id,
      "branch" => "feature/my-work",
      "title" => "Add user profile page",
      "description" => "Adds a user profile page with avatar and bio fields.",
      "stack" => { "lineage" => "fresh_main" }
    )
  end

  it "records the current coding handoff stack context in the pending action" do
    chat_session.set_artifact!(
      "coding_handoff_stack",
      {
        "repository_id" => repository.id,
        "lineage" => "continuous",
        "last_handoff_job_id" => 123,
        "last_base_sha" => "base123",
        "last_head_sha" => "head123",
        "last_handoff_branch" => "syrus/chat-1-handoff-1",
        "last_source_branch" => "main"
      }
    )

    response = call_tool(branch: "main", title: "Follow-up", description: "Adds a follow-up commit.")
    body = payload(response)
    pending_action = chat_session.pending_actions.find(body[:pending_action_id])

    expect(response.dig(:result, :isError)).to be_falsey
    expect(pending_action.payload["stack"]).to eq(
      "lineage" => "continuous",
      "last_handoff_job_id" => 123,
      "last_base_sha" => "base123",
      "last_head_sha" => "head123",
      "last_handoff_branch" => "syrus/chat-1-handoff-1",
      "last_source_branch" => "main"
    )
  end

  it "stores title in the payload" do
    response = call_tool(branch: "feature/my-work", title: "Add user profile page", description: "Adds a user profile page.")
    body = payload(response)
    pending_action = chat_session.pending_actions.find(body[:pending_action_id])

    expect(response.dig(:result, :isError)).to be_falsey
    expect(pending_action.payload).to include("title" => "Add user profile page")
  end

  it "defaults branch to the active coding checkout branch" do
    allow(ChatWorkspace).to receive(:coding_checkout_snapshot)
      .with(chat_session, repository)
      .and_return(current_branch: "main")

    response = call_tool(title: "Implement feature", description: "Implements the feature.")
    body = payload(response)
    pending_action = chat_session.pending_actions.find(body[:pending_action_id])

    expect(response.dig(:result, :isError)).to be_falsey
    expect(pending_action.payload["branch"]).to eq("main")
  end

  it "accepts an explicit repository_id" do
    other_repo = Factories.repository(user: user)

    response = call_tool(
      repository_id: other_repo.id,
      branch: "feature/my-work",
      title: "Implement feature",
      description: "Implements the feature."
    )
    body = payload(response)
    pending_action = chat_session.pending_actions.find(body[:pending_action_id])

    expect(response.dig(:result, :isError)).to be_falsey
    expect(pending_action.payload["repository_id"]).to eq(other_repo.id)
  end

  it "returns an error when coding mode is disabled" do
    Feature.find_by(slug: "coding_mode")&.update!(enabled: false)

    response = call_tool(branch: "feature/my-work", title: "Implement feature", description: "Implements the feature.")

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("not enabled")
  end

  it "returns an error for an unknown repository_id" do
    response = call_tool(
      repository_id: 999_999_999,
      branch: "feature/my-work",
      title: "Implement feature",
      description: "Implements the feature."
    )

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("not found")
  end

  it "returns an error when branch is blank" do
    response = call_tool(branch: "   ", title: "Implement feature", description: "Implements the feature.")

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("branch")
  end

  it "returns an error when title is blank" do
    response = call_tool(branch: "feature/my-work", title: "   ", description: "Implements the feature.")

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("title")
  end

  it "returns an error when description is blank" do
    response = call_tool(branch: "feature/my-work", title: "Implement feature", description: "   ")

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("description")
  end

  it "returns an error when the chat session has no repository and none is provided" do
    no_repo_chat = ChatSession.create!(user: user)

    server_no_repo = MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: no_repo_chat }
    )
    raw = server_no_repo.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "submit_coding_changes", arguments: { branch: "main", title: "stuff", description: "stuff" } }
    }.to_json)
    response = JSON.parse(raw, symbolize_names: true)

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("not found")
  end

  it "rejects submit while the chat is attached to a taken-over coding Job" do
    job = Factories.job_record(user: user, repository: repository, state: "implemented",
                               branch_name: "syrus/job-1", pr_number: 10)
    job.update_columns(state: "coding", linked_chat_id: chat_session.id)

    response = call_tool(branch: "feature/my-work", title: "Implement feature", description: "Implements the feature.")

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("complete_implement_step")
  end

  it "rejects a branch that already belongs to an existing Job" do
    job = Factories.job_record(
      user: user,
      repository: repository,
      state: "implemented",
      branch_name: "syrus/direct-123"
    )

    response = call_tool(branch: job.branch_name, title: "Implement feature", description: "Implements the feature.")

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include(job.slug)
    expect(response.dig(:result, :content, 0, :text)).to include("would create a new CodingHandoff Job")
    expect(response.dig(:result, :content, 0, :text)).to include("open_in_coding_mode")
  end

  it "enqueues CodingHandoffConfirmJob and leaves result nil on confirmation" do
    response = call_tool(branch: "feature/my-work", title: "Implement feature", description: "Implements the feature.")
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

    expect { pending_action.confirm!(user: user) }.to have_enqueued_job(CodingHandoffConfirmJob).with(pending_action.id)
    expect(pending_action.reload).to be_confirmed
    expect(pending_action.result).to be_nil
  end

  it "auto-enqueues confirmation for active coding goals that auto-submit jobs" do
    ChatGoal.create!(
      chat_session: chat_session,
      user: user,
      repository: repository,
      prompt: "Implement it",
      mode_snapshot: { "mode" => "coding", "repository_id" => repository.id },
      auto_submit_jobs: true
    )

    response = nil
    expect {
      response = call_tool(branch: "feature/my-work", title: "Implement feature", description: "Implements the feature.")
    }.to have_enqueued_job(ChatPendingActionConfirmationJob)

    body = payload(response)
    pending_action = chat_session.pending_actions.find(body[:pending_action_id])
    expect(body).to include(state: "confirming")
    expect(body[:message]).to include("auto-confirmed")
    expect(pending_action).to be_confirming
    expect(pending_action.execution_status).to eq("queued")
  end

  it "auto-enqueues confirmation for active local goals that auto-submit jobs" do
    ChatGoal.create!(
      chat_session: chat_session,
      user: user,
      repository: repository,
      prompt: "Implement it locally",
      mode_snapshot: { "mode" => "local", "repository_id" => repository.id },
      auto_submit_jobs: true
    )

    response = nil
    expect {
      response = call_tool(branch: "feature/my-work", title: "Implement feature", description: "Implements the feature.")
    }.to have_enqueued_job(ChatPendingActionConfirmationJob)

    body = payload(response)
    expect(body).to include(state: "confirming")
  end

  it "keeps manual pending-action confirmation for non-goal chats" do
    response = nil
    expect {
      response = call_tool(branch: "feature/my-work", title: "Implement feature", description: "Implements the feature.")
    }.not_to have_enqueued_job(ChatPendingActionConfirmationJob)

    body = payload(response)
    expect(body).to include(state: "pending")
    expect(body[:message]).to include("pending operator confirmation")
  end

  it "keeps manual pending-action confirmation for coding goals without auto-submit" do
    ChatGoal.create!(
      chat_session: chat_session,
      user: user,
      repository: repository,
      prompt: "Implement it",
      mode_snapshot: { "mode" => "coding", "repository_id" => repository.id },
      auto_submit_jobs: false
    )

    response = nil
    expect {
      response = call_tool(branch: "feature/my-work", title: "Implement feature", description: "Implements the feature.")
    }.not_to have_enqueued_job(ChatPendingActionConfirmationJob)

    body = payload(response)
    expect(body).to include(state: "pending")
    expect(body[:message]).to include("pending operator confirmation")
  end
end
