require "rails_helper"

RSpec.describe Mcp::Tools::SearchJobsTool do
  let_it_be(:_bootstrap_admin) { Factories.user(admin: true) }

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, chat_provider: "claude") }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(arguments)
    raw = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "search_jobs", arguments: arguments } }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def response_payload(response)
    JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)
  end

  it "searches jobs across the user's repositories case-insensitively and orders by update time" do
    older = Factories.job_record(repository: repository, issue_title: "Repair the Aqueduct", issue_number: 10, updated_at: 2.days.ago)
    newer = Factories.job_record(repository: repository, issue_title: "AQUEDUCT inspection", issue_number: 11, updated_at: 1.hour.ago)
    other_repository = Factories.repository(user: user)
    elsewhere = Factories.job_record(repository: other_repository, issue_title: "Aqueduct elsewhere", issue_number: 12, updated_at: 30.minutes.ago)
    Factories.job_record(repository: Factories.repository, issue_title: "Aqueduct outsider", issue_number: 13)
    older.update_columns(updated_at: 2.days.ago)
    newer.update_columns(updated_at: 1.hour.ago)
    elsewhere.update_columns(updated_at: 30.minutes.ago)

    response = call_tool(query: "aque")
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload.fetch(:total)).to eq(3)
    expect(payload.fetch(:results).map { |job| job[:id] }).to eq([ elsewhere.id, newer.id, older.id ])
    expect(payload.fetch(:results).find { |job| job[:id] == newer.id }).to include(
      repository_slug: repository.slug,
      kind: newer.kind,
      issue_title: "AQUEDUCT inspection",
      state: newer.state,
      pr_number: nil,
      priority: newer.priority
    )
  end

  it "searches stored issue body text when present and filters by state" do
    matching = Factories.job_record(repository: repository, issue_title: "Unrelated title", issue_number: 20, issue_body: "Hidden forum marble")
    closed = Factories.job_record(repository: repository, issue_title: "Forum marble", issue_number: 21)
    closed.close_with_reason!("no_changes")

    response = call_tool(query: "marble", state: "queued")
    results = response_payload(response).fetch(:results)

    expect(results.map { |job| job[:id] }).to eq([ matching.id ])
  end

  it "matches list status for blocked agents without returning diagnostic text" do
    job = Factories.job_record(user: user, repository: repository, issue_title: "Blocked aqueduct", state: "running")
    Workflow.create!(
      job: job, user: job.user, trigger_kind: "initial", state: "blocked",
      artifacts: { "cannot_proceed" => { "reason" => "private diagnostic" } }
    )
    job.set_needs_attention!(reason: "agent_cannot_proceed")

    listed = Mcp::Tools::ListJobsTool.job_list_payload(job.reload)
    row = response_payload(call_tool(query: "aqueduct")).fetch(:results).sole

    expect(listed).to include(state: "blocked", needs_attention: true, cannot_proceed_reason: "private diagnostic")
    expect(row).to include(listed.slice(:state, :needs_attention))
    expect(row).not_to have_key(:cannot_proceed_reason)
    expect(row.to_json).not_to match(/private diagnostic|running/)
  end

  it "returns classified closure outcomes without exposing closure details" do
    job = Factories.job_record(repository: repository, issue_title: "Completed aqueduct")
    job.close_with_reason!("pr_merged")

    row = response_payload(call_tool(query: "aqueduct")).fetch(:results).sole
    expect(row.fetch(:work_status)).to eq(state: "closed", effective_state: "merged", outcome: "merged")
    expect(row).not_to have_key(:closure_reason)
  end

  it "caps limit at 100" do
    105.times { |i| Factories.job_record(repository: repository, issue_title: "Need road #{i}", issue_number: 100 + i) }

    response = call_tool(query: "road", limit: 1_000)

    expect(response_payload(response).fetch(:total)).to eq(105)
    expect(response_payload(response).fetch(:results).size).to eq(100)
  end

  it "returns a tool error for short queries" do
    response = call_tool(query: "a")

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("query must be at least 2 characters")
  end

  it "works without a repository pinned to the chat session" do
    chat_session.update!(repository: nil)
    job = Factories.job_record(repository: repository, issue_title: "Aqueduct inspection", issue_number: 200)

    response = call_tool(query: "aque")
    results = response_payload(response).fetch(:results)

    expect(response[:result][:isError]).to be_falsey
    expect(results.map { |result| result[:id] }).to eq([ job.id ])
  end

  it "omits matching Jobs hidden by an origin visibility restriction from results and totals" do
    visible = Factories.job_record(repository: repository, issue_title: "Aqueduct visible", issue_number: 301)
    Factories.job_record(
      repository: repository,
      issue_title: "Aqueduct hidden",
      issue_number: 302,
      origin: "private_tasks",
      origin_id: "7"
    )

    with_job_visibility_restriction(origin: "private_tasks", visible_origin_ids: []) do
      payload = response_payload(call_tool(query: "aqueduct"))

      expect(payload.fetch(:total)).to eq(1)
      expect(payload.fetch(:results).map { |job| job[:id] }).to eq([ visible.id ])
    end
  end
end
