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

  def proposal(record, action, fields, preview: nil)
    request = Incidents::DecisionRequest.create!(incident: record, action:, proposal: fields, audience_preview: preview,
      revision: SecureRandom.hex, idempotency_key: SecureRandom.uuid, rationale: "Recovery", evidence: "Probe")
    Incidents::DecisionEvent.create!(decision_request: request, user_id: user.id, actor_kind: "human", outcome: "requested", terminal: false)
    request
  end

  def resolved_record
    record = create_record(repo)
    Incidents::Responder.create!(incident: record, user_id: user.id)
    request = proposal(record, "resolve", { impact_ended_at: 1.hour.ago.iso8601, verification: "Probe", risks: "None" })
    Incidents::DecisionEvent.create!(decision_request: request, user_id: user.id, actor_kind: "human",
      outcome: "accepted", terminal: true, result_incident_id: record.id)
    record
  end

  it "discovers only eligible global actions and limits after lifecycle filtering" do
    expect(read.pluck("key")).not_to include("draft", "request")
    (Actions::Catalog::MAX + 1).times { resolved_record }
    %w[attach resolve].each do |command|
      expect(read("lookup", command:, query: "slow").pluck("id")).to eq([ incident.display_id ])
    end
    expect(read.pluck("key")).to include("draft")
  end

  it "finds a reviewable decision behind a page of read-only merge destinations" do
    eligible = proposal(incident, "resolve", { verification: "Probe" })
    destination = create_record(repo)
    Incidents::DecisionPage::PER_PAGE.times { proposal(incident, "merge", { canonical_id: destination.id }) }
    expect(read("lookup", command: "reviewDecision", query: "slow").pluck("id")).to include(incident.display_id)
    get "/api/v1/app/incident_decisions", params: { incident_id: incident.display_id, reviewable: "1" }
    expect(response.parsed_body.fetch("decisions")).to include(include("id" => eligible.id, "can_decide" => true))
  end

  def review_candidate
    record = resolved_record
    draft = proposal(record, "draft_review", { lesson: "Observe the queue" })
    Incidents::DecisionEvent.create!(decision_request: draft, user_id: user.id, actor_kind: "human", outcome: "recorded", terminal: true)
    Incidents::FollowUp.create!(incident: record, disposition: "no_action", rationale: "Fixed", owner_user_id: user.id, author: { user_id: user.id })
    proposal(record, "sign_off", { review_revision: draft.id.to_s })
    record
  end

  it "scans past incomplete reviews and respects the peak impact level and reopening" do
    available = review_candidate
    prior = review_candidate
    update = proposal(prior, "update", { level: "L3" }, preview: { previous_level: "L2" })
    Incidents::DecisionEvent.create!(decision_request: update, user_id: user.id, actor_kind: "human", outcome: "recorded", terminal: true)
    waiting = review_candidate
    proposal(waiting, "reopen", { started_at: Time.current.iso8601 })
    Actions::Catalog::MAX.times do
      record = resolved_record
      draft = proposal(record, "draft_review", { investigation: "Still investigating" })
      Incidents::DecisionEvent.create!(decision_request: draft, user_id: user.id, actor_kind: "human", outcome: "recorded", terminal: true)
    end
    expect(read("lookup", command: "request", query: "slow").pluck("id")).to eq([ available.display_id ])
  end

  def lookup_queries(command, expected)
    queries = 0
    counter = ->(*args) { queries += 1 if args.last[:sql].match?(/\ASELECT/i) && !args.last[:cached] }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      expect(read("lookup", command:, query: "slow").pluck("id")).to match_array(expected.map(&:display_id))
    end
    queries
  end

  it "batches review and decision eligibility across a picker page" do
    records = [ review_candidate ]
    budgets = %w[reviewDecision request].index_with { |command| lookup_queries(command, records) }
    records.concat(Array.new(6) { review_candidate })
    budgets.each do |command, baseline|
      # Allow a pair of extra access checks, never one query per candidate.
      expect(lookup_queries(command, records)).to be <= baseline + 2
    end
  end

  it "opens the selected merged source even when the destination is readable" do
    destination = create_record(repo)
    incident.update!(merged_into_id: destination.id)
    expect(read("lookup", command: "copyLink", query: incident.display_id).pluck("id")).to include(incident.display_id)
    get path
    expect(response.parsed_body["redirect_to"]).to eq(destination.web_path)
    get path, params: { source: "1" }
    expect(response.parsed_body.dig("incident", "display_id")).to eq(incident.display_id)
  end

  it "publishes both kinds of evidence with a current reader preview" do
    get path
    revision = response.parsed_body.fetch("incident").fetch("response").fetch("revision")
    post "#{path}/timeline", params: { operation: "event", body: "Recovered", response_revision: revision }, as: :json
    expect(Incidents::TimelineEntry.find(response.parsed_body.fetch("entry_id"))).to have_attributes(incident:, body: "Recovered")
    file = Rack::Test::UploadedFile.new(StringIO.new("Trace"), "text/plain", true, original_filename: "trace.txt")
    post "#{path}/media", params: { payload: file, body: "Proof", idempotency_key: "trace", response_revision: revision }
    expect(Incidents::TimelineEntry.find(response.parsed_body.fetch("entry_id"))).to have_attributes(incident:, body: "Proof")
  end

  %i[audience merge].each do |change|
    it "rejects action uploads and events after the #{change} changes" do
      get path
      revision = response.parsed_body.fetch("incident").fetch("response").fetch("revision")
      if change == :merge
        incident.update!(merged_into_id: create_record(repo).id)
      else
        RepositoryMembership.create!(repository: repo, user: peer, role: "read")
      end
      expect do
        post "#{path}/timeline", params: { operation: "event", body: "Private", response_revision: revision }, as: :json
        expect(response).to have_http_status(:conflict)
        file = Rack::Test::UploadedFile.new(StringIO.new("Private"), "text/plain", true, original_filename: "proof.txt")
        post "#{path}/media", params: { payload: file, body: "Proof", idempotency_key: "proof", response_revision: revision }
        expect(response).to have_http_status(:conflict)
      end.not_to change { Incidents::TimelineEntry.count }
    end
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
