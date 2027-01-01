require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident writes with a per-user API token", type: :request do
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:headers) { { "Authorization" => "Bearer #{user.generate_api_token!}" } }
  let(:decisions) { "/api/v1/app/incident_decisions" }
  let(:incident) do
    Incidents::Incident.create!(title: "Outage", level: "L2", impact: "Slow",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
  end
  let(:path) { "/api/v1/app/incidents/#{incident.display_id}" }
  let(:details) { { rationale: "Observed change", evidence: "Probe failed", idempotency_key: SecureRandom.uuid } }
  let(:filing) { details.merge(operation: "file", proposal: { title: "Timeouts", level: "L2", impact: "Slow", repository_ids: [ repo.id ] }) }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
  end

  def write(url, params)
    post url, params: params, headers: headers, as: :json
    expect(response).to be_successful, response.body
    response.parsed_body
  end

  it "leaves previewed filings pending for a browser signature" do
    revision = write("#{decisions}/preview", filing).fetch("revision")
    result = write("#{decisions}/file", filing.merge(revision: revision))
    expect(result.fetch("event")).to include("actor_kind" => "api_token", "user_id" => user.id, "outcome" => "requested")
    request = Incidents::DecisionRequest.pending.find(result.fetch("request_id"))
    expect(Incidents::Incident.exists?).to be(false)
    sign_in_as(user)
    post "#{decisions}/#{request.id}/decide", params: { revision: request.revision, outcome: "accepted" }, as: :json
    expect(response).to be_successful
    expect(request.reload.decision).to have_attributes(actor_kind: "human", outcome: "accepted")
    expect(Incidents::Incident.sole.title).to eq("Timeouts")
  end

  it "cannot sign its own proposal even with a browser cookie, but can withdraw it" do
    sign_in_as(user)
    row = write(decisions, filing).fetch("decision")
    expect(row).to include("can_decide" => false, "can_withdraw" => true)
    request = Incidents::DecisionRequest.find(row.fetch("id"))
    expect(request.requester).to have_attributes(actor_kind: "api_token", user_id: user.id)
    url = "#{decisions}/#{request.id}/decide"
    %w[accepted denied].each do |outcome|
      post url, params: { revision: request.revision, outcome: outcome, reason: "Checked" }, headers: headers, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(request.reload.decision).to be_nil
    end
    write(url, revision: request.revision, outcome: "withdrawn")
    expect(request.reload.decision).to have_attributes(actor_kind: "api_token", outcome: "withdrawn")
  end

  it "keeps another requester's filing pending even for a token with repository access" do
    peer = Factories.user(admin: false)
    RepositoryMembership.create!(repository: repo, user: peer, role: "write")
    sign_in_as(peer)
    post decisions, params: filing, as: :json
    request = Incidents::DecisionRequest.pending.sole
    post "#{decisions}/#{request.id}/decide", params: { revision: request.revision, outcome: "withdrawn" }, headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
    post "#{decisions}/file", params: filing.merge(replaces_id: request.id, replaces_revision: request.revision,
      revision: request.revision), headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(request.reload.decision).to be_nil
  end

  it "records responder participation and timeline events under the token owner" do
    write("#{path}/participants", operation: "join")
    expect(Incidents::ParticipationEvent.sole).to have_attributes(actor_kind: "api_token", user_id: user.id)
    write("#{path}/timeline", operation: "event", body: "Rollback started")
    expect(Incidents::TimelineEntry.sole).to have_attributes(actor_kind: "api_token", user_id: user.id, event: true)
  end

  it "attributes both the evidence request and attachment" do
    attrs = { incident_id: incident.display_id, evidence: "Failed check" }
    revision = write("#{decisions}/preview_attachment", attrs).fetch("revision")
    write("#{decisions}/attach", attrs.merge(revision: revision, idempotency_key: "excerpt"))
    row = Incidents::DecisionRequest.sole
    expect(row.requester).to have_attributes(actor_kind: "api_token", user_id: user.id)
    expect(row.decision).to have_attributes(actor_kind: "api_token", outcome: "attached", result_incident_id: incident.id)
  end

  {
    "update" => { impact: "One region slow" },
    "mitigate" => { intervention: "Rollback", impact: "One region slow" },
    "resolve" => { verification: "Replayed", risks: "None", impact_ended_at: 1.minute.ago.iso8601 }
  }.each do |operation, proposal|
    it "records the token actor for #{operation} and only applies ordinary updates immediately" do
      Incidents::Responder.create!(incident: incident, user_id: user.id)
      get path, headers: headers
      status = response.parsed_body.fetch("incident").fetch("response")
      expect(status.fetch("responding")).to be(true)
      result = write("#{path}/response", details.merge(operation: operation, proposal: proposal, revision: status.fetch("revision")))
      row = Incidents::DecisionRequest.find(result.fetch("request_id"))
      expect(row.requester).to have_attributes(actor_kind: "api_token", user_id: user.id)
      if operation == "update"
        expect(row.decision).to have_attributes(actor_kind: "api_token", outcome: "recorded")
        expect(incident.reload.impact).to eq(proposal[:impact])
      else
        expect(row.decision).to be_nil
        expect(incident.reload.decision_state).to eq("active")
        expect(Incidents::Notice.exists?(decision_request: row, topic: "approval")).to be(true)
        sign_in_as(user)
        post "#{decisions}/#{row.id}/decide", params: { revision: row.revision, outcome: "accepted" }, as: :json
        expect(response).to be_successful, response.body
        expect(incident.reload.decision_state).to eq(operation == "mitigate" ? "mitigated" : "resolved")
      end
    end
  end

  it "refuses inaccessible repositories and delegated filing requests" do
    outsider = Factories.user(admin: false)
    run = Factories.job_with_run(user: user, repository: repo, run_attrs: { state: "running" }).runs.first
    [ outsider.generate_api_token!, McpInvocationContext.issue_for_app_run(run) ].each do |token|
      post decisions, params: filing, headers: { "Authorization" => "Bearer #{token}" }, as: :json
      expect(response).to have_http_status(:forbidden)
    end
    expect(Incidents::DecisionRequest.exists?).to be(false)
  end

  it "refuses responder-only events and group chat confirmations" do
    post "#{path}/timeline", params: { operation: "event", body: "Rollback" }, headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
    Incidents::Responder.create!(incident: incident, user_id: user.id)
    post "#{path}/chat/promote", params: { confirmed: true }, headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
  end
end
