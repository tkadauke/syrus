require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Duplicate incident decisions", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:other) { Factories.repository(user: user) }
  let(:source) { record("Delayed builds", repo) }
  let(:target) { record("Builds unavailable", repo) }
  let(:base) { "/api/v1/app/incidents" }
  let(:decisions) { "/api/v1/app/incident_decisions" }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    sign_in_as(user)
  end

  def record(title, repository)
    incident = Incidents::Incident.create!(title: title, impact: "Slow", level: "L2",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repository) ])
    Incidents::Responder.create!(incident: incident, user_id: user.id)
    incident
  end

  def suggest(from, to, expected: 200)
    get "#{base}/#{from.display_id}"
    revision = response.parsed_body.dig("incident", "response", "revision")
    post "#{base}/#{from.display_id}/response", as: :json, params: { operation: "merge",
      proposal: { canonical: to.slug }, rationale: "Same outage", evidence: "Probe evidence",
      revision: revision, idempotency_key: "#{from.id}-#{to.id}" }
    expect(response.status).to eq(expected), response.body
    return if expected != 200

    get "#{decisions}/#{response.parsed_body.fetch('request_id')}"
    response.parsed_body.fetch("decision")
  end

  def accept(row, expected: 200, headers: {})
    post "#{decisions}/#{row.fetch('id')}/decide", as: :json, headers: headers,
      params: { outcome: "accepted", revision: row.fetch("revision") }
    expect(response.status).to eq(expected), response.body
  end

  it "previews a suggested match, signs once and keeps old names and source history" do
    old = source.slug
    source.update!(slug: "new-name")
    target
    get "#{base}/#{old}"
    expect(response.parsed_body.dig("incident", "matches").sole["display_id"]).to eq(target.display_id)
    row = suggest(source, target)
    expect(row["proposal"]).to include("canonical" => target.display_id, "different_audience" => false)
    expect(suggest(source, target)["id"]).to eq(row["id"])
    expect(source.reload.merged_into_id).to be_nil
    accept(row, expected: 403, headers: { "Authorization" => "Bearer #{user.generate_api_token!}" })
    2.times { accept(row) }
    expect(Incidents::DecisionEvent.where(terminal: true).sole.user_id).to eq(user.id)
    [ old, source.slug, source.display_id, "#{source.display_id}-#{old}" ].each do |ref|
      get "#{base}/#{ref}"
      expect(response.parsed_body).to include("redirect_to" => target.web_path)
    end
    get "#{base}/#{old}?source=1"
    expect(response.parsed_body.dig("incident", "title")).to eq(source.title)
    get "#{base}/#{target.display_id}"
    expect(response.parsed_body.dig("incident", "sources").sole["display_id"]).to eq(source.display_id)
    expect(response.parsed_body.dig("incident", "matches")).to be_empty
    [ base, "/api/v1/app/repositories/#{repo.id}/incidents" ].each do |url|
      get url
      expect(response.parsed_body["incidents"].sole["display_id"]).to eq(target.display_id)
    end
    expect(Incidents::Filing.matches(user, [ repo.id ], source.title).sole[:display_id]).to eq(target.display_id)
  end

  it "filters both ends and all decision projections independently after a cross-audience merge" do
    hidden = record("Restricted destination", other)
    reader = Factories.user(admin: false)
    outsider = Factories.user(admin: false)
    RepositoryMembership.create!(repository: repo, user: reader, role: "read")
    RepositoryMembership.create!(repository: other, user: outsider, role: "read")
    row = suggest(source, hidden)
    expect(row["proposal"]["different_audience"]).to be(true)
    accept(row)
    expect(source.reload.incident_repositories.pluck(:repository_id)).to eq([ repo.id ])
    expect(hidden.reload.incident_repositories.pluck(:repository_id)).to eq([ other.id ])
    sign_in_as(reader)
    get "#{base}/#{source.slug}"
    expect(response.parsed_body.dig("incident", "title")).to eq(source.title)
    expect(response.parsed_body.dig("incident", "canonical")).to be_nil
    get "#{decisions}?incident_id=#{source.id}"
    expect(response.parsed_body["decisions"]).to be_empty
    get "#{base}/#{source.id}/timeline"
    expect(response.parsed_body["items"]).to be_empty
    get "#{decisions}/#{row['id']}"
    expect(response).to have_http_status(:forbidden)
    sign_in_as(outsider)
    get "#{base}/#{source.slug}"
    expect(response).to have_http_status(:not_found)
    get "#{base}/#{hidden.id}"
    expect(response.parsed_body.dig("incident", "sources")).to be_empty
    expect(response.body).not_to include(source.title, "Probe evidence")
    get "#{base}/#{hidden.id}/timeline"
    expect(response.parsed_body["items"]).to be_empty
  end

  it "preserves the original signed resolution and thread without projecting either into the destination" do
    post decisions, as: :json, params: { incident_id: source.id, operation: "resolve",
      idempotency_key: "resolved", rationale: "Recovered", evidence: "Source check",
      proposal: { verification: "Passed", risks: "None", impact_ended_at: 1.minute.ago.iso8601 } }
    resolution = response.parsed_body.fetch("decision")
    accept(resolution)
    stale = suggest(source, target)
    post "#{base}/#{source.id}/timeline", as: :json, params: { operation: "comment", body: "Original report" }
    expect(response).to be_successful
    accept(stale, expected: 409)
    post decisions, as: :json, params: { incident_id: source.id, operation: "merge", proposal: { canonical_id: target.id },
      idempotency_key: "fresh", rationale: "Same outage", evidence: "Source check" }
    accept(response.parsed_body.fetch("decision"))
    get "#{decisions}?incident_id=#{source.id}"
    rows = response.parsed_body.fetch("decisions")
    expect(rows.first.dig("proposal", "canonical_title")).to eq(target.title)
    expect(rows.last.dig("decision", "outcome")).to eq("accepted")
    expect(source.reload.decision_state).to eq("resolved")
    expect(target.reload.decision_state).to eq("active")
    expect(Incidents::TimelineEntry.sole).to have_attributes(incident_id: source.id, body: "Original report", user_id: user.id)
    expect(Incidents::ResponseHistory.new(target).payload[:fields]).to be_empty
  end

  it "keeps a hidden alternative pending until a human confirms a merge" do
    responder = Factories.user(admin: false)
    RepositoryMembership.create!(repository: repo, user: responder, role: "write")
    [ source, target ].each { |record| Incidents::Responder.create!(incident: record, user_id: responder.id) }
    hidden = record("Restricted destination", other)
    alternative = suggest(source, hidden)
    previous = suggest(source, target)

    sign_in_as(responder)
    get "#{decisions}/#{alternative.fetch('id')}"
    expect(response).to have_http_status(:forbidden)
    replacement = suggest(source, target)
    expect(Incidents::DecisionRequest.find(previous.fetch("id")).decision.outcome).to eq("superseded")
    pending = Incidents::DecisionRequest.find(alternative.fetch("id"))
    expect(pending.decision).to be_nil

    accept(replacement)
    expect(pending.reload.decision.outcome).to eq("superseded")
    expect(source.reload.merged_into_id).to eq(target.id)
  end

  it "rechecks both roles and supersedes the preview if the destination changes" do
    row = suggest(source, target)
    Incidents::Responder.where(incident: target).delete_all
    accept(row, expected: 403)
    Incidents::Responder.create!(incident: target, user_id: user.id)
    target.update!(impact: "Recovered")
    accept(row, expected: 409)
    expect(Incidents::DecisionRequest.find(row["id"]).decision.outcome).to eq("superseded")
    expect(source.reload.merged_into_id).to be_nil
  end

  it "lets scoped agents suggest but never sign or reference an unattached destination" do
    chat = ChatSession.create!(user: user, repository: repo)
    tools = Incidents::ChatToolSet.new
    hidden = record("Another repo", other)
    get "#{base}/#{source.id}"
    args = { incident: source.display_id, operation: "merge", proposal: { canonical: hidden.display_id },
      evidence: "Delayed builds", rationale: "Same impact", revision: response.parsed_body.dig("incident", "response", "revision"),
      idempotency_key: "agent-suggestion" }
    expect(tools.handle("request_incident_decision", args, { chat_session: chat }).error?).to be(true)
    args[:proposal] = { canonical: target.display_id }
    2.times { expect(tools.handle("request_incident_decision", args, { chat_session: chat }).error?).to be_falsey }
    row = Incidents::DecisionRequest.sole
    expect(row.requester).to have_attributes(actor_kind: "agent", chat_session_id: chat.id)
    expect(row.decision).to be_nil
    expect(source.reload.merged_into_id).to be_nil
    accept(row.attributes)
    expect(row.reload.decision).to have_attributes(actor_kind: "human", user_id: user.id)
  end

  it "resolves long merge chains in one query and stops on cycles" do
    chain = [ source, *Array.new(12) { |i| record("Report #{i}", repo) }, target ]
    chain.each_cons(2) { |from, to| from.update!(merged_into_id: to.id) }
    policy = Incidents::Policy.new(user)
    queries = []
    capture = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(/FROM .?incidents\b/i) }
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      expect(policy.canonical_for(source)).to eq(target)
    end
    expect(queries.size).to eq(1)

    target.update!(merged_into_id: source.id)
    expect(policy.canonical_for(source)).to be_nil
  end

  it "keeps both detail and preview on the source when a hidden hop leads to a readable destination" do
    hidden = record("Restricted intermediate", other)
    accept(suggest(source, hidden))
    accept(suggest(hidden, target))
    reader = Factories.user(admin: false)
    RepositoryMembership.create!(repository: repo, user: reader, role: "read")
    sign_in_as(reader)

    [ "", "/preview" ].each do |suffix|
      get "#{base}/#{source.slug}#{suffix}"
      expect(response.parsed_body.dig("incident", "display_id")).to eq(source.display_id)
      expect(response.parsed_body.dig("incident", "canonical")).to be_nil
      expect(response.body).not_to include(hidden.title, target.title)
    end
  end

  it "rejects self merges and stale reverse requests, and follows subsequent merges" do
    suggest(source, source, expected: 422)
    reverse = suggest(target, source)
    accept(suggest(source, target))
    accept(reverse, expected: 409)
    third = record("Third", repo)
    accept(suggest(target, third))
    get "#{base}/#{source.slug}"
    expect(response.parsed_body).to include("redirect_to" => third.web_path)
  end
end
