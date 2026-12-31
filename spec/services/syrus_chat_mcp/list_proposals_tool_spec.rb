require "rails_helper"

RSpec.describe Mcp::Tools::ListProposalsTool do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: chat_session }
    )
  end

  def jsonrpc(method, id: 1, params: {})
    raw = server.handle_json({ jsonrpc: "2.0", id: id, method: method, params: params }.to_json)
    raw && JSON.parse(raw, symbolize_names: true)
  end

  def response_payload(response)
    JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)
  end

  def default_planned_execution
    {
      project_label: nil,
      target_label: nil,
      capabilities: { os: [ "linux" ] },
      source: "defaulted"
    }
  end

  it "lists every proposal with content, state, labels, and dependencies through JSON-RPC" do
    root = ChatProposal.create!(
      chat_session: chat_session,
      slug: "root",
      title: "Root",
      body: "Root body.",
      labels: %(["syrus"])
    )
    leaf = ChatProposal.create!(
      chat_session: chat_session,
      slug: "leaf",
      title: "Leaf",
      body: "Leaf body.",
      kind: "github_issue",
      state: "withdrawn"
    )
    ChatProposalDependency.create!(proposal: leaf, depends_on: root)

    response = jsonrpc("tools/call", params: { name: "list_proposals", arguments: {} })

    expect(response[:result][:isError]).to be_falsey
    expect(response_payload(response)[:proposals]).to eq([
      {
        slug: "root",
        title: "Root",
        body: "Root body.",
        kind: "syrus_issue",
        state: "proposed",
        labels: %w[syrus],
        dependencies: [],
        dependency_requirements: [],
        depends_on_epic_ids: [],
        depends_on_job_ids: [],
        depends_on_proposal_slugs: [],
        repository_id: repository.id,
        repository: repository.slug,
        route_to_backlog: false,
        initial_job_state: "default",
        insertion: nil,
        investigation: false,
        provider_setting: "default",
        priority: "medium",
        question_eagerness: nil,
        question_eagerness_reason: nil,
        planned_execution: default_planned_execution,
        goal_provenance: nil,
        proposer: nil,
        target_epic: nil,
        materialized: nil
      },
      {
        slug: "leaf",
        title: "Leaf",
        body: "Leaf body.",
        kind: "github_issue",
        state: "withdrawn",
        labels: [],
        dependencies: %w[root],
        dependency_requirements: [],
        depends_on_epic_ids: [],
        depends_on_job_ids: [],
        depends_on_proposal_slugs: [],
        repository_id: repository.id,
        repository: repository.slug,
        route_to_backlog: false,
        initial_job_state: "default",
        insertion: nil,
        investigation: false,
        provider_setting: "default",
        priority: "medium",
        question_eagerness: nil,
        question_eagerness_reason: nil,
        planned_execution: default_planned_execution,
        goal_provenance: nil,
        proposer: nil,
        target_epic: nil,
        materialized: {
          kind: "rejected",
          reason: "withdrawn"
        }
      }
    ])
  end

  it "lists materialized details for confirmed job and epic proposals" do
    job = Factories.job_record(user: user, repository: repository, issue_title: "Add inspection tools", state: "open")
    epic = Factories.epic(user: user, repository: repository, title: "Chat-driven job feedback loop")
    child_job = Factories.job_record(user: user, repository: repository, issue_title: "Add trigger", state: "queued")
    job_proposal = chat_session.proposals.create!(
      repository: repository,
      job: job,
      kind: "job",
      state: "confirmed",
      slug: "inspection-tools",
      title: "Add inspection tools",
      body: "Inspect more."
    )
    epic_proposal = chat_session.proposals.create!(
      repository: repository,
      epic: epic,
      kind: "epic",
      state: "confirmed",
      slug: "feedback-loop",
      title: "Chat-driven job feedback loop",
      body: "Bundle the work."
    )
    chat_session.proposals.create!(
      repository: repository,
      parent_proposal: epic_proposal,
      job: child_job,
      kind: "job",
      state: "confirmed",
      slug: "add-trigger",
      title: "Add trigger",
      body: "Trigger it."
    )

    response = jsonrpc("tools/call", params: { name: "list_proposals", arguments: {} })

    proposals = response_payload(response).fetch(:proposals)
    expect(proposals).to all(satisfy { |proposal| !proposal.key?(:id) })
    expect(proposals.find { |proposal| proposal[:slug] == job_proposal.slug }.fetch(:materialized)).to eq(
      kind: "job",
      job_id: job.id,
      job_title: "Add inspection tools",
      job_state: "open"
    )
    expect(proposals.find { |proposal| proposal[:slug] == epic_proposal.slug }.fetch(:materialized)).to eq(
      kind: "epic",
      epic_id: epic.id,
      epic_title: "Chat-driven job feedback loop",
      child_jobs: [
        { job_id: child_job.id, title: "Add trigger" }
      ]
    )
  end
end
