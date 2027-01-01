require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident evidence graphs", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:incident) do
    Incidents::Incident.create!(title: "Outage", level: "L2", impact: "Slow", lead_user_id: user.id,
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
  end
  let(:path) { "/api/v1/app/incidents/#{incident.display_id}/graphs" }
  let(:payload) do
    { audience: page.fetch("audience"), title: "Latency", caption: "**Spike**", source: "Metrics", plot: "step", unit: "ms",
      series: [ { name: "Read", unit: "ms", points: [ [ 3000, 4 ], [ 1000, 0 ], [ 2000, nil ] ] },
        { name: "Write", unit: "ms", points: [ [ 1500, 2.5 ] ] } ] }
  end

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    Incidents::Responder.create!(incident: incident, user_id: user.id)
    sign_in_as(user)
  end

  def page
    get path
    expect(response.status).to eq(200)
    response.parsed_body
  end

  def publish(**changes)
    post path, params: { payload: payload.merge(changes) }, as: :json
  end

  it "reloads separate immutable versions with attribution, sparse samples and no retained upload" do
    expect(page.fetch("graphs")).to be_empty
    expect { publish }.not_to change(ActiveStorage::Blob, :count)
    expect(response.status).to eq(200), response.body
    first = response.parsed_body.except("v")
    expect(first).to include("version" => 1, "user_id" => user.id, "change_summary" => be_present,
      "title" => "Latency", "caption" => "**Spike**", "source" => "Metrics", "plot" => "step")
    expect(first.fetch("series").map { |line| line["points"] }).to eq([ [ [ 1000, 0 ], [ 2000, nil ], [ 3000, 4 ] ], [ [ 1500, 2.5 ] ] ])
    expect { Incidents::GraphSnapshot.sole.update!(version: 2) }.to raise_error(ActiveRecord::ReadOnlyRecord)
    publish(title: "Second", plot: "line")
    expect(page.fetch("graphs")).to contain_exactly(first, include("title" => "Second"))
    expect(response.headers["Cache-Control"]).to include("no-store")
    post path.sub(/graphs$/, "timeline"), params: { operation: "redact", entry_id: first["id"], version: 0, reason: "secret" }, as: :json
    expect(response.status).to eq(200)
    expect(page.fetch("graphs").sole["title"]).to eq("Second")
    expect(Incidents::GraphSnapshot.exists?(timeline_entry_id: first["id"])).to be(false)
  end

  it "filters raw input from logs and redacts all shared labels before storage" do
    secret = "access_token=syntheticGraphSecret"
    line = payload[:series].first.merge(name: secret)
    logged = []
    capture = ->(event) { logged << event.payload.fetch(:params) }
    ActiveSupport::Notifications.subscribed(capture, "start_processing.action_controller") do
      publish(title: secret, caption: secret, source: secret, series: [ line ])
    end
    expect(response.status).to eq(200)
    expect(logged.to_json).not_to include("syntheticGraphSecret")
    expect(Incidents::GraphSnapshot.sole.snapshot.to_json).not_to include("syntheticGraphSecret")
    expect(page.to_json).not_to include("syntheticGraphSecret")
    entry = Incidents::TimelineEntry.sole
    expect(entry.body).not_to include("syntheticGraphSecret")
    post path.sub(/graphs$/, "timeline"), params: { operation: "edit", entry_id: entry.id, version: 0, body: "Changed" }, as: :json
    expect(response.status).to eq(403)
  end

  it "checks the responder's current write grant even when the readers have not changed" do
    peer = Factories.user(admin: false)
    grant = RepositoryMembership.create!(repository: repo, user: peer, role: "write")
    sign_in_as(peer)
    expect(page["writable"]).to be(false)
    Incidents::Responder.create!(incident: incident, user_id: peer.id)
    expect(page["writable"]).to be(true)
    payload
    grant.update!(role: "read")
    publish
    expect(response.status).to eq(403)
    expect(page["graphs"]).to be_empty
    expect(Incidents::TimelineEntry.where(incident: incident)).to be_empty
  end

  it "rejects malformed, duplicate, oversized and incompatible observations before publication" do
    line = payload[:series].first
    expect do
      [ { series: [] }, { series: [ line, line ] }, { sample: true }, { plot: "pie" }, { unit: "s" },
        { series: [ line.merge(points: [ [ 1, nil ] ]) ] }, { series: [ line.merge(points: [ [ 1, 0 ], [ 1, 1 ] ]) ] },
        { series: [ line.merge(points: [ [ 1, "bad" ] ]) ] }, { series: [ line.merge(points: [ [ "bad", 1 ] ]) ] },
        { series: [ line.merge(points: Array.new(2001) { |i| [ i, i ] }) ] }, { caption: "x" * 600_000 }
      ].each do |changes|
        publish(**changes)
        expect(response.status).to eq(422)
      end
    end.not_to change { [ Incidents::GraphSnapshot.count, Incidents::TimelineEntry.count, ActiveStorage::Blob.count ] }
  end

  it "rejects underflow and unsafe integers in raw JSON before recording evidence" do
    line = payload[:series].first
    raw = { payload: payload.merge(series: [ line.merge(points: [ [ 1, "VALUE" ] ]) ]) }.to_json
    expect do
      %w[1e-400 -1e-400 9007199254740993 -9007199254740992 9.007199254740992e15].each do |number|
        post path, params: raw.sub('"VALUE"', number), headers: { "CONTENT_TYPE" => "application/json" }
        expect(response.status).to eq(422), number
      end
    end.not_to change { [ Incidents::GraphSnapshot.count, Incidents::TimelineEntry.count ] }

    points = [ [ 1, 9_007_199_254_740_991 ], [ 2, 1e-300 ], [ 3, 0.0 ] ]
    publish(series: [ line.merge(points: points) ])
    expect(page.fetch("graphs").sole.fetch("series").sole.fetch("points")).to eq(points)
  end

  it "rolls back the audit entry if persistence fails after validation" do
    payload
    # Simulate a storage failure at the database boundary.
    allow(Incidents::GraphSnapshot).to receive(:create!).and_raise(ActiveRecord::RecordInvalid)
    expect { publish }.not_to change { [ Incidents::GraphSnapshot.count, Incidents::TimelineEntry.count ] }
    expect(response.status).to eq(422)
  end

  it "requires fresh audience confirmation, responder write access and an unmerged incident" do
    payload
    reader = Factories.user(admin: false)
    RepositoryMembership.create!(repository: repo, user: reader, role: "read")
    publish
    expect(response.status).to eq(409)
    sign_in_as(reader)
    expect(page["writable"]).to be(false)
    publish(audience: page["audience"])
    expect(response.status).to eq(403)
    sign_in_as(Factories.user(admin: false))
    get path
    expect(response.status).to eq(404)
    publish
    expect(response.status).to eq(404)
    sign_in_as(user)
    other = Incidents::Incident.create!(title: "Related", level: "L2", impact: "Slow", lead_user_id: user.id,
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
    incident.update!(merged_into_id: other.id)
    expect(page["writable"]).to be(false)
    publish(audience: page["audience"])
    expect(response.status).to eq(403)
    expect(Incidents::GraphSnapshot.all).to be_empty
  end
end
