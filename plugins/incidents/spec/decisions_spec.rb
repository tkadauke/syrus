require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident decisions", type: :request do
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:peer) { Factories.user(admin: false) }
  let(:plugin) { PluginRecord.find_by!(name: "incidents") }
  let(:path) { "/api/v1/app/incident_decisions" }
  let(:filing) do
    { operation: "file", idempotency_key: "outage", rationale: "Coordinate", evidence: "Check failed",
      proposal: { title: "Unavailable", level: "L1", impact: "No access", repository_ids: [ repo.id ] } }
  end
  let(:resolution) do
    { operation: "resolve", incident_id: incident.id, idempotency_key: "restore", rationale: "Fixed", evidence: "Check passed",
      proposal: { verification: "Replayed", risks: "None", impact_ended_at: 1.minute.ago.iso8601 } }
  end
  let(:incident) do
    Incidents::Incident.create!(title: "Unavailable", level: "L2", impact: "Slow",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
  end

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    plugin.update!(enabled: true)
    RepositoryMembership.create!(repository: repo, user: peer, role: "write")
    sign_in_as(user)
  end

  def propose(attrs)
    post path, params: attrs, as: :json
    expect(response).to be_successful, response.body
    response.parsed_body.fetch("decision")
  end

  def decide(row, outcome = "accepted", headers: {}, **attrs)
    post "#{path}/#{row.fetch('id')}/decide", as: :json, headers: headers,
      params: { revision: row.fetch("revision"), outcome: outcome, **attrs }
  end

  it "files once across retries, with independent proposer and operator attribution" do
    row = propose(filing)
    expect(propose(filing)["id"]).to eq(row["id"])
    post path, params: filing.merge(evidence: "different"), as: :json
    expect(response).to have_http_status(:conflict)
    expect(Incidents::Incident.count).to eq(0)
    sign_in_as(peer)
    get path
    expect(response.parsed_body.fetch("decisions").sole).to include("can_decide" => true, "repositories" => [ repo.slug ])
    2.times do
      decide(row, user_id: user.id)
      expect(response).to be_successful, response.body
    end
    expect(Incidents::Responder.sole.user_id).to eq(peer.id)
    expect(Incidents::Incident.sole.title).to eq("Unavailable")
    request = Incidents::DecisionRequest.sole
    expect(request.requester.user_id).to eq(user.id)
    expect(request.decision.user_id).to eq(peer.id)
    expect { request.decision.update!(reason: "rewrite") }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect { request.requester.delete }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect { request.destroy! }.to raise_error(ActiveRecord::ReadOnlyRecord)
  end

  it "rejects bearer and delegated signatures even for a qualifying operator and preserves Run provenance" do
    run = Factories.job_with_run(user: user, repository: repo, run_attrs: { state: "running" }).runs.first
    args = filing.except(:operation).merge(action: "file", run: run)
    row = Incidents::Decisions.propose!(**args)
    expect(Incidents::Decisions.propose!(**args)).to eq(row)
    expect(row.requester).to have_attributes(actor_kind: "agent", run_id: run.id, user_id: user.id)
    [ user.generate_api_token!, McpInvocationContext.issue_for_app_run(run) ].each do |token|
      decide(row.attributes, headers: { "Authorization" => "Bearer #{token}" })
      expect(response).to have_http_status(:forbidden)
    end
    expect(row.reload.decision).to be_nil
    expect(Incidents::Incident.count).to eq(0)
  end

  it "allows only the requester to withdraw and requires a reason for denial" do
    row = propose(filing)
    other = propose(filing.merge(idempotency_key: "second"))
    sign_in_as(peer)
    decide(row, "withdrawn")
    expect(response).to have_http_status(:forbidden)
    decide(other, "denied")
    expect(response.status).to eq(422)
    decide(other, "denied", reason: "Duplicate")
    expect(response).to be_successful
    sign_in_as(user)
    decide(row, "withdrawn")
    expect(response).to be_successful
    decide(row)
    expect(response).to have_http_status(:conflict)
    expect(Incidents::Incident.count).to eq(0)
  end

  it "checks current role, access and revision, superseding stale evidence without resolving" do
    role = Incidents::Responder.create!(user_id: peer.id, incident: incident)
    row = propose(resolution)
    sign_in_as(peer)
    decide(row, revision: "old")
    expect(response).to have_http_status(:conflict)
    role.destroy!
    decide(row)
    expect(response).to have_http_status(:forbidden)
    Incidents::Responder.create!(user_id: peer.id, incident: incident)
    incident.update!(impact: "New errors")
    decide(row)
    expect(response).to have_http_status(:conflict)
    expect(Incidents::DecisionRequest.sole.decision.outcome).to eq("superseded")
    expect(incident.decision_state).to eq("active")
    repo.repository_memberships.where(user: peer).delete_all
    get path, params: { incident_id: incident.id }
    expect(response).to have_http_status(:not_found)
  end

  it "shares a request across responders, signs the exact review, and preserves it on reopening" do
    Incidents::Responder.create!(user_id: peer.id, incident: incident)
    row = propose(resolution)
    sign_in_as(peer)
    decide(row)
    expect(response).to be_successful, response.body
    expect(incident.decision_state).to eq("resolved")
    review = propose(resolution.merge(operation: "sign_off", idempotency_key: "review",
      proposal: { review_revision: "v2", review: "Capacity exhausted", follow_up: "Add alarms" }))
    decide(review)
    expect(incident.decision_state).to eq("reviewed")
    decide(propose(resolution.merge(operation: "reopen", idempotency_key: "again", proposal: { impact: "Down" })))
    expect(incident.decision_state).to eq("active")
    get path, params: { incident_id: incident.id }
    expect(response.parsed_body.fetch("decisions").second.dig("proposal", "review_revision")).to eq("v2")
  end

  it "supersedes an older revision and retains its evidence on a replacement" do
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    first = propose(resolution)
    other = propose(resolution.merge(idempotency_key: "latest", evidence: "Retested"))
    decide(first)
    expect(response).to have_http_status(:conflict)
    expect(Incidents::DecisionRequest.find(first["id"]).decision.outcome).to eq("superseded")
    expect(Incidents::DecisionRequest.find(first["id"]).evidence).to eq("Check passed")
    decide(other)
    expect(response).to be_successful
  end

  it "requires current write access to the new repository and binds the audience shown" do
    target = Factories.repository(user: user)
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    Incidents::Responder.create!(user_id: peer.id, incident: incident)
    attrs = resolution.merge(operation: "expand_audience", proposal: { repository_id: target.id })
    row = propose(attrs)
    expect(row["proposal"]).to include("before" => 2, "after" => 2, "repository" => target.slug)
    sign_in_as(peer)
    get path, params: { incident_id: incident.id }
    expect(response.parsed_body.fetch("decisions")).to be_empty
    RepositoryMembership.create!(repository: target, user: peer, role: "read")
    decide(row)
    expect(response).to have_http_status(:forbidden)
    sign_in_as(user)
    RepositoryMembership.create!(repository: target, user: Factories.user, role: "read")
    decide(row)
    expect(response).to have_http_status(:conflict)
    expect(incident.incident_repositories.count).to eq(1)
    fresh = propose(attrs.merge(idempotency_key: "new-audience"))
    expect(fresh.dig("proposal", "after")).to eq(3)
    decide(fresh)
    expect(response).to be_successful, response.body
    expect(incident.incident_repositories.count).to eq(2)
    expect(incident.decision_state).to eq("active")
  end

  it "denies filing after a write grant is revoked or the plugin is disabled" do
    row = propose(filing)
    sign_in_as(peer)
    repo.repository_memberships.find_by!(user: peer).update!(role: "read")
    decide(row)
    expect(response).to have_http_status(:forbidden)
    sign_in_as(user)
    plugin.update!(enabled: false)
    decide(row)
    expect(response.status).to be_in([ 403, 404 ])
    expect(Incidents::Incident.count).to eq(0)
  end

  it "rolls filing back if the audit insert fails" do
    row = propose(filing)
    allow(Incidents::DecisionEvent).to receive(:create!).and_raise(ActiveRecord::RecordInvalid)
    decide(row)
    expect(response.status).to eq(422)
    expect(Incidents::Incident.count).to eq(0)
    expect(Incidents::DecisionRequest.sole.decision).to be_nil
  end
end

RSpec.describe "Concurrent incident decisions", :ci_only do
  self.use_transactional_tests = false

  it "commits only one signature when two eligible responders accept together" do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    plugin = PluginRecord.find_by!(name: "incidents")
    previous = plugin.enabled
    plugin.update!(enabled: true)
    users = Array.new(2) { Factories.user(admin: false) }
    repo = Factories.repository(user: users.first)
    RepositoryMembership.create!(repository: repo, user: users.last, role: "read")
    incident = Incidents::Incident.create!(title: "Delay", level: "L2", impact: "Slow",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
    sessions = users.map do |user|
      Incidents::Responder.create!(user_id: user.id, incident: incident)
      user.sessions.create!
    end
    row = Current.set(session: sessions.first) do
      Incidents::Decisions.propose!(action: "resolve", incident_id: incident.id, idempotency_key: SecureRandom.uuid,
        proposal: { verification: "OK", risks: "None", impact_ended_at: 1.minute.ago.iso8601 },
        rationale: "Recovered", evidence: "Passing")
    end
    outcomes = Queue.new
    writers = sessions.map do |session|
      lambda do |barrier|
        Current.set(session: session) do
          barrier.wait(:accept)
          outcomes << Incidents::Decisions.decide!(id: row.id, revision: row.revision, outcome: "accepted").outcome
        rescue Incidents::Decisions::Conflict
          outcomes << "conflict"
        end
      end
    end
    cleanup = lambda do
      Incidents::DecisionEvent.where(decision_request: row).delete_all
      Incidents::DecisionRequest.where(id: row.id).delete_all
      Incidents::Responder.where(incident: incident).delete_all
      incident.destroy!
      repo.destroy!
      users.each { |user| complete_memory_offboarding!(user) }
      plugin.update!(enabled: previous)
    end
    run_concurrent_writers(writers, cleanup:) do
      expect([ outcomes.pop, outcomes.pop ]).to contain_exactly("accepted", "conflict")
      expect(Incidents::DecisionEvent.where(decision_request: row, terminal: true).count).to eq(1)
    end
  end
end
