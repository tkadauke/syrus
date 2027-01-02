require "rails_helper"

RSpec.describe "Incident actions", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:peer) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user:) }
  let(:incident) { create_record(repo) }
  let(:plugin) { PluginRecord.find_by!(name: "incidents") }
  let(:path) { "/api/v1/app/incidents/#{incident.display_id}" }

  def create_record(repository)
    Incidents::Incident.create!(title: "Slow builds", level: "L3", impact: "Queue delays",
      incident_repositories: [ Incidents::IncidentRepository.new(repository:) ])
  end

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    plugin.update!(enabled: true)
    Incidents::Responder.create!(incident:, user_id: user.id)
    sign_in_as(user)
  end

  def read(operation = "discover", actor: user, **params)
    body = { provider: "incidents.response", route: "/incidents", account: actor.id, selection: [] }
    post "/api/v1/app/actions/#{operation}", params: body.merge(params), as: :json
    expect(response).to be_successful, response.body
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  def current
    get path
    { type: "incident", id: incident.display_id, revision: response.parsed_body.fetch("incident").fetch("action_revision") }
  end

  it "scopes explicit choices, enforces lifecycle and rejects superseded current records" do
    create_record(Factories.repository(user: admin))
    target = current
    expect(read("lookup", command: "link", query: "slow")).to contain_exactly(include(target.stringify_keys))
    rows = read(current: target).index_by { |row| row["key"] }
    expect(rows.keys).to include(*%w[file related link followUp connect upload post manage attach propose preferences copyId copyLink resolve])
    expect(rows.keys).not_to include("unlink", "message", "download", "promote", "respond", "reviewDecision")
    expect(rows.dig("draft", "disabled")).to be_present
    incident.touch
    expect(read(current: target).pluck("key")).to contain_exactly("file", "related")
    plugin.update!(enabled: false)
    post "/api/v1/app/actions/discover", params: { provider: "incidents.response", account: user.id, route: "/", selection: [] }, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "requires a selected visible link and drops it on retirement" do
    post "#{path}/work", params: { target_type: "repository", target_ref: repo.id.to_s, relationship: "affected" }, as: :json
    id = response.parsed_body.fetch("id")
    target = current
    focus = { type: "incidentLink", id: id.to_s, revision: target[:revision] }
    expect(read(current: target, focus:).pluck("key")).to include("unlink")
    expect(read(current: target, focus: focus.merge(id: "0")).pluck("key")).not_to include("unlink")
    post "#{path}/work/unlink", params: { link_id: id }, as: :json
    expect(response).to be_successful
    expect(read(current: current, focus:).pluck("key")).not_to include("unlink")
  end

  it "publishes only a linked human message and keeps the exact attribution on confirmation" do
    group = ChatSession.create!(user:, repository: repo, conversation_kind: "group")
    group.chat_participants.create!(user: peer, role: "member")
    post "/api/v1/app/chats/#{group.id}/message", params: { chat_message: { text: "Probe failed" } }
    message = group.messages.last
    post "#{path}/chat", params: { group_id: group.id, idempotency_key: "connect" }, as: :json
    expect(response).to be_successful
    post "#{path}/chat/preview", params: { message_id: message.id }, as: :json
    preview = response.parsed_body
    focus = { type: "incidentMessage", id: "#{incident.display_id}:#{message.id}", revision: preview.fetch("revision") }
    expect(read(focus:).pluck("key")).to include("message", "promote")
    expect(read(current: current).pluck("key")).not_to include("connect")
    post "#{path}/chat/promote", params: { message_id: message.id, revision: focus[:revision], confirmed: true }, as: :json
    entry = Incidents::TimelineEntry.find(response.parsed_body.fetch("entry_id"))
    expect(entry.body).to eq(preview.fetch("body"))
    expect(entry.promotion_revision).to eq(focus[:revision])
    message.soft_delete_by!(user)
    expect(read(focus:).pluck("key")).not_to include("message")
  end

  it "keeps resolution and sign-off pending until a reviewer decides on each exact revision" do
    get path
    revision = response.parsed_body.dig("incident", "response", "revision")
    proposal = { verification: "Replayed", risks: "None", impact_ended_at: 1.hour.ago.iso8601 }
    fields = { rationale: "Recovered", evidence: "Canary" }
    post "#{path}/response", params: fields.merge(operation: "resolve", proposal:, revision:, idempotency_key: SecureRandom.uuid), as: :json
    id = response.parsed_body.fetch("request_id")
    expect(incident.decision_state).to eq("active")
    expect(read(current: current).pluck("key")).to include("reviewDecision")
    accept(id)
    expect(incident.decision_state).to eq("resolved")
    rows = read(current: current).index_by { |row| row["key"] }
    expect(rows.fetch("draft")["disabled"]).to be_nil
    expect(rows.fetch("resolve")["disabled"]).to be_present
    expect(rows.fetch("request")["disabled"]).to be_present
    post "#{path}/work/disposition", params: { disposition: "no_action", rationale: "Repaired" }, as: :json
    decision = response.parsed_body.fetch("id")
    get "#{path}/review"
    attrs = fields.merge(revision: response.parsed_body.fetch("revision"), idempotency_key: SecureRandom.uuid)
    previous = current
    post "#{path}/review", params: { payload: attrs.merge(fields: { lesson: "Keep a probe" }) }, as: :json
    draft = response.parsed_body.fetch("request_id")
    expect(read(current: previous).pluck("key")).not_to include("request")
    expect(read(current: current)).to include(include("key" => "request", "disabled" => nil))
    get "#{path}/review"
    attrs = fields.merge(revision: response.parsed_body.fetch("revision"), idempotency_key: SecureRandom.uuid)
    post "#{path}/review/request", params: { payload: attrs.merge(review_revision: draft, follow_up_id: decision) }, as: :json
    request = response.parsed_body.fetch("request_id")
    expect(incident.decision_state).to eq("resolved")
    accept(request)
    expect(incident.decision_state).to eq("reviewed")
    expect(read("lookup", command: "resolve", query: incident.display_id)).to be_empty
  end

  def accept(id)
    endpoint = "/api/v1/app/incident_decisions/#{id}"
    get endpoint
    revision = response.parsed_body.dig("decision", "revision")
    post "#{endpoint}/decide", params: { revision:, outcome: "accepted" }, as: :json
    expect(response).to be_successful, response.body
  end

  it "offers a download only while the uploaded evidence is readable" do
    bytes = "Latency at 10:00"
    file = Rack::Test::UploadedFile.new(StringIO.new(bytes), "text/plain", true, original_filename: "timings.txt")
    post "#{path}/media", params: { payload: file, body: "Response times", idempotency_key: "upload" }
    media = response.parsed_body
    expect(read(current: current).pluck("key")).to include("download")
    get "#{path}/media/#{media.fetch('media_id')}"
    expect(response.body).to eq(bytes)
    post "#{path}/timeline", params: { operation: "redact", entry_id: media.fetch("entry_id"), version: 0, reason: "personal" }, as: :json
    expect(response).to be_successful
    expect(read(current: current).pluck("key")).not_to include("download")
  end

  it "ranks readable reports without creating a filing" do
    create_record(Factories.repository(user: admin))
    post "/api/v1/app/incident_actions/related", params: { query: "delays" }, as: :json
    expect(response.parsed_body["incidents"]).to contain_exactly(include("display_id" => incident.display_id, "active_report" => true))
  end

  it "accepts only the addressed reader's exact unanswered request and grants no repository access" do
    RepositoryMembership.create!(repository: repo, user: peer, role: "read")
    post "#{path}/invitations", params: { user_id: peer.id }, as: :json
    expect(response).to be_successful
    sign_in_as(peer)
    post "#{path}/invitations", params: { user_id: user.id }, as: :json
    expect(response).to have_http_status(:forbidden)
    get "#{path}/participants"
    invitation = response.parsed_body.fetch("invitation")
    keys = read(current: current, actor: peer).pluck("key")
    expect(keys).to include("respond")
    expect(keys).not_to include("manage", "attach", "resolve", "file")
    post "#{path}/invitations", params: { request_id: invitation["id"], accept: false }, as: :json
    expect(response).to be_successful
    expect(read(current: current, actor: peer).pluck("key")).not_to include("respond")
    sign_in_as(user)
    post "#{path}/invitations", params: { user_id: peer.id }, as: :json
    sign_in_as(peer)
    post "#{path}/invitations", params: { request_id: invitation["id"], accept: true }, as: :json
    expect(response).to have_http_status(:conflict)
    get "#{path}/participants"
    post "#{path}/invitations", params: { request_id: response.parsed_body.dig("invitation", "id"), accept: true }, as: :json
    expect(response).to be_successful
    expect(Incidents::Responder.exists?(incident:, user_id: peer.id)).to be(true)
    expect(read(current: current, actor: peer).pluck("key")).to include("manage")
    expect(Repository.writable_by(peer).exists?(id: repo.id)).to be(false)
  end
end
