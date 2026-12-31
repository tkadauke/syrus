require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident participation", type: :request do
  # The first account is automatically promoted and bypasses repository write tiers.
  let_it_be(:bootstrap_admin) { Factories.user(admin: true) }
  let_it_be(:user) { Factories.user(admin: false) }
  let_it_be(:peer) { Factories.user(admin: false) }
  let_it_be(:repo) { Factories.repository(user: user) }
  let_it_be(:other) { Factories.repository(user: user) }
  let(:incident) do
    Incidents::Incident.create!(title: "Outage", level: "L2", impact: "Slow",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
  end
  let(:path) { "/api/v1/app/incidents/#{incident.display_id}/participants" }
  let_it_be(:chat) { ChatSession.create!(user: user, repository: repo) }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    RepositoryMembership.create!(repository: repo, user: peer, role: "read")
    Incidents::Responder.create!(incident: incident, user_id: user.id)
    sign_in_as(user)
  end

  def change_role(operation, **args)
    post path, params: args.merge(operation: operation), as: :json
  end

  def tool(operation, **args)
    Incidents::ChatToolSet.new.handle("manage_incident_participants",
      args.merge(incident: incident.display_id, operation: operation), { chat_session: chat })
  end

  def workflow_tool(role, operation, **args)
    run = double(id: 123, job: double(repository_id: repo.id))
    context = McpToolContext.new(surface: :run, role: role, user: user, run: run,
      repository: repo, allowed_repository_ids: [ repo.id ])
    allow(McpToolContext).to receive(:from_server_context).and_return(context)
    Incidents::WorkflowToolSet.new.handle("manage_incident_participants",
      args.merge(incident: incident.display_id, operation: operation), { run: run })
  end

  it "advertises only participant status to workflow reviewers" do
    context = McpToolContext.new(surface: :run, role: AgentRole::WORKFLOW_SECURITY_REVIEWER,
      user: user, repository: repo)
    tool = Incidents::WorkflowToolSet.tool_definitions(context: context).find { |entry| entry[:name] == "manage_incident_participants" }
    expect(tool.dig(:input_schema, :properties, :operation, :enum)).to eq([ "status" ])
  end

  it "keeps reviewers and read-only implementation agents from acting as the responding owner" do
    incident.incident_repositories.create!(repository: other)
    Incidents::Responder.create!(incident: incident, user_id: peer.id)
    [ AgentRole::WORKFLOW_SECURITY_REVIEWER, AgentRole::WORKFLOW_ADVERSARIAL_REVIEWER,
      AgentRole::WORKFLOW_IMPLEMENT ].each do |role|
      if role == AgentRole::WORKFLOW_IMPLEMENT
        # The other writable link is outside this run's scope.
        RepositoryMembership.find_by!(repository: repo, user: user).update!(role: "read")
      end
      expect(workflow_tool(role, "status").error?).to be_falsey
      expect(workflow_tool(role, "handover", target: "user-#{peer.id}", handover_id: 0, reason: "Shift").error?).to be(true)
      expect(workflow_tool(role, "remove_repository", repository_id: repo.id, reason: "Detach").error?).to be(true)
      expect(workflow_tool(role, "subscribe").error?).to be(true)
    end
    expect(incident.reload.lead_user_id).to be_nil
    expect(incident.incident_repositories.count).to eq(2)
    expect(Incidents::ParticipationEvent.count).to eq(0)
  end

  it "lets an implementation agent hand over within its writable scope" do
    Incidents::Responder.create!(incident: incident, user_id: peer.id)
    result = workflow_tool(AgentRole::WORKFLOW_IMPLEMENT, "handover",
      target: "user-#{peer.id}", handover_id: 0, reason: "Shift")
    expect(result.error?).to be_falsey
    expect(incident.reload.lead_user_id).to eq(peer.id)
    expect(Incidents::ParticipationEvent.sole).to have_attributes(actor_kind: "agent", run_id: 123)
  end

  it "requires write access to the specific link being detached even with another writable link" do
    incident.incident_repositories.create!(repository: other)
    RepositoryMembership.find_by!(repository: repo, user: user).update!(role: "read")
    context = McpToolContext.new(surface: :chat, role: AgentRole::CHAT_PLANNER, user: user,
      chat_session: chat, allowed_repository_ids: [ repo.id, other.id ])
    allow(McpToolContext).to receive(:from_server_context).and_return(context)
    expect(tool("remove_repository", repository_id: repo.id, reason: "Detach").error?).to be(true)
    expect(incident.incident_repositories.count).to eq(2)
  end

  it "rejects an expansion request after a write downgrade that leaves the audience unchanged" do
    context = McpToolContext.new(surface: :chat, role: AgentRole::CHAT_PLANNER, user: user,
      chat_session: chat, allowed_repository_ids: [ repo.id, other.id ])
    allow(McpToolContext).to receive(:from_server_context).and_return(context)
    preview = JSON.parse(tool("preview", repository_id: other.id).content.first.fetch(:text))
    RepositoryMembership.find_by!(repository: other, user: user).update!(role: "read")
    result = tool("request_expansion", repository_id: other.id, revision: preview.fetch("revision"),
      reason: "Dependencies", evidence: "Trace", idempotency_key: "request")
    expect(result.error?).to be(true)
    expect(Incidents::DecisionRequest.count).to eq(0)
  end

  it "finds shared handover reasons immediately and after rebuilding history" do
    sign_in_as(peer)
    change_role("join")
    sign_in_as(user)
    change_role("handover", target: "user-#{peer.id}", handover_id: 0, reason: "Nightshift access_token=synthetic123")
    expect(response).to be_successful
    lookup = -> { Incidents::SearchIndex.search("nightshift", user: peer).sole }
    match = lookup.call
    expect(match).to include(incident_id: incident.id, suffix: "?digest=1#timeline")
    expect(match.fetch(:snippet)).not_to include("synthetic123")
    Incidents::SearchIndex.rebuild!
    expect(lookup.call).to eq(match)
  end

  it "delivers only current subscriptions, readable targets and events since subscription" do
    updates = lambda do
      get "/api/v1/app/incidents"
      expect(response).to be_successful
      response.parsed_body.fetch("updates")
    end
    sign_in_as(peer)
    change_role("join")
    change_role("subscribe")
    sign_in_as(user)
    change_role("handover", target: "user-#{peer.id}", handover_id: 0, reason: "Shift")
    expect(response).to be_successful
    expect(updates.call).to be_empty
    base = "/api/v1/app/incident_decisions"
    post base, params: { operation: "expand_audience", incident_id: incident.id, rationale: "Dependencies",
      evidence: "Trace", idempotency_key: "expand", proposal: { repository_id: other.id } }, as: :json
    row = response.parsed_body.fetch("decision")
    post "#{base}/#{row['id']}/decide", params: { outcome: "denied", revision: row["revision"], reason: "Private" }, as: :json
    expect(response).to be_successful
    sign_in_as(peer)
    expect(updates.call.sole).to include("action" => "handover", "display_id" => incident.display_id, "title" => incident.title)
    grant = RepositoryMembership.create!(repository: other, user: peer, role: "read")
    expect(updates.call.pluck("outcome")).to contain_exactly("denied", "requested", nil)
    grant.destroy!
    expect(updates.call.sole.fetch("action")).to eq("handover")
    change_role("unsubscribe")
    expect(updates.call).to be_empty
    change_role("subscribe")
    expect(updates.call).to be_empty
    change_role("handover", target: "user-#{user.id}", handover_id: Incidents::ParticipationEvent.where(operation: "handover").maximum(:id), reason: "Return")
    expect(updates.call.size).to eq(1)
    RepositoryMembership.find_by!(user: peer, repository: repo).destroy!
    expect(updates.call).to be_empty
  end

  it "keeps subscriptions independent and accepts only the interactive reader's own role" do
    sign_in_as(peer)
    change_role("subscribe")
    expect(response).to be_successful, response.body
    get path
    expect(response.parsed_body).to include("subscribed" => true, "responding" => false)
    change_role("handover", target: "user-#{user.id}", reason: "shift", handover_id: 0)
    expect(response).to have_http_status(:forbidden)
    change_role("join", user_id: user.id, actor_kind: "human")
    expect(response).to have_http_status(:unprocessable_content)
    expect(Incidents::Responder.count).to eq(1)
    change_role("join")
    expect(response).to be_successful
    change_role("unsubscribe")
    expect(Incidents::Subscription.count).to eq(0)
    expect(Incidents::Responder.pluck(:user_id)).to contain_exactly(user.id, peer.id)
    RepositoryMembership.find_by!(user: peer, repository: repo).destroy!
    get path
    expect(response).to have_http_status(:not_found)
    change_role("join")
    expect(response).to have_http_status(:not_found)
    sign_in_as(user)
    change_role("leave")
    expect(response).to have_http_status(:conflict)
    expect(Incidents::Responder.exists?(user_id: user.id)).to be(true)
  end

  it "records a scoped coworker as a distinct responder and rejects an outdated handover" do
    expect(tool("join").error?).to be(true)
    expect(tool("join", coworker_id: 9).error?).to be(true)
    context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user: user,
      chat_session: chat, agent_actor: double(id: 9), capability_scopes: { "incidents.participate" => [ repo.id ] })
    allow(McpToolContext).to receive(:from_server_context).and_return(context)
    expect(tool("join").error?).to be_falsey
    expect(Incidents::Responder.count).to eq(1)
    change_role("handover", target: "coworker-9", reason: "Night shift", handover_id: 0)
    expect(response).to be_successful, response.body
    expect(incident.reload.lead_coworker_id).to eq(9)
    expect(tool("leave").error?).to be(true)
    change_role("leave")
    expect(response).to have_http_status(:conflict)
    transfer = { target: "user-#{user.id}", reason: "Day shift" }
    expect(tool("handover", **transfer, handover_id: 0).error?).to be(true)
    id = Incidents::ParticipationEvent.last.id
    expect(tool("handover", **transfer, handover_id: id).error?).to be_falsey
    expect(incident.reload.lead_user_id).to eq(user.id)
    expect(incident.lead_coworker_id).to be_nil
    expect(Incidents::ParticipationEvent.last).to have_attributes(previous_lead: "coworker-9", coworker_id: 9, actor_kind: "agent")
    expect(tool("preview", repository_id: other.id).error?).to be(true)
    RepositoryMembership.find_by!(user: user, repository: repo).destroy!
    expect(tool("status").error?).to be(true)
  end

  it "binds a coworker request to the preview and never authorizes the human behind it to sign by tool" do
    context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user: user,
      chat_session: chat, agent_actor: double(id: 9), capability_scopes: { "incidents.participate" => [ repo.id, other.id ] })
    allow(McpToolContext).to receive(:from_server_context).and_return(context)
    expect(tool("preview", repository_id: other.id).error?).to be(true)
    tool("join")
    preview = -> { JSON.parse(tool("preview", repository_id: other.id).content.first.fetch(:text)) }
    args = { repository_id: other.id, revision: preview.call.fetch("revision"), reason: "Dependencies", evidence: "Trace", idempotency_key: "request" }
    RepositoryMembership.create!(repository: other, user: Factories.user, role: "read")
    expect(tool("request_expansion", **args).error?).to be(true)
    expect(Incidents::DecisionRequest.count).to eq(0)
    args[:revision] = preview.call.fetch("revision")
    2.times { expect(tool("request_expansion", **args).error?).to be_falsey }
    request = Incidents::DecisionRequest.sole
    expect(request.requester.coworker_id).to eq(9)
    get "/api/v1/app/incident_decisions/#{request.id}"
    expect(response.parsed_body.fetch("decision")).to include("can_decide" => true, "action" => "expand_audience",
      "source" => { "display_id" => incident.display_id, "title" => incident.title, "web_path" => incident.web_path })
    sign_in_as(peer)
    get "/api/v1/app/incident_decisions/#{request.id}"
    expect(response).to have_http_status(:forbidden)
    expect(response.body).not_to include(other.slug)
    expect(tool("request_expansion", **args, outcome: "accepted").error?).to be(true)
    expect(incident.incident_repositories.count).to eq(1)
  end

  it "rechecks human membership after locking the incident for a departure" do
    Incidents::Responder.create!(incident: incident, user_id: peer.id)
    allow_any_instance_of(Incidents::DecisionPolicy).to receive(:lock_access!).and_wrap_original do |original, actor|
      RepositoryMembership.find_by!(repository: repo, user: peer).destroy!
      original.call(actor)
    end
    change_role("leave")
    expect(response).to have_http_status(:conflict)
    expect(Incidents::Responder.exists?(incident: incident, user_id: user.id)).to be(true)
  end

  it "blocks removing the only grant held by a human responder" do
    third = Factories.repository(user: peer)
    incident.incident_repositories.create!(repository: third)
    change_role("remove_repository", repository_id: repo.id, reason: "Narrow visibility")
    expect(response).to have_http_status(:conflict)
    expect(incident.incident_repositories.count).to eq(2)
  end

  it "previews only counts and the readable target, and a declined request never adds a link" do
    outsider = Factories.user
    RepositoryMembership.create!(user: outsider, repository: other, role: "read")
    change_role("preview", repository_id: other.id)
    expect(response.parsed_body.except("v", "revision")).to eq("before" => 2, "after" => 3, "new_readers" => 1, "repository" => other.slug)
    expect(Incidents::DecisionRequest.count).to eq(0)
    base = "/api/v1/app/incident_decisions"
    post base, params: { operation: "expand_audience", incident_id: incident.id, rationale: "Shared dependencies",
      evidence: "Both services failed", idempotency_key: "expand", proposal: { repository_id: other.id } }, as: :json
    row = response.parsed_body.fetch("decision")
    post "#{base}/#{row['id']}/decide", params: { outcome: "denied", revision: row["revision"], reason: "Private" }, as: :json
    expect(response).to be_successful
    expect(incident.incident_repositories.count).to eq(1)
    sign_in_as(outsider)
    get path
    expect(response).to have_http_status(:not_found)
  end

  it "rejects a same-count reader swap between request and acceptance" do
    grant = RepositoryMembership.create!(user: Factories.user, repository: other, role: "read")
    base = "/api/v1/app/incident_decisions"
    post base, params: { operation: "expand_audience", incident_id: incident.id, rationale: "Dependencies",
      evidence: "Both failed", idempotency_key: "expand", proposal: { repository_id: other.id } }, as: :json
    row = response.parsed_body.fetch("decision")
    grant.destroy!
    RepositoryMembership.create!(user: Factories.user, repository: other, role: "read")
    post "#{base}/#{row['id']}/decide", params: { outcome: "accepted", revision: row["revision"] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(Incidents::DecisionRequest.sole.decision.outcome).to eq("superseded")
  end

  it "batches retirement checks for overlapping incidents and counts team access" do
    remaining = Factories.repository(user: peer)
    team = Team.create!(name: SecureRandom.uuid)
    TeamRepository.create!(repository: remaining, team: team, role: "read")
    team.team_memberships.create!(user: user, role: "member")
    counts = [ 1, 5 ].map do |size|
      retiring = Factories.repository(user: user)
      records = Array.new(size) do
        record = Incidents::Incident.create!(title: SecureRandom.uuid, level: "L2", impact: "Slow",
          incident_repositories: [ retiring, remaining ].map { |r| Incidents::IncidentRepository.new(repository: r) })
        Incidents::Responder.create!(incident: record, user_id: user.id)
        record
      end
      queries = []
      capture = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(/^(SELECT|DELETE)/i) }
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        Incidents::IncidentRepository.retire!(retiring)
      end
      expect(Incidents::IncidentRepository.where(incident: records).pluck(:repository_id)).to eq([ remaining.id ] * size)
      queries.size
    end
    expect(counts.last).to eq(counts.first)
  end

  it "checks each incident separately and rolls back retirement if one loses its only human responder" do
    incident.incident_repositories.create!(repository: Factories.repository(user: peer))
    # The same human retains access to a different incident in the batch.
    safe = Incidents::Incident.create!(title: "Builds", level: "L2", impact: "Delayed",
      incident_repositories: [ repo, other ].map { |r| Incidents::IncidentRepository.new(repository: r) })
    Incidents::Responder.create!(incident: safe, user_id: user.id)
    expect(repo.destroy).to be(false)
    expect(repo.errors.full_messages).to include(I18n.t("incidents.last_responder"))
    expect(safe.incident_repositories.count).to eq(2)
    expect(incident.incident_repositories.count).to eq(2)
  end

  it "protects the last link and revokes subscriber and responder reads on unlink" do
    change_role("remove_repository", repository_id: repo.id, reason: "Wrong link")
    expect(response).to have_http_status(:conflict)
    incident.incident_repositories.create!(repository: other)
    sign_in_as(peer)
    change_role("join")
    change_role("subscribe")
    sign_in_as(user)
    change_role("remove_repository", repository_id: repo.id, reason: "Wrong link")
    expect(response).to be_successful, response.body
    sign_in_as(peer)
    get path
    expect(response).to have_http_status(:not_found)
    get "/api/v1/app/incidents/#{incident.id}/preview"
    expect(response).to have_http_status(:not_found)
  end
end
