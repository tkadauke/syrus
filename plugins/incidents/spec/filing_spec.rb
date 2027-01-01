require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident intake", type: :request do
  let(:user) { Factories.user(admin: false) }
  let(:peer) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:other) { Factories.repository(user: user) }
  let(:chat) { ChatSession.create!(user: user, repository: repo) }
  let(:run) { Factories.job_with_run(user: user, repository: repo, run_attrs: { state: "running" }).runs.first }
  let(:path) { "/api/v1/app/incident_decisions" }
  let(:draft) do
    { idempotency_key: "connection-outage", evidence: "Probe failed", rationale: "Coordinate restoration",
      proposal: { level: "L2", repository_ids: [ repo.id ], title: "Timeouts", impact: "Cannot connect" } }
  end

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    RepositoryMembership.create!(repository: repo, user: peer, role: "write")
  end

  def tool(name, args, context = { chat_session: chat })
    provider = context.key?(:run) ? Incidents::WorkflowToolSet : Incidents::ChatToolSet
    result = provider.new.handle(name, args, context)
    JSON.parse(result.content.first.fetch(:text))
  rescue JSON::ParserError
    expect(result.error?).to be(true)
    :refused
  end

  def preview(attrs)
    post "#{path}/preview", params: attrs, as: :json
    expect(response).to be_successful, response.body
    response.parsed_body
  end

  it "publishes scoped incident operations on chat and workflow surfaces" do
    definitions = Incidents::ChatToolSet.tool_definitions(tier: :deferred)
    # Both private message previews and pending Job proposals require the originating chat.
    chat_only = %w[preview_incident_chat propose_incident_follow_up]
    expect(definitions.pluck(:name)).to include(*chat_only)
    expect(Incidents::WorkflowToolSet.tool_definitions).to eq(definitions.reject { |tool| chat_only.include?(tool[:name]) })
    expect(definitions.pluck(:name)).to match_array(Incidents::PermissionProvider::TOOLS)
    definitions.each do |definition|
      expect(definition.fetch(:capability_descriptor)).to be_present
      MCP::Tool.define(**definition.slice(:name, :description, :input_schema)) { nil }
    end
  end

  it "binds filing and attachment previews to the redacted text saved in history" do
    sign_in_as(user)
    diagnostic = "Timeout at https://probe:example456@example.org/log access_token=synthetic123"
    attrs = draft.deep_merge(evidence: diagnostic, proposal: { symptoms: diagnostic })
    revision = preview(attrs).fetch("revision")
    post "#{path}/file", params: attrs.merge(revision: revision), as: :json
    expect(response).to be_successful, response.body
    record = Incidents::Incident.sole
    safe = record.intake.fetch("symptoms")
    expect(safe).to include("Timeout", "example.org/log")
    expect(safe).not_to match(/synthetic123|example456/)
    expect(Incidents::DecisionRequest.sole.evidence).to eq(safe)

    selection = { incident_id: record.display_id, evidence: diagnostic }
    post "#{path}/preview_attachment", params: selection, as: :json
    revision = response.parsed_body.fetch("revision")
    post "#{path}/attach", params: selection.merge(revision: revision, idempotency_key: "excerpt"), as: :json
    expect(response).to be_successful, response.body
    expect(Incidents::DecisionRequest.find_by!(action: "attach_evidence").evidence).to eq(safe)
  end

  it "previews without allocating anything, files historical impact once and defaults the lead to the operator" do
    sign_in_as(user)
    get "#{path}/options"
    expect(response.parsed_body.fetch("leads").pluck("id")).to contain_exactly(user.id, peer.id)
    attrs = draft.deep_merge(proposal: { started_at: 2.days.ago.iso8601, impact_ended_at: 1.day.ago.iso8601 })
    result = preview(attrs)
    expect(result["audience"]).to eq("repositories" => [ repo.slug ], "readers" => 2)
    expect(Incidents::DecisionRequest.count).to eq(0)
    post "#{path}/file", params: attrs.merge(revision: "stale"), as: :json
    expect(response).to have_http_status(:conflict)
    expect(Incidents::Incident.count).to eq(0)
    2.times do
      post "#{path}/file", params: attrs.merge(revision: result["revision"]), as: :json
      expect(response).to be_successful, response.body
    end
    record = Incidents::Incident.sole
    expect(record.lead_user_id).to eq(user.id)
    expect(record.intake["started_at"]).to eq(attrs[:proposal][:started_at])
    expect(Incidents::Responder.sole.user_id).to eq(user.id)
    expect(preview(attrs)["matches"].sole["display_id"]).to eq(record.display_id)
  end

  it "requires a complete ordered plan for both templates and starts scheduled" do
    sign_in_as(user)
    %w[migration exercise].each do |template|
      plan = { title: "Rehearsal", template: template, objective: "Test cutover", level: "L4", lead_user_id: peer.id,
        window_start: 1.day.from_now.iso8601, window_end: 2.days.from_now.iso8601, success_criteria: "Read back",
        abort_conditions: "High latency", rollback_plan: "Restore snapshot", repository_ids: [ repo.id ] }
      attrs = draft.merge(proposal: plan, idempotency_key: template)
      [ plan.except(:abort_conditions), plan.merge(window_end: plan[:window_start]), plan.merge(lead_user_id: -1) ].each do |bad|
        post "#{path}/preview", params: attrs.merge(proposal: bad), as: :json
        expect(response.status).to eq(422)
      end
      revision = preview(attrs)["revision"]
      post "#{path}/file", params: attrs.merge(revision: revision), as: :json
      expect(response).to be_successful, response.body
      expect(Incidents::Incident.last).to have_attributes(decision_state: "scheduled", lead_user_id: peer.id)
      expect(Incidents::Incident.last.intake["template"]).to eq(template)
      expect(Incidents::Responder.where(incident: Incidents::Incident.last).sole.user_id).to eq(user.id)
    end
  end

  it "keeps unattended retries in one inbox, refuses automated approval and shares dismissal" do
    args = { run: run }
    expect(tool("propose_incident", draft.merge(preview_only: true), args)).to eq("matches" => [])
    expect(Incidents::DecisionRequest.count).to eq(0)
    row = tool("propose_incident", draft, args)
    expect(row).to include("status" => "pending")
    expect(tool("propose_incident", draft, args)).to eq(row)
    expect(tool("propose_incident", draft.merge(outcome: "accepted"), args)).to eq(:refused)
    expect(tool("propose_incident", draft.deep_merge(proposal: { repository_ids: [ other.id ] }), args)).to eq(:refused)
    expect(tool("approve_incident", {}, args)).to eq(:refused)
    id = row.fetch("proposal_id")
    sign_in_as(peer)
    get "#{path}/#{id}"
    revision = response.parsed_body.fetch("decision").fetch("revision")
    post "#{path}/file", params: draft.merge(revision: revision), as: :json,
      headers: { "Authorization" => "Bearer #{McpInvocationContext.issue_for_app_run(run)}" }
    expect(response).to have_http_status(:forbidden)
    post "#{path}/#{id}/decide", params: { revision: revision, outcome: "denied", reason: "False alarm" }, as: :json
    expect(response).to be_successful
    expect(tool("incident_proposal_status", { proposal_id: id }, args)["status"]).to eq("denied")
    expect(tool("propose_incident", draft, args)["status"]).to eq("denied")
    expect(Incidents::Incident.count).to eq(0)
    expect(Incidents::DecisionRequest.count).to eq(1)
  end

  it "confines chat revisions and withdrawals to their origin and attached repositories" do
    expect(tool("propose_incident", draft.deep_merge(proposal: { repository_ids: [ other.id ] }))).to eq(:refused)
    original = tool("propose_incident", draft)
    id = original.fetch("proposal_id")
    args = draft.merge(proposal_id: id, evidence: "Confirmed", idempotency_key: "revision")
    expect(tool("revise_incident_proposal", args, chat_session: ChatSession.create!(user: user, repository: repo))).to eq(:refused)
    revised = tool("revise_incident_proposal", args)
    expect(tool("revise_incident_proposal", args)).to eq(revised)
    expect(Incidents::DecisionRequest.find(id).decision.outcome).to eq("superseded")
    2.times do
      expect(tool("withdraw_incident_proposal", revised.slice("proposal_id"))["status"]).to eq("withdrawn")
    end
    expect(Incidents::Incident.count).to eq(0)
  end

  it "checks coworker grant scope independently of the owner's access" do
    context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user: user,
      chat_session: chat, agent_actor: double(id: 9), capability_scopes: { "incidents.propose" => [ repo.id ] })
    allow(McpToolContext).to receive(:from_server_context).and_return(context)
    expect(tool("propose_incident", draft.deep_merge(proposal: { repository_ids: [ other.id ] }))).to eq(:refused)
    expect(tool("propose_incident", draft)["status"]).to eq("pending")
    expect(Incidents::DecisionRequest.sole.requester.coworker_id).to eq(9)
    expect(Incidents::Responder.count).to eq(0)
  end

  it "atomically files an operator edit and preserves the proposed evidence" do
    id = tool("propose_incident", draft).fetch("proposal_id")
    original = Incidents::DecisionRequest.find(id)
    sign_in_as(peer)
    edited = draft.merge(evidence: "Reviewed", replaces_id: id, replaces_revision: original.revision)
      .deep_merge(proposal: { title: "Confirmed timeouts" })
    revision = preview(edited)["revision"]
    2.times do
      post "#{path}/file", params: edited.merge(revision: revision), as: :json
      expect(response).to be_successful, response.body
    end
    expect(original.reload.evidence).to eq("Probe failed")
    expect(original.decision.outcome).to eq("superseded")
    expect(Incidents::Incident.sole.title).to eq("Confirmed timeouts")
    get "#{path}/#{id}"
    expect(response.parsed_body.dig("decision", "decision", "result_incident_id")).to eq(Incidents::Incident.sole.id)
    expect(tool("incident_proposal_status", { proposal_id: id })).to include("status" => "accepted", "incident_id" => Incidents::Incident.sole.id)
    expect(Incidents::Responder.sole.user_id).to eq(peer.id)
    post "#{path}/#{id}/decide", params: { revision: original.revision, outcome: "accepted" }, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "does not resolve a renamed repository from a revoked coworker grant" do
    grant = Incidents::ChatToolSet.coworker_grants.find { |grant| grant[:name] == "incidents.propose" }
    scope = [ repo.id ]
    grant.fetch(:scope_options_callback).call(user: peer)
    expect(grant.fetch(:scope_label_callback).call(scope)).to eq(repo.slug)

    RepositoryMembership.find_by!(user: peer, repository: repo).destroy!
    repo.update!(name: "private-after-revocation")
    expect(grant.fetch(:scope_options_callback).call(user: peer)).not_to include(scope)
    expect(grant.fetch(:scope_label_callback).call(scope)).to eq("—")
    # Prompt rendering can receive a fresh descriptor without loading owner options.
    fresh = Incidents::ChatToolSet.coworker_grants.find { |grant| grant[:name] == "incidents.propose" }
    expect(fresh.fetch(:scope_label_callback).call(scope)).to eq("—")
  end

  it "loads coworker scope labels in one query regardless of repository count" do
    grant = Incidents::ChatToolSet.coworker_grants.find { |grant| grant[:name] == "incidents.propose" }
    2.times do |index|
      repository = index.zero? ? repo : other
      queries = []
      capture = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(/SELECT.*FROM .repositories./i) }
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        options = grant.fetch(:scope_options_callback).call(user: user)
        expect(options.map(&grant.fetch(:scope_label_callback))).to include(repository.slug)
      end
      expect(queries.size).to eq(1)
    end
  end

  describe "attaching evidence to an existing incident" do
    before do
      sign_in_as(user)
      post "#{path}/file", params: draft.merge(revision: preview(draft)["revision"]), as: :json
      expect(response).to be_successful
      sign_in_as(peer)
    end

    let(:target) { Incidents::Incident.sole }
    let(:original) { Incidents::DecisionRequest.find(tool("propose_incident", draft).fetch("proposal_id")) }
    let(:selection) do
      { incident_id: target.display_id, evidence: "Selected excerpt", replaces_id: original.id,
        replaces_revision: original.revision, idempotency_key: "attach-once" }
    end
    let(:confirmed) do
      post "#{path}/preview_attachment", params: selection, as: :json
      expect(response).to be_successful, response.body
      expect(response.parsed_body["readers"]).to eq(2)
      selection.merge(revision: response.parsed_body.fetch("revision"))
    end

    it "records only the excerpt once and shares the terminal result without changing lifecycle or responders" do
      post "#{path}/attach", params: confirmed.merge(evidence: "Changed"), as: :json
      expect(response).to have_http_status(:conflict)
      2.times do
        post "#{path}/attach", params: confirmed, as: :json
        expect(response).to be_successful, response.body
      end
      expect(Incidents::Incident.sole.decision_state).to eq("active")
      expect(Incidents::Responder.sole.user_id).to eq(user.id)
      expect(Incidents::DecisionRequest.where(incident: target).sole.evidence).to eq("Selected excerpt")
      expect(Incidents::SearchIndex.search("excerpt", user: peer)).to include(include(incident_id: target.id))
      get path
      expect(response.parsed_body["decisions"]).to be_empty
      get "#{path}/#{original.id}"
      expect(response.parsed_body.dig("decision", "decision", "outcome")).to eq("attached")
      expect(tool("incident_proposal_status", { proposal_id: original.id })).to include("status" => "attached", "incident_id" => target.id)
      get path, params: { incident_id: target.display_id }
      expect(response.parsed_body["decisions"].first).to include("action" => "attach_evidence", "evidence" => "Selected excerpt")
      post "#{path}/attach", params: confirmed.merge(idempotency_key: "another"), as: :json
      expect(response).to have_http_status(:conflict)
    end

    it "shows the attachment in filing history only while the viewer can read the target" do
      RepositoryMembership.create!(repository: other, user: peer, role: "write")
      source = ChatSession.create!(user: user, repository: other)
      attrs = draft.deep_merge(proposal: { repository_ids: [ other.id ] })
      id = tool("propose_incident", attrs, chat_session: source).fetch("proposal_id")
      excerpt = { incident_id: target.display_id, evidence: "Selected excerpt", replaces_id: id,
        replaces_revision: Incidents::DecisionRequest.find(id).revision }
      post "#{path}/preview_attachment", params: excerpt, as: :json
      post "#{path}/attach", params: excerpt.merge(revision: response.parsed_body.fetch("revision"), idempotency_key: "link"), as: :json
      expect(response).to be_successful

      get path, params: { history: "1" }
      row = response.parsed_body.fetch("decisions").find { |item| item["id"] == id }
      expect(row.fetch("requester")).to include("actor_kind" => "agent", "user_id" => user.id)
      expect(row.fetch("evidence")).to eq(draft[:evidence])
      expect(row.fetch("decision")).to include("outcome" => "attached", "result_incident_id" => target.id, "user_id" => peer.id)

      viewer = Factories.user(admin: false)
      RepositoryMembership.create!(repository: other, user: viewer, role: "write")
      sign_in_as(viewer)
      get path, params: { history: "1" }
      hidden = response.parsed_body.fetch("decisions").sole
      expect(hidden.fetch("id")).to eq(id)
      expect(hidden.fetch("decision")).to include("outcome" => "superseded", "result_incident_id" => nil)
      expect(response.body).not_to include("Selected excerpt", target.display_id)
    end

    it "batches attachment outcomes across a history page" do
      post "#{path}/attach", params: confirmed, as: :json
      get path, params: { history: "1" }
      baseline = capture_performance_budget { get path, params: { history: "1" } }
      3.times do |index|
        key = "extra-#{index}"
        id = tool("propose_incident", draft.merge(idempotency_key: key)).fetch("proposal_id")
        attrs = selection.merge(replaces_id: id, replaces_revision: Incidents::DecisionRequest.find(id).revision, idempotency_key: key)
        post "#{path}/preview_attachment", params: attrs, as: :json
        post "#{path}/attach", params: attrs.merge(revision: response.parsed_body.fetch("revision")), as: :json
        expect(response).to be_successful
      end
      # Warm the session user after writes clear the query cache, as for the baseline.
      get path, params: { history: "1" }
      many = capture_performance_budget { get path, params: { history: "1" } }
      expect(response.parsed_body.fetch("decisions").count { |item| item.dig("decision", "outcome") == "attached" }).to eq(4)
      expect(many[:sql_count]).to be <= baseline[:sql_count]
    end

    it "attaches a direct excerpt without a proposal and rejects generic requests for this action" do
      attrs = { incident_id: target.display_id, evidence: "Only this text" }
      post path, params: draft.merge(attrs).merge(operation: "attach_evidence"), as: :json
      expect(response.status).to eq(422)
      post "#{path}/preview_attachment", params: attrs, as: :json
      revision = response.parsed_body.fetch("revision")
      post "#{path}/attach", params: attrs.merge(revision: revision, idempotency_key: "direct"), as: :json
      expect(response).to be_successful
      expect(Incidents::DecisionRequest.where(incident: target).sole).to have_attributes(replaces_id: nil, evidence: "Only this text")
    end

    it "rejects automated, stale and revoked confirmations without deciding the proposal" do
      post "#{path}/attach", params: confirmed, as: :json,
        headers: { "Authorization" => "Bearer #{McpInvocationContext.issue_for_app_run(run)}" }
      expect(response).to have_http_status(:forbidden)
      RepositoryMembership.create!(repository: repo, user: Factories.user(admin: false), role: "read")
      post "#{path}/attach", params: confirmed, as: :json
      expect(response).to have_http_status(:conflict)
      RepositoryMembership.find_by!(repository: repo, user: peer).update!(role: "read")
      post "#{path}/attach", params: confirmed, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(original.reload.decision).to be_nil
      expect(Incidents::DecisionRequest.where(incident: target)).to be_empty
    end
  end
end
