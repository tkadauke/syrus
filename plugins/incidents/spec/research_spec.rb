require "rails_helper"

RSpec.describe "Incident research", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:other) { Factories.repository(user: user) }
  let(:chat) { ChatSession.create!(user: user, repository: repo) }
  let(:shared) { record("Queue stalled", repo, other) }
  let(:run) { Factories.job_with_run(user: user, repository: repo, run_attrs: { state: "running" }).runs.first }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    sign_in_as(user)
  end

  def record(title, *repos)
    Incidents::Incident.create!(title: title, impact: "Unavailable", level: "L2",
      intake: { symptoms: "Backpressure" },
      incident_repositories: repos.map { |repository| Incidents::IncidentRepository.new(repository: repository) })
  end

  def link(type, ref, relationship = "affected")
    post "/api/v1/app/incidents/#{shared.id}/work", as: :json,
      params: { target_type: type, target_ref: ref.to_s, relationship: relationship }
    expect(response).to be_successful, response.body
  end

  def tool(name, args, context = { chat_session: chat })
    provider = context.key?(:run) ? Incidents::WorkflowToolSet : Incidents::ChatToolSet
    result = provider.new.handle(name, args, context)
    return :refused if result.error?

    JSON.parse(result.content.first.fetch(:text))
  end

  it "keeps incomplete text filters editable without selecting matches or excerpts" do
    Incidents::Responder.create!(incident: shared, user_id: user.id)
    link("path", "#{repo.id}:app/jobs")
    other_record = record("Other", repo)
    blank = %w[path component work responder].map do |field|
      { "field" => field, "op" => field == "responder" ? "is" : "contains", "value" => "" }
    end
    tree = { "and" => blank }
    get "/api/v1/app/incidents", params: { q: Filters::QueryParam.encode(tree) }
    expect(response).to be_successful, response.body
    expect(response.parsed_body.fetch("filter")).to eq(tree)
    rows = response.parsed_body.fetch("incidents")
    expect(rows.pluck("display_id")).to contain_exactly(shared.display_id, other_record.display_id)
    expect(rows.pluck("snippet")).to all(be_nil)

    filled = blank.first.merge("value" => "app/jobs")
    tree = { "and" => [ blank.second, filled, { "not" => blank.last } ] }
    get "/api/v1/app/incidents", params: { q: Filters::QueryParam.encode(tree) }
    expect(response.parsed_body.fetch("incidents").sole).to include("display_id" => shared.display_id,
      "reason" => "path", "snippet" => "app/jobs")
  end

  it "ranks and pages only visible results, rechecking exact reads and hiding unrelated repositories" do
    shared
    second = record("Queue queue", repo)
    hidden = record("Queue queue queue", other)
    first = tool("search_incidents", query: "queue", limit: 1)
    expect(first.fetch("incidents").sole).to include("display_id" => second.display_id, "snippet" => second.title)
    page = tool("search_incidents", query: "queue", offset: first.fetch("next_offset"), limit: 1)
    expect(page.fetch("incidents").sole.fetch("display_id")).to eq(shared.display_id)
    expect(page.fetch("next_offset")).to be_nil
    expect(tool("search_incidents", query: hidden.display_id).fetch("incidents")).to be_empty
    expect(tool("read_incident", incident: hidden.slug)).to eq(:refused)
    expect(tool("read_incident", incident: shared.display_id).dig("incident", "repositories").sole.fetch("id")).to eq(repo.id)
    RepositoryMembership.find_by!(user: user, repository: repo).destroy!
    expect(tool("read_incident", incident: shared.display_id)).to eq(:refused)
  end

  it "combines live filters before pagination and prevents private links from influencing matches" do
    Incidents::Responder.create!(incident: shared, user_id: user.id)
    prior = record("Queue slow", repo)
    job = Factories.job_record(repository: repo)
    private_job = Factories.job_record(repository: other)
    link("job", private_job.id, "prevents")
    link("job", job.id, "prevents")
    link("incident", prior.id, "recurred_from")
    link("component", "#{repo.id}:scheduler")
    link("path", "#{repo.id}:app/jobs")
    link("path", "#{other.id}:restricted/config.rb")
    criteria = { state: "active", level: "L2", recurring: true, open_follow_up: true, responder: "user-#{user.id}",
      work: "JOB-#{job.id}", component: "scheduler", path: "app/jobs" }
    result = tool("list_incidents", criteria.merge(created_after: 1.day.ago.iso8601, repository_id: repo.id))
    expect(result.fetch("incidents").sole.fetch("display_id")).to eq(shared.display_id)
    chips = criteria.map do |field, value|
      { field: field.to_s, op: %i[work component path].include?(field) ? "contains" : "is", value: value.to_s }
    end
    get "/api/v1/app/incidents", params: { q: Filters::QueryParam.encode("and" => chips) }
    expect(response.parsed_body.fetch("incidents").sole.fetch("display_id")).to eq(shared.display_id)
    expect(tool("find_related_incidents", work: "JOB-#{private_job.id}").fetch("incidents")).to be_empty
    expect(tool("list_incidents", path: "restricted").fetch("incidents")).to be_empty
    expect(tool("find_related_incidents", path: "restricted/config.rb").fetch("incidents")).to be_empty
    match = tool("find_related_incidents", path: "app/jobs/send.rb", query: "backpressure").fetch("incidents").first
    expect(match).to include("active_report" => true, "reasons" => contain_exactly("path", "symptom"),
      "web_path" => "#{shared.web_path}?work=1#timeline")
  end

  it "removes a responder from search when they lose the last affected repository" do
    responder = Factories.user(admin: false)
    membership = RepositoryMembership.create!(user: responder, repository: repo, role: "read")
    Incidents::Responder.create!(incident: shared, user_id: responder.id)
    criteria = { responder: "user-#{responder.id}" }
    expect(tool("list_incidents", criteria).fetch("incidents").sole.fetch("display_id")).to eq(shared.display_id)
    membership.destroy!
    expect(tool("list_incidents", criteria).fetch("incidents")).to be_empty
  end

  it "keeps reviewer reads within the run repository and coworker reads within the grant" do
    hidden = record("Private report", other)
    shared
    RepositoryMembership.find_by!(user: user, repository: repo).update!(role: "read")
    reviewer = McpToolContext.new(surface: :run, role: AgentRole::WORKFLOW_SECURITY_REVIEWER, user: user,
      run: run, repository: repo, allowed_repository_ids: [ repo.id, other.id ])
    allow(McpToolContext).to receive(:from_server_context).and_call_original
    allow(McpToolContext).to receive(:from_server_context).with({ run: run }).and_return(reviewer)
    names = Incidents::WorkflowToolSet.tool_definitions(context: reviewer).pluck(:name)
    expect(names).to include("search_incidents", "read_incident", "list_incidents", "find_related_incidents", "read_incident_timeline", "read_incident_graphs")
    expect(names).not_to include("write_incident_timeline")
    expect(names).not_to include("publish_incident_graph")
    expect(names).to include("list_incident_graphs", "read_incident_graph", "list_incident_graph_versions")
    expect(names & %w[create_incident_graph update_incident_graph restore_incident_graph_version archive_incident_graph]).to be_empty
    expect(tool("list_incidents", {}, run: run).fetch("incidents").sole.fetch("display_id")).to eq(shared.display_id)
    expect(tool("read_incident", { incident: hidden.display_id }, run: run)).to eq(:refused)
    coworker = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user: user, chat_session: chat,
      agent_actor: double(id: 9), capability_scopes: { "incidents.participate" => [ repo.id ] }, allowed_repository_ids: [ repo.id, other.id ])
    allow(McpToolContext).to receive(:from_server_context).with({ chat_session: chat }).and_return(coworker)
    expect(tool("search_incidents", query: "backpressure").fetch("incidents").sole.fetch("display_id")).to eq(shared.display_id)
  end

  it "suggests one active duplicate for overlapping symptoms without unrelated padding or a write" do
    shared
    unrelated = record("Disk offline", repo)
    unrelated.update!(intake: {}, impact: "Disk full")
    proposal = { repository_ids: [ repo.id ], title: "New alert", level: "L2", impact: "Slow", symptoms: "Backpressure" }
    post "/api/v1/app/incident_decisions/preview", as: :json, params: { proposal: proposal, evidence: "Probe", rationale: "Check" }
    expect(response.parsed_body.fetch("matches").sole).to include("display_id" => shared.display_id,
      "reasons" => [ "symptom" ], "snippet" => "Backpressure", "active_report" => true)
    expect(Incidents::DecisionRequest.all).to be_empty
  end
end
