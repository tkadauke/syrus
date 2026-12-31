require "rails_helper"

RSpec.describe "Incident dashboards", type: :request do
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:other) { Factories.repository(user: user) }
  let(:start) { Time.utc(2025, 1, 31, 12) }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    sign_in_as(user)
  end

  def record(repository = repo, **attrs)
    incident = Incidents::Incident.create!(title: "Slow builds", level: "L2", impact: "Queue",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repository) ], **attrs)
    Incidents::Responder.create!(incident: incident, user_id: user.id)
    incident
  end

  def report(repository = nil, **params)
    prefix = "repositories/#{repository.id}/" if repository
    get "/api/v1/app/#{prefix}incidents", params: { report: "1", **params }
    expect(response).to be_successful, response.body
    response.parsed_body
  end

  def change(record, action, approve: true, **proposal)
    post "/api/v1/app/incidents/#{record.id}/response", as: :json, params: {
      revision: Incidents::ResponseHistory.new(record.reload).payload[:revision], operation: action,
      proposal: proposal, rationale: "Observed", evidence: "Trace", idempotency_key: SecureRandom.uuid
    }
    expect(response).to be_successful, response.body
    row = Incidents::DecisionRequest.find(response.parsed_body.fetch("request_id"))
    return if row.decision || !approve

    post "/api/v1/app/incident_decisions/#{row.id}/decide", as: :json, params: { revision: row.revision, outcome: "accepted" }
    expect(response).to be_successful, response.body
  end

  def resolve(record, time, approve: true)
    change(record, "resolve", impact_ended_at: time.iso8601, verification: "Passed", risks: "None", approve: approve)
  end

  def link(record, type, ref, relationship)
    post "/api/v1/app/incidents/#{record.id}/work", as: :json,
      params: { target_type: type, target_ref: ref.to_s, relationship: relationship }
    expect(response).to be_successful, response.body
    response.parsed_body.fetch("id")
  end

  it "unions overlapping confirmed episodes, keeps gaps and separates planned work and merged sources" do
    drill = record(level: "L4", objective: "Practice")
    outage = record(intake: { started_at: start.iso8601, detected_at: (start + 60).iso8601 })
    link(outage, "incident", drill.id, "occurred_during")
    change(outage, "mitigate", intervention: "Retry", impact: "Delayed", mitigated_at: (start + 90).iso8601)
    resolve(outage, start + 300)
    change(outage, "reopen", impact: "Again", started_at: (start + 1.day).iso8601, detected_at: (start + 1.day + 20).iso8601)
    resolve(outage, start + 1.day + 120, approve: false)
    expect(report.fetch("counts")).to include("active" => 1, "approvals" => 1, "reviews" => 0, "planned" => 1)
    expect(report(mine: 1, group: "approvals").fetch("rows").sole).to include("action" => "resolve", "state" => "active")
    expect(report.dig("impact", "total")).to include("impact" => 300, "recovery" => { "seconds" => 300, "unknown" => 1 })
    resolve(outage, start + 1.day + 120)
    overlap = record(intake: { started_at: (start + 180).iso8601 })
    link(overlap, "incident", outage.id, "recurred_from")
    resolve(overlap, start + 420)
    duplicate = record(intake: { started_at: (start - 500).iso8601 })
    resolve(duplicate, start)
    change(duplicate, "merge", canonical: outage.display_id)
    data = report(repo, group: "reviews")
    expect(data.fetch("rows").pluck("display_id")).to contain_exactly(outage.display_id, overlap.display_id)
    expect(data.dig("impact", "total")).to include("incidents" => 2, "episodes" => 3, "recurrences" => 1,
      "impact" => 540, "detection" => { "seconds" => 40, "unknown" => 1 },
      "mitigation" => { "seconds" => 90, "unknown" => 2 }, "recovery" => { "seconds" => 220, "unknown" => 0 })
    expect(data.dig("impact", "months").to_h { |row| row.values_at("name", "impact") }).to eq("2025-01" => 420, "2025-02" => 120)
  end

  it "counts only distinct recurrence targets reachable through readable merges" do
    prior = record
    intermediate = record(other)
    current = record
    later = record
    link(current, "incident", prior.id, "recurred_from")
    link(later, "incident", prior.id, "recurred_from")
    query = Filters::QueryParam.encode(and: [ { field: "recurring", op: "is", value: "true" } ])
    expect(report(repo).dig("impact", "total", "recurrences")).to eq(2)

    change(prior, "merge", canonical: intermediate.display_id)
    change(intermediate, "merge", canonical: current.display_id)
    expect(report(repo).dig("impact", "total", "recurrences")).to eq(1)
    expect(report(repo, q: query).fetch("rows").pluck("display_id")).to contain_exactly(later.display_id)

    RepositoryMembership.where(repository: other, user: user).destroy_all
    expect(report(repo).dig("impact", "total", "recurrences")).to eq(0)
    expect(report(repo, q: query).fetch("rows")).to be_empty
  end

  it "applies compound filters and access before counting areas, recurrence and unassigned Jobs" do
    visible = record
    prior = record(other)
    link(visible, "incident", prior.id, "recurred_from")
    link(visible, "component", "#{other.id}:Private", "affected")
    link(visible, "path", "#{repo.id}:src/queue", "affected")
    link(visible, "job", Factories.job_record(repository: other).id, "prevents")
    expect(report(repo).fetch("counts")).to include("unassigned" => 1, "outstanding" => 1)
    RepositoryMembership.where(repository: other, user: user).destroy_all
    record(level: "L3")
    query = Filters::QueryParam.encode(and: [ { field: "level", op: "is", value: "L2" },
      { not: { field: "recurring", op: "is", value: "true" } } ])
    data = report(q: query)
    expect(data.fetch("counts")).to include("active" => 1, "unassigned" => 0, "outstanding" => 0)
    expect(data.dig("impact", "areas").pluck("name")).to contain_exactly(repo.slug, "#{repo.slug} · src/queue")
    expect(data.dig("impact", "total")).to include("impact" => nil, "recurrences" => 0, "episodes" => 1)
    get "/api/v1/app/repositories/#{other.id}/incidents", params: { report: "1" }
    expect(response).to have_http_status(:not_found)
  end

  it "counts all matching incidents before paging and keeps unconfirmed times unknown" do
    records = 26.times.map { |i| record(title: "Queue delay #{i}", intake: { impact_ended_at: start.iso8601 }) }
    first = report
    second = report(page: 2)
    expect(first.fetch("counts")).to include("active" => records.size)
    expect(second.fetch("impact")).to eq(first.fetch("impact"))
    expect(second.dig("impact", "total", "recovery")).to eq("seconds" => nil, "unknown" => records.size)
    expect(second.fetch("rows")).not_to be_empty
    expect((first.fetch("rows") + second.fetch("rows")).pluck("display_id")).to match_array(records.map(&:display_id))
  end

  it "keeps cancelled work outstanding for its owner until a risk decision" do
    incident = record
    fix = Factories.job_record(repository: repo)
    id = link(incident, "job", fix.id, "prevents")
    path = "/api/v1/app/incidents/#{incident.id}/work/disposition"
    post path, as: :json, params: { link_id: id, disposition: "track", owner_user_id: user.id, due_on: "2025-01-01" }
    expect(response).to be_successful
    fix.update_columns(state: "closed", closure_reason: "cancelled")
    Incidents::Responder.where(incident: record(other)).destroy_all
    data = report(mine: 1, group: "cancelled")
    expect(data.fetch("rows").sole).to include("job_id" => fix.id, "status" => "cancelled")
    expect(data.fetch("counts")).to include("overdue" => 1, "outstanding" => 1, "active" => 1)
    post path, as: :json, params: { link_id: id, disposition: "accepted_risk", rationale: "Limited exposure" }
    expect(response).to be_successful
    expect(report(mine: 1).fetch("counts")).to include("overdue" => 0, "cancelled" => 0, "accepted_risk" => 1)
  end
end
