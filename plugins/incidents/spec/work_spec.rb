require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident work", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:other) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(repository: other, issue_title: "Restricted fix") }
  let(:incident) { record(repo) }
  let(:path) { "/api/v1/app/incidents/#{incident.id}/work" }
  let(:source) { { target_type: "job", target_ref: job.id.to_s } }
  let(:cause) { source.merge(relationship: "primary", certainty: "suspected", rationale: "Trace") }

  def record(repository)
    Incidents::Incident.create!(title: "Unavailable service", level: "L2", impact: "Slow",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repository) ])
  end

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    Incidents::Responder.create!(incident: incident, user_id: user.id)
    sign_in_as(user)
  end

  def link(fields, status = 200)
    post path, params: fields, as: :json
    expect(response.status).to eq(status), response.body
    response.parsed_body["id"]
  end

  it "filters rejected URLs and accepted rationale before Rails logs link parameters" do
    logged = []
    capture = ->(event) { logged << event.payload.fetch(:params) }
    ActiveSupport::Notifications.subscribed(capture, "start_processing.action_controller") do
      link({ target_type: "url", target_ref: "https://logs.example/?access_token=syntheticUrl", relationship: "evidence" }, 404)
      link(cause.merge(rationale: "Trace access_token=syntheticTrace"))
    end

    expect(logged.pluck("target_type")).to include("url", "job")
    expect(logged.pluck("target_ref")).to all(eq("[FILTERED]"))
    expect(logged.pluck("rationale").compact).to include("[FILTERED]")
    expect(logged.to_json).not_to include("access_token")
    expect(Incidents::WorkLink.sole.rationale).to match(/\ATrace access_token=\[redacted\]\z/i)
  end

  it "keeps a single primary, distinct contributing and investigating work and attributed removals" do
    id = link(cause)
    expect(link(cause)).to eq(id)
    link(cause.merge(certainty: "confirmed"), 409)
    link(source.merge(relationship: "introduced"), 422)
    link(source.merge(relationship: "investigated"))
    link(cause.merge(relationship: "introduced", certainty: "confirmed"))
    get path
    expect(response.parsed_body["links"].pluck("certainty")).to contain_exactly("suspected", nil, "confirmed")
    get "/api/v1/app/incident_backlinks", params: source
    expect(response.body).to include(incident.display_id)
    post "#{path}/unlink", params: { link_id: id }, as: :json
    expect(Incidents::WorkLink.find(id).removed_by).to include("user_id" => user.id)
    expect(Incidents::WorkLink.active.count).to eq(2)
  end

  it "retires a deleted primary with attribution but never replaces an inaccessible Job" do
    original = link(cause)
    replacement = Factories.job_record(repository: repo)
    attrs = cause.merge(target_ref: replacement.id.to_s)
    reader = Factories.user(admin: false)
    RepositoryMembership.create!(repository: repo, user: reader, role: "read")
    Incidents::Responder.create!(incident: incident, user_id: reader.id)
    sign_in_as(reader)
    get path
    expect(response.parsed_body.fetch("links")).to be_empty
    link(attrs, 409)
    expect(Incidents::WorkLink.active.sole.id).to eq(original)

    job.destroy!
    get path
    expect(response.parsed_body.fetch("links")).to be_empty
    link(attrs)
    expect(Incidents::WorkLink.active.sole.target_ref).to eq(replacement.id.to_s)
    retired = Incidents::WorkLink.find(original)
    expect(retired.author["user_id"]).to eq(user.id)
    expect(retired.removed_by["user_id"]).to eq(reader.id)
    expect(retired.removed_at).to be_present
  end

  it "groups execution backlinks by authorized target and excludes other repositories" do
    visible = Factories.job_with_run(repository: repo)
    hidden = Factories.job_with_run(repository: other, issue_number: 73)
    runs = [ visible, hidden ].map { |item| item.runs.sole.id.to_s }
    runs.each { |ref| link(target_type: "run", target_ref: ref, relationship: "evidence") }
    reader = Factories.user(admin: false)
    RepositoryMembership.create!(repository: repo, user: reader, role: "read")
    sign_in_as(reader)
    get "/api/v1/app/incident_backlinks", params: { target_type: "run", target_refs: runs.join(",") }
    results = response.parsed_body.fetch("targets")
    expect(results.keys).to eq([ runs.first ])
    expect(results.fetch(runs.first).fetch("links").sole.fetch("label")).to include(incident.display_id)
  end

  it "reads multiple Job targets with one scoped query" do
    link(cause)
    link(source.merge(target_ref: Factories.job_record(repository: repo).id.to_s, relationship: "fixed"))
    reads = []
    capture = ->(event) { reads << event.payload[:sql] if event.payload[:sql].match?(/FROM ["`]?jobs["`]?\s/i) }
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { get path }
    expect(response.parsed_body.fetch("links").size).to eq(2)
    expect(reads.size).to eq(1)
  end

  it "omits private and missing resources including rationale and refuses nonresponders" do
    link(cause)
    reader = Factories.user(admin: false)
    RepositoryMembership.create!(repository: repo, user: reader, role: "read")
    sign_in_as(reader)
    get path
    expect(response.parsed_body.fetch("links")).to be_empty
    link(cause, 403)
    get "/api/v1/app/incident_backlinks", params: source
    expect(response.status).to eq(404)
    sign_in_as(user)
    link(source.merge(target_ref: "999999999", relationship: "fixed"), 404)
    link(source.merge(target_type: "url", target_ref: "javascript:alert(1)", relationship: "evidence"), 404)
  end

  it "checks both ends of a recurrence and restricts planned relationships" do
    previous = record(other)
    attrs = { target_type: "incident", target_ref: previous.id.to_s }
    link(attrs.merge(relationship: "occurred_during"), 422)
    link(attrs.merge(relationship: "recurred_from"))
    get "/api/v1/app/incidents/#{previous.id}/work"
    expect(response.parsed_body["incoming"].sole["display_id"]).to eq(incident.display_id)
    reader = Factories.user(admin: false)
    RepositoryMembership.create!(repository: other, user: reader, role: "read")
    sign_in_as(reader)
    get "/api/v1/app/incidents/#{previous.id}/work"
    expect(response.parsed_body["incoming"]).to be_empty
  end

  it "binds a filing preview to the Job and rechecks the target before creating either record" do
    draft = { from: "job", ref: job.id.to_s, evidence: "Observed", rationale: "Coordinate", idempotency_key: "filing",
      proposal: { title: "Errors", level: "L2", impact: "Timeout", repository_ids: [ repo.id ] } }
    base = "/api/v1/app/incident_decisions"
    post "#{base}/preview", params: draft, as: :json
    draft[:revision] = response.parsed_body.fetch("revision")
    post "#{base}/file", params: draft.merge(ref: "99999999"), as: :json
    expect(response.status).to eq(404)
    2.times do
      post "#{base}/file", params: draft, as: :json
      expect(response.status).to eq(200), response.body
    end
    row = Incidents::WorkLink.sole
    expect(row.target_ref).to eq(job.id.to_s)
    post "/api/v1/app/incidents/#{row.incident_id}/work/unlink", params: { link_id: row.id }, as: :json
    post "#{base}/file", params: draft, as: :json
    expect(response.status).to eq(200)
    expect(Incidents::WorkLink.active).to be_empty
  end

  it "shows only accessible backlinks for the same repository path and hides them after removal" do
    attrs = { target_type: "path", target_ref: "#{repo.id}:app/a b.rb", relationship: "affected" }
    first = link(attrs)
    related = record(other)
    Incidents::Responder.create!(incident: related, user_id: user.id)
    post "/api/v1/app/incidents/#{related.id}/work", params: attrs, as: :json
    expect(response.status).to eq(200)
    second = response.parsed_body["id"]
    get path, params: { link_id: first }
    expect(response.parsed_body.fetch("incoming").sole["display_id"]).to eq(related.display_id)
    post "/api/v1/app/incidents/#{related.id}/work/unlink", params: { link_id: second }, as: :json
    get path, params: { link_id: first }
    expect(response.parsed_body.fetch("incoming")).to be_empty
    get path
    expect(response.parsed_body.fetch("links").sole.dig("target", "path")).to end_with("/blob/HEAD/app/a%20b.rb")
  end

  it "preserves an exercise and links the separately filed impact" do
    plan = Incidents::Incident.create!(title: "Drill", level: "L4", objective: "Exercise rollback",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
    link(target_type: "incident", target_ref: plan.id.to_s, relationship: "occurred_during")
    get "/api/v1/app/incidents/#{plan.id}/work"
    expect(response.parsed_body.fetch("incoming").sole["relationship"]).to eq("occurred_during")
    expect(plan.reload.decision_state).to eq("scheduled")
    expect(incident.reload.decision_state).to eq("active")
  end

  it "limits agent projections and writes to delegated targets" do
    link(cause)
    chat = ChatSession.create!(user: user, repository: repo)
    tools = Incidents::ChatToolSet.new
    args = { incident: incident.display_id }
    result = tools.handle("list_incident_links", args, chat_session: chat)
    expect(JSON.parse(result.content.first.fetch(:text)).fetch("links")).to be_empty
    expect(tools.handle("link_incident_resource", args.merge(cause), chat_session: chat)).to be_error
  end
end
