require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident response", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:user) { Factories.user(admin: false) }
  let_it_be(:peer) { Factories.user(admin: false) }
  let_it_be(:repo) { Factories.repository(user: user) }
  let_it_be(:chat) { ChatSession.create!(user: user, repository: repo) }
  let(:incident) do
    Incidents::Incident.create!(title: "Outage", level: "L2", impact: "Slow", lead_user_id: user.id,
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
  end
  let(:path) { "/api/v1/app/incidents/#{incident.display_id}" }
  let(:resolution) { { verification: "Replayed", risks: "None", impact_ended_at: 1.hour.ago.iso8601 } }
  let(:mitigation) { { intervention: "Rollback", impact: "One region slow" } }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    RepositoryMembership.create!(repository: repo, user: peer, role: "read")
    [ user, peer ].each { |actor| Incidents::Responder.create!(incident: incident, user_id: actor.id) }
    sign_in_as(user)
  end

  def status
    get path
    response.parsed_body.fetch("incident").fetch("response")
  end

  def change(operation, proposal, expected = 200, revision: status.fetch("revision"))
    post "#{path}/response", params: { operation:, proposal:, rationale: "Observed change", evidence: "Probe 3",
      revision:, idempotency_key: SecureRandom.uuid }, as: :json
    expect(response.status).to eq(expected), response.body
    response.parsed_body["request_id"]
  end

  def accept(id, expected = 200)
    url = "/api/v1/app/incident_decisions/#{id}"
    get url
    row = response.parsed_body.fetch("decision")
    expect(row.dig("source", "display_id")).to eq(incident.display_id)
    post "#{url}/decide", params: { revision: row.fetch("revision"), outcome: "accepted" }, as: :json
    expect(response.status).to eq(expected), response.body
  end

  it "redacts response writes and historical evidence for readers scoped to another repository" do
    reader = Factories.user(admin: false)
    other = Factories.repository(user: reader)
    incident.incident_repositories.create!(repository: other)
    tools = Incidents::ChatToolSet.new
    diagnostic = "Probe access_token=synthetic123 https://agent:example456@example.org/log"
    args = { incident: incident.display_id, operation: "update", proposal: { summary: diagnostic, impact: diagnostic },
      evidence: diagnostic, rationale: diagnostic, revision: status["revision"], idempotency_key: "probe" }
    2.times { expect(tools.handle("update_incident", args, { chat_session: chat }).error?).to be_falsey }
    row = Incidents::DecisionRequest.sole
    safe = row.evidence
    expect(safe).to include("Probe", "example.org/log")
    expect(safe).not_to match(/synthetic123|example456/)
    expect([ row.rationale, row.proposal["summary"], incident.reload.impact ]).to all(eq(safe))

    # Simulate immutable records written before redaction was introduced.
    Incidents::DecisionRequest.where(id: row.id).update_all(evidence: diagnostic, rationale: diagnostic,
      proposal: { "summary" => diagnostic, "impact" => diagnostic })
    incident.update!(impact: diagnostic)
    sign_in_as(reader)
    get path
    expect(response.parsed_body.dig("incident", "response", "fields", "evidence")).to eq(safe)
    expect(response.body).not_to match(/synthetic123|example456/)
    get "/api/v1/app/incident_decisions/#{row.id}"
    expect(response.parsed_body.dig("decision", "evidence")).to eq(safe)
    expect(response.body).not_to match(/synthetic123|example456/)
    session = ChatSession.create!(user: reader, repository: other)
    result = tools.handle("update_incident", { incident: incident.display_id, operation: "status" }, { chat_session: session })
    body = result.content.first.fetch(:text)
    expect(JSON.parse(body).dig("fields", "evidence")).to eq(safe)
    expect(body).not_to match(/synthetic123|example456/)
  end

  it "rejects whitespace-only chat timestamps but allows clearing a scheduled update" do
    scheduled = 1.hour.from_now.iso8601
    change("update", { next_update: scheduled })
    tools = Incidents::ChatToolSet.new
    args = { incident: incident.display_id, operation: "update", proposal: { next_update: "  " },
      evidence: "Probe 42", rationale: "Rescheduling", revision: status["revision"], idempotency_key: "schedule" }
    expect(tools.handle("update_incident", args, { chat_session: chat }).error?).to be(true)
    expect(status.dig("fields", "next_update")).to eq(scheduled)
    args[:proposal] = { next_update: "" }
    expect(tools.handle("update_incident", args, { chat_session: chat }).error?).to be_falsey
    expect(status.dig("fields", "next_update")).to eq("")
  end

  it "preserves long mitigation impact when only the summary changes" do
    impact = "x" * 16_001
    change("mitigate", mitigation.merge(impact: impact))
    change("update", { summary: "Recovery confirmed" })
    expect(Incidents::SearchIndex.search("rollback recovery", user: user)).to include(include(incident_id: incident.id))
    expect(status.dig("fields", "summary")).to eq("Recovery confirmed")
    expect(incident.reload.impact).to eq(impact)
  end

  it "keeps attributed revisions, rejects stale edits and retains peak severity after downgrade" do
    old = status.fetch("revision")
    change("update", { summary: "Verified", hypotheses: "Suspected", level: "L1", next_action: "Trace", next_update: 1.hour.from_now.iso8601 })
    change("update", { summary: "Old" }, 409, revision: old)
    change("update", { level: "L3", summary: "New" })
    expect(status).to include("peak_level" => "L1", "fields" => include("summary" => "New", "hypotheses" => "Suspected", "evidence" => "Probe 3"))
    expect(Incidents::DecisionRequest.first.proposal["summary"]).to eq("Verified")
    change("update", { level: "L4" }, 422)
    change("complete", { verification: "Done", outcome: "Success" }, 422)
    expect(incident.reload.level).to eq("L3")
  end

  it "supersedes pending resolution on new impact, then separates episodes even with unknown starts" do
    change("mitigate", mitigation)
    first = change("resolve", resolution)
    expect(status["state"]).to eq("mitigated")
    change("reactivate", mitigation.merge(impact: "All regions down"))
    expect(Incidents::DecisionRequest.find(first).decision.outcome).to eq("superseded")
    accept(first, 409)
    change("mitigate", mitigation)
    second = change("resolve", resolution)
    sign_in_as(peer)
    accept(second)
    reopen = change("reopen", { impact: "New outage" })
    expect(status["state"]).to eq("resolved")
    accept(reopen)
    expect(status["intervals"]).to eq([ { "started_at" => nil, "impact_ended_at" => resolution[:impact_ended_at] }, { "started_at" => nil } ])
    change("resolve", resolution.merge(impact_ended_at: 2.hours.ago.iso8601), 422)
    accept(change("resolve", resolution.merge(impact_ended_at: 1.minute.ago.iso8601)))
    expect(status["state"]).to eq("resolved")
    expect(status["intervals"].size).to eq(2)
  end

  it "requires activation and human completion for plans without opening an impact interval" do
    plan = Incidents::Incident.create!(title: "Drill", level: "L4", objective: "Recover",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
    Incidents::Responder.create!(incident: plan, user_id: user.id)
    allow(self).to receive(:incident).and_return(plan)
    completion = { outcome: "Success", verification: "Checked" }
    expect(status["state"]).to eq("scheduled")
    change("complete", completion, 422)
    change("activate", {})
    change("resolve", resolution, 422)
    change("mitigate", mitigation, 422)
    change("update", { level: "L1" }, 422)
    request = change("complete", completion)
    expect(status["state"]).to eq("active")
    accept(request)
    expect(status).to include("state" => "completed", "intervals" => [], "fields" => include("outcome" => "Success"))
  end

  it "invalidates resolution when fresh evidence is attached during mitigation" do
    change("mitigate", mitigation)
    pending = change("resolve", resolution)
    selection = { incident_id: incident.display_id, evidence: "New timeout" }
    post "/api/v1/app/incident_decisions/preview_attachment", params: selection, as: :json
    post "/api/v1/app/incident_decisions/attach", as: :json,
      params: selection.merge(revision: response.parsed_body.fetch("revision"), idempotency_key: "new")
    expect(response).to be_successful
    expect(Incidents::DecisionRequest.find(pending).decision.outcome).to eq("superseded")
    expect(status).to include("state" => "mitigated", "fields" => include("evidence" => "New timeout"))
  end

  it "replays scoped updates once, denying other repositories and read-only roles" do
    tools = Incidents::ChatToolSet.new
    args = { incident: incident.display_id, operation: "status" }
    result = tools.handle("update_incident", args, { chat_session: chat })
    revision = JSON.parse(result.content.first.fetch(:text)).fetch("revision")
    args.merge!(operation: "update", proposal: { summary: "Trace checked" }, evidence: "Probe 22",
      rationale: "Observed", revision: revision, idempotency_key: "trace")
    other = ChatSession.create!(user: user, repository: Factories.repository(user: user))
    expect(tools.handle("update_incident", args, { chat_session: other }).error?).to be(true)
    2.times { expect(tools.handle("update_incident", args, { chat_session: chat }).error?).to be_falsey }
    expect(Incidents::DecisionRequest.sole.decision).to have_attributes(actor_kind: "agent", outcome: "recorded")
    repo.repository_memberships.find_by!(user: user).update!(role: "read")
    expect(tools.handle("update_incident", args, { chat_session: chat }).error?).to be(true)
  end

  it "uses scoped chat provenance, deduplicates retries and never signs for the responder" do
    args = { incident: incident.display_id, operation: "resolve", proposal: resolution,
      evidence: "Probe 42", rationale: "Passing", revision: status["revision"], idempotency_key: "retry" }
    tools = Incidents::ChatToolSet.new
    2.times { expect(tools.handle("request_incident_decision", args, { chat_session: chat }).error?).to be_falsey }
    row = Incidents::DecisionRequest.sole
    expect(row.requester).to have_attributes(actor_kind: "agent", chat_session_id: chat.id)
    expect(status["state"]).to eq("active")
    expect(tools.handle("update_incident", args, { chat_session: chat }).error?).to be(true)
    Incidents::Responder.where(incident: incident, user_id: user.id).delete_all
    accept(row.id, 403)
    expect(tools.handle("request_incident_decision", args, { chat_session: chat }).error?).to be(true)
    sign_in_as(peer)
    accept(row.id)
    expect(status["state"]).to eq("resolved")
  end
end
