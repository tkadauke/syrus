require "rails_helper"

RSpec.describe Mcp::Tools::CancelCodingCheckoutTool, full_chat_access: :all do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, default_branch: "main") }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding", coding_checkout_branch: "syrus/job-42") }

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
      params: { name: "cancel_coding_checkout", arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def payload(response)
    JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
  end

  before { enable_coding_mode! }

  it "cancels the active checkout and returns structured before and after status" do
    job = Factories.job_record(
      user: user,
      repository: repository,
      state: "coding",
      branch_name: "syrus/job-42",
      linked_chat_id: chat_session.id
    )
    before_status = {
      configured_branch: "syrus/job-42",
      linked_coding_job: include(id: job.id, slug: job.slug, state: "coding"),
      valid_next_handoff_lanes: [ "complete_implement_step" ]
    }
    after_status = {
      configured_branch: nil,
      linked_coding_job: nil,
      valid_next_handoff_lanes: [ "submit_coding_changes" ]
    }

    response = call_tool
    body = payload(response)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(body).to include(canceled: true, repository_id: repository.id, repository_slug: repository.slug)
    expect(body[:released_job]).to include(id: job.id, slug: job.slug, state: "implemented", branch_name: "syrus/job-42")
    expect(body[:before]).to include(before_status)
    expect(body[:after]).to include(after_status)
    expect(body[:message]).to include("No code changes were preserved or applied")
    expect(job.reload).to have_attributes(state: "implemented", linked_chat_id: nil)
    expect(chat_session.reload.coding_checkout_branch).to be_nil
  end

  it "accepts an explicit repository_id matching the active checkout repository" do
    response = call_tool(repository_id: repository.id)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(payload(response)).to include(canceled: true, repository_id: repository.id)
    expect(chat_session.reload.coding_checkout_branch).to be_nil
  end

  it "rejects an explicit repository_id that does not match the linked coding Job repository" do
    other_repo = Factories.repository(user: user)
    job = Factories.job_record(
      user: user,
      repository: repository,
      state: "coding",
      branch_name: "syrus/job-42",
      linked_chat_id: chat_session.id
    )
    allow(ChatWorkspace).to receive(:coding_reset_status)

    response = call_tool(repository_id: other_repo.id)

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("does not match the active Coding Mode checkout repository")
    expect(response.dig(:result, :content, 0, :text)).to include(repository.slug)
    expect(ChatWorkspace).not_to have_received(:coding_reset_status)
    expect(chat_session.reload.coding_checkout_branch).to eq("syrus/job-42")
    expect(job.reload).to be_coding
    expect(job.linked_chat_id).to eq(chat_session.id)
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

  it "returns service errors without pretending to preserve local work" do
    chat_session.update!(coding_checkout_branch: nil)

    response = call_tool

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("No active coding checkout")
  end
end
