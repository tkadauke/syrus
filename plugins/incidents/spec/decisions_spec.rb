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

  it "shows pending requests even behind a full page of newer completed requests" do
    stub_const("Incidents::DecisionPage::PER_PAGE", 1)
    first = propose(resolution)
    second = propose(resolution.merge(idempotency_key: "other"))
    decide(second, "withdrawn")
    expect(response).to be_successful

    get path, params: { incident_id: incident.display_id }
    expect(response.parsed_body.fetch("decisions").sole.fetch("id")).to eq(second.fetch("id"))
    get path, params: { incident_id: incident.display_id, pending: "1" }
    expect(response.parsed_body.fetch("decisions").sole).to include("id" => first.fetch("id"), "can_decide" => false, "can_withdraw" => true)
    expect(response.parsed_body["next_before"]).to be_nil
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

  let(:review_url) { "/api/v1/app/incidents/#{incident.id}/review" }
  let(:analysis) do
    { lesson: "Bound the queue", scope: "All writes", duration: "12 minutes", detection: "Latency alert",
      timeline: "Alert then rollback", causal_factors: "Saturation", contributing_factors: "No backpressure",
      uncertainty: "unknown", investigation: "Trace producer retries", recovery_evidence: "Queue drained",
      response_analysis: "Slow rollback", safeguards: "Limit retries", paths: "app/queue.rb",
      warning_signs: "Growing backlog", regression_tests: "Replay bursts" }
  end

  def reviews
    get review_url
    expect(response).to be_successful, response.body
    response.parsed_body
  end

  def review_args
    { revision: reviews.fetch("revision"), rationale: "Queue analysis", evidence: "Trace",
      idempotency_key: SecureRandom.uuid }
  end

  def draft(fields = analysis)
    post review_url, params: { payload: review_args.merge(fields: fields) }, as: :json
    expect(response).to be_successful, response.body
    response.parsed_body.fetch("request_id")
  end

  def disposition(**args)
    post "/api/v1/app/incidents/#{incident.id}/work/disposition", params: args, as: :json
    expect(response).to be_successful, response.body
    response.parsed_body.fetch("id")
  end

  def request_signature(id, follow_up, expected = 200)
    post "#{review_url}/request", params: { payload: review_args.merge(review_revision: id, follow_up_id: follow_up) }, as: :json
    expect(response.status).to eq(expected), response.body
    return unless expected == 200

    get "#{path}/#{response.parsed_body.fetch('request_id')}"
    response.parsed_body.fetch("decision")
  end

  it "prefers a signed path match over a newer episode with only a keyword match" do
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    [ analysis, analysis.merge(lesson: "Monitor queue latency", paths: "app/metrics.rb") ].each_with_index do |fields, index|
      if index.positive?
        decide(propose(resolution.merge(operation: "reopen", idempotency_key: "again", proposal: { impact: "Down" })))
      end
      decide(propose(resolution.merge(idempotency_key: "restore-#{index}")))
      choice = disposition(disposition: "accepted_risk", rationale: "Limited exposure")
      decide(request_signature(draft(fields), choice))
      expect(response).to be_successful, response.body
    end

    chat = ChatSession.create!(user: user, repository: repo)
    result = Incidents::ChatToolSet.new.handle("find_related_incidents", { path: "app/queue.rb", query: "queue" }, { chat_session: chat })
    match = JSON.parse(result.content.first.fetch(:text)).fetch("incidents").sole
    expect(match).to include("signed_lesson" => analysis[:lesson], "reasons" => include("path", "signed_lesson"))
  end

  it "attributes path matches to signed lessons only after a human signs" do
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    decide(propose(resolution))
    choice = disposition(disposition: "accepted_risk", rationale: "Limited exposure")
    pending = request_signature(draft, choice)
    chat = ChatSession.create!(user: user, repository: repo)
    related = lambda do
      result = Incidents::ChatToolSet.new.handle("find_related_incidents", { path: "app/queue.rb" }, { chat_session: chat })
      JSON.parse(result.content.first.fetch(:text)).fetch("incidents")
    end
    expect(related.call).to be_empty
    decide(pending)
    %w[path search].each do |field|
      value = field == "path" ? "app/queue.rb" : "Bound"
      q = Filters::QueryParam.encode("and" => [ { field: field, op: "contains", value: value } ])
      get "/api/v1/app/incidents", params: { q: q }
      expect(response.parsed_body.fetch("incidents").sole).to include("state" => "reviewed",
        "snippet" => analysis[:lesson], "web_path" => "#{incident.web_path}?review=1#timeline",
        "reason" => field == "path" ? "path" : "signed_lesson")
    end
    expect(related.call.sole).to include("active_report" => false, "signed_lesson" => analysis[:lesson],
      "reasons" => contain_exactly("path", "signed_lesson"), "web_path" => "#{incident.web_path}?review=1#timeline")
  end

  it "binds human risk acceptance and another responder's signature to the episode and draft" do
    [ user, peer ].each { |actor| Incidents::Responder.create!(user_id: actor.id, incident: incident) }
    decide(propose(resolution))
    id = draft
    request_signature(id, nil, 422)
    risk = disposition(disposition: "accepted_risk", rationale: "Limited exposure")
    old = request_signature(id, risk)
    stale = review_args
    latest = draft(analysis.merge(lesson: "Cap retries"))
    post review_url, params: { payload: stale.merge(fields: analysis) }, as: :json
    expect(response).to have_http_status(:conflict)
    decide(old)
    expect(response).to have_http_status(:conflict)
    request_signature(id, risk, 409)
    row = request_signature(latest, risk)
    sign_in_as(peer)
    decide(row)
    expect(incident.decision_state).to eq("reviewed")
    signed = reviews.fetch("versions").find { |v| v["signed"] }
    expect(signed.dig("actor", "user_id")).to eq(peer.id)
    expect(signed["fields"]).to include("review_revision" => latest.to_s, "lesson" => "Cap retries",
      "follow_up" => "accepted_risk", "decision_reason" => "Limited exposure", "owner_user_id" => user.id.to_s)
    decide(propose(resolution.merge(operation: "reopen", idempotency_key: "again", proposal: { impact: "Down" })))
    expect(incident.decision_state).to eq("active")
    expect(reviews["current_id"]).to be_nil
    expect(reviews["versions"]).to include(signed)
    decide(propose(resolution.merge(idempotency_key: "fixed-again")))
    request_signature(latest, risk, 409)
    expect(incident.decision_state).to eq("resolved")
    decide(request_signature(draft, risk))
    expect(incident.decision_state).to eq("reviewed")
    expect(reviews["versions"].select { |v| v["signed"] }.map { |v| v["id"] }).to include(signed["id"], be > signed["id"])
  end

  it "requires full analysis after a downgrade and investigation when the cause is uncertain" do
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    get "/api/v1/app/incidents/#{incident.id}"
    post "/api/v1/app/incidents/#{incident.id}/response", params: {
      revision: response.parsed_body.dig("incident", "response", "revision"), operation: "update",
      proposal: { level: "L3" }, evidence: "Partial impact", rationale: "Reduced", idempotency_key: "downgrade"
    }, as: :json
    expect(incident.reload.level).to eq("L3")
    decide(propose(resolution))
    choice = disposition(disposition: "no_action", rationale: "Already covered")
    request_signature(draft(lesson: "Check load"), choice, 422)
    request_signature(draft(analysis.except(:investigation)), choice, 422)
    request_signature(draft(analysis.merge(uncertainty: "known").except(:investigation)), choice)
    post path, params: resolution.merge(operation: "sign_off", idempotency_key: "fake",
      proposal: { review_revision: "v1", review: "Recovered", follow_up: "Monitor" }), as: :json
    expect(response.status).to eq(422)
  end

  it "keeps overdue Jobs visible after a lightweight review and shows later cancellation" do
    incident.update!(level: "L3")
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    decide(propose(resolution))
    job = Factories.job_record(repository: repo)
    post "/api/v1/app/incidents/#{incident.id}/work", params: {
      target_type: "job", target_ref: job.id.to_s, relationship: "prevents"
    }, as: :json
    choice = disposition(link_id: response.parsed_body.fetch("id"), disposition: "track", owner_user_id: user.id, due_on: Date.yesterday.iso8601)
    request_signature(draft(paths: "lib/queue.rb"), choice, 422)
    decide(request_signature(draft(lesson: "Test load"), choice))
    expect(incident.decision_state).to eq("reviewed")
    expect(reviews["follow_ups"].sole).to include("overdue" => true, "outstanding" => true)
    job.update_columns(state: "closed", closure_reason: "cancelled")
    expect(reviews["follow_ups"].sole).to include("decision_needed" => true)
  end

  it "protects private decision details in both the signature and review history" do
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    decide(propose(resolution))
    private_job = Factories.job_record(repository: Factories.repository(user: user))
    post "/api/v1/app/incidents/#{incident.id}/work", params: {
      target_type: "job", target_ref: private_job.id.to_s, relationship: "prevents"
    }, as: :json
    link = response.parsed_body.fetch("id")
    private_job.diff_review_versions.create!(version_index: 1, base_sha: "a", head_sha: "b", source_key: "final",
      reason: "source_diff", files_snapshot: [ { "path" => "private/config.rb", "patch" => "private patch" } ])
    expect(reviews["suggestions"]).to include({ "field" => "paths", "value" => "private/config.rb" })
    choice = disposition(link_id: link, disposition: "accepted_risk", rationale: "Restricted deployment")
    signature = request_signature(draft, choice)
    expect(signature.dig("proposal", "decision_reason")).to eq("Restricted deployment")
    Incidents::Responder.create!(user_id: peer.id, incident: incident)
    sign_in_as(peer)
    get path, params: { incident_id: incident.id }
    pending = response.parsed_body.fetch("decisions").find { |row| row["id"] == signature["id"] }
    expect(pending["can_decide"]).to be(true)
    expect(pending["proposal"]).to include("follow_up" => "restricted")
    expect(pending["proposal"].keys & %w[decision_reason follow_up_job owner_user_id due_on follow_up_id review_job review_repository]).to be_empty
    decide(pending)
    expect(response).to have_http_status(:unprocessable_content)
    expect(incident.decision_state).to eq("resolved")
    decide(pending, acknowledge_restricted: true)
    expect(response).to be_successful
    expect(reviews["suggestions"]).to be_empty
    signed = reviews.fetch("versions").find { |v| v["signed"] }
    expect(signed["fields"]).to include("lesson" => analysis[:lesson], "follow_up" => "restricted")
    expect(signed["fields"]).not_to have_key("decision_reason")
    [ "saturation", "backpressure", "bursts", "app/queue.rb" ].each do |query|
      expect(Incidents::SearchIndex.search(query, user: peer)).to include(include(incident_id: incident.id, suffix: "?review=1#timeline"))
    end
    body = Incidents::SearchIndex.connection.select_value("SELECT body FROM incident_fts WHERE rowid = #{incident.id}")
    expect(body).not_to match(/Restricted deployment|private.patch|private.config/)
    get "#{path}/#{signature.fetch('id')}"
    expect(response.parsed_body.fetch("decision").fetch("proposal")).not_to have_key("decision_reason")
  end

  it "bounds review history and keeps older drafts accessible across new saves" do
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    decide(propose(resolution))
    ids = Array.new(10) { |n| draft(lesson: "Lesson #{n}") }.reverse
    page = reviews
    expect(page.fetch("versions").pluck("id")).to eq(ids.first(8))
    expect(page.fetch("current_id")).to eq(ids.first)

    latest = draft(lesson: "Another revision")
    cursor = page.fetch("next_before")
    get review_url, params: { before: cursor }
    older = response.parsed_body
    expect(older.fetch("versions").pluck("id")).to eq(ids.drop(8))
    expect(older.fetch("next_before")).to be_nil
    expect(older.dig("current_draft", "id")).to eq(latest)

    context = { chat_session: ChatSession.create!(user: user, repository: repo) }
    result = Incidents::ChatToolSet.new.handle("read_incident_review", { incident: incident.display_id, before: cursor }, context)
    expect(JSON.parse(result.content.first.fetch(:text)).fetch("versions").pluck("id")).to eq(ids.drop(8))
  end

  it "batches Job visibility across signed episodes in both review and decision history" do
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    jobs = []
    reads = lambda do
      [ [ review_url, "versions", "fields" ], [ path, "decisions", "proposal" ] ].map do |url, collection, fields|
        queries = []
        capture = ->(event) { queries << event.payload[:sql] if event.payload[:sql].match?(/FROM ["`]?jobs["`]?\s/i) }
        ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
          get url, params: { incident_id: incident.id }
        end
        expect(response.parsed_body.fetch(collection).filter_map { |row| row.dig(fields, "follow_up_job") }).to match_array(jobs)
        queries.size
      end
    end
    baseline = nil
    3.times do |index|
      if index.positive?
        decide(propose(resolution.merge(operation: "reopen", idempotency_key: "again-#{index}", proposal: { impact: "Down" })))
      end
      decide(propose(resolution.merge(idempotency_key: "resolve-#{index}")))
      job = Factories.job_record(repository: repo)
      jobs << "JOB-#{job.id}"
      post "/api/v1/app/incidents/#{incident.id}/work", params: {
        target_type: "job", target_ref: job.id.to_s, relationship: "prevents"
      }, as: :json
      choice = disposition(link_id: response.parsed_body.fetch("id"), disposition: "no_action", rationale: "Covered")
      decide(request_signature(draft, choice))
      expect(response).to be_successful
      baseline ||= reads.call
    end
    reads.call.zip(baseline).each { |many, one| expect(many).to be <= one }
  end

  it "lets an agent prepare a debrief without signing or changing planned completion" do
    plan = Incidents::Incident.create!(title: "Drill", level: "L4", objective: "Practice rollback",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
    Incidents::Responder.create!(user_id: user.id, incident: plan)
    url = "/api/v1/app/incidents/#{plan.id}"
    get url
    post "#{url}/response", params: { operation: "activate", proposal: {}, evidence: "Window open",
      rationale: "Ready", revision: response.parsed_body.dig("incident", "response", "revision"), idempotency_key: "start" }, as: :json
    decide(propose(resolution.merge(operation: "complete", incident_id: plan.id,
      proposal: { outcome: "Success", verification: "Rollback passed" })))
    expect(plan.decision_state).to eq("completed")
    tools = Incidents::ChatToolSet.new
    context = { chat_session: ChatSession.create!(user: user, repository: repo) }
    read = -> { JSON.parse(tools.handle("read_incident_review", { incident: plan.display_id }, context).content.first.fetch(:text)) }
    args = { incident: plan.display_id, rationale: "Drill results", evidence: "Trace", revision: read.call.fetch("revision"),
      fields: { lesson: "Keep a rollback script" }, idempotency_key: "drill" }
    expect(tools.handle("draft_incident_review", args, context)).not_to be_error
    version = read.call
    expect(version["versions"].sole.dig("actor", "actor_kind")).to eq("agent")
    request = args.except(:fields).merge(revision: version["revision"], review_revision: version["current_id"], idempotency_key: "sign")
    result = tools.handle("request_incident_review_sign_off", request, context)
    expect(result).not_to be_error
    expect(read.call["versions"]).to all(include("signed" => false))
    get "#{path}/#{JSON.parse(result.content.first.fetch(:text)).fetch('request_id')}"
    decide(response.parsed_body.fetch("decision"))
    expect(read.call["versions"].first).to include("signed" => true)
    expect(plan.decision_state).to eq("completed")
  end

  it "rechecks the signer and supersedes a signature request after new timeline evidence" do
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    role = Incidents::Responder.create!(user_id: peer.id, incident: incident)
    decide(propose(resolution))
    signature = request_signature(draft, disposition(disposition: "no_action", rationale: "Covered"))
    role.destroy!
    sign_in_as(peer)
    decide(signature)
    expect(response).to have_http_status(:forbidden)
    sign_in_as(user)
    post "/api/v1/app/incidents/#{incident.id}/timeline", params: { operation: "event", body: "New timeout" }, as: :json
    expect(response).to be_successful
    decide(signature)
    expect(response).to have_http_status(:conflict)
    expect(incident.decision_state).to eq("resolved")
  end

  it "keeps renewed impact actionable when another responder submits an old sign-off" do
    [ user, peer ].each { |actor| Incidents::Responder.create!(user_id: actor.id, incident: incident) }
    decide(propose(resolution))
    review = request_signature(draft, disposition(disposition: "no_action", rationale: "Covered"))
    sign_in_as(peer)
    reopening = propose(resolution.merge(operation: "reopen", idempotency_key: "recurrence",
      evidence: "New timeout", proposal: { impact: "Unavailable again" }))
    sign_in_as(user)
    decide(review)
    expect(response).to have_http_status(:conflict)
    expect(incident.decision_state).to eq("resolved")
    expect(Incidents::DecisionRequest.pending.pluck(:id)).to eq([ reopening["id"] ])
    decide(reopening)
    expect(response).to be_successful
    expect(incident.reload.impact).to eq("Unavailable again")
  end

  it "returns the same refusal for inaccessible and nonexistent filing targets" do
    private_repo = Factories.repository(user: peer)
    responses = [ private_repo.id, Repository.maximum(:id) + 1 ].map do |id|
      post path, params: filing.merge(proposal: filing[:proposal].merge(repository_ids: [ id ])), as: :json
      expect(response).to have_http_status(:forbidden)
      response.parsed_body
    end
    expect(responses.first).to eq(responses.last)
    expect(Incidents::DecisionRequest.count).to eq(0)
  end

  it "batches supersession of reader proposals and attributes each event to the responder" do
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    sign_in_as(peer)
    propose(resolution)
    sign_in_as(user)
    baseline = capture_performance_budget { propose(resolution.merge(idempotency_key: "first")) }
    sign_in_as(peer)
    8.times { |i| propose(resolution.merge(idempotency_key: "reader-#{i}")) }
    sign_in_as(user)
    many = capture_performance_budget { propose(resolution.merge(idempotency_key: "last")) }
    expect(many[:sql_count]).to be <= baseline[:sql_count]
    events = Incidents::DecisionEvent.where(outcome: "superseded")
    expect(events.count).to eq(10)
    expect(events.distinct.pluck(:actor_kind, :user_id)).to eq([ [ "human", user.id ] ])
  end

  it "only replaces expansions for the same repository" do
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    first, second = Array.new(2) { Factories.repository(user: user) }
    rows = [ first, second, first ].each_with_index.map do |target, index|
      propose(resolution.merge(operation: "expand_audience", idempotency_key: "expand-#{index}",
        proposal: { repository_id: target.id }))
    end
    expect(Incidents::DecisionRequest.pending.pluck(:id)).to match_array(rows.drop(1).pluck("id"))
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

  it "binds the displayed audience even when membership changes immediately after preview" do
    target = Factories.repository(user: user)
    reader = Factories.user
    Incidents::Responder.create!(user_id: user.id, incident: incident)
    allow_any_instance_of(Incidents::DecisionPolicy::Expansion).to receive(:audience_preview).and_wrap_original do |original, *args|
      original.call(*args).tap { RepositoryMembership.create!(repository: target, user: reader, role: "read") }
    end
    row = propose(resolution.merge(operation: "expand_audience", proposal: { repository_id: target.id }))
    expect(row.dig("proposal", "after")).to eq(2)
    decide(row)
    expect(response).to have_http_status(:conflict)
    expect(incident.incident_repositories.count).to eq(1)
  end

  it "rechecks team write access after acquiring the grant locks" do
    target = Factories.repository(user: user)
    team = Team.create!(name: "Responders")
    TeamMembership.create!(user: peer, team: team, role: "member")
    grant = TeamRepository.create!(team: team, repository: target, role: "write")
    Incidents::Responder.create!(user_id: peer.id, incident: incident)
    row = propose(resolution.merge(operation: "expand_audience", proposal: { repository_id: target.id }))
    sign_in_as(peer)
    allow_any_instance_of(Incidents::DecisionPolicy::Expansion).to receive(:lock_access!).and_wrap_original do |original, actor|
      grant.update!(role: "read")
      original.call(actor)
    end
    decide(row)
    expect(response).to have_http_status(:forbidden)
    expect(incident.incident_repositories.count).to eq(1)
  end

  it "paginates only accessible filings and keeps terminal outcomes in history" do
    stub_const("Incidents::DecisionPage::PER_PAGE", 1)
    first = propose(filing)
    second = propose(filing.merge(idempotency_key: "second"))
    closed = propose(filing.merge(idempotency_key: "finished"))
    decide(closed, "denied", reason: "Duplicate")
    private_repo = Factories.repository(user: user)
    propose(filing.merge(idempotency_key: "private", proposal: filing[:proposal].merge(repository_ids: [ repo.id, private_repo.id ])))
    sign_in_as(peer)
    get path
    expect(response.parsed_body.fetch("decisions").sole["id"]).to eq(second["id"])
    get path, params: { before: response.parsed_body.fetch("next_before") }
    expect(response.parsed_body.fetch("decisions").sole["id"]).to eq(first["id"])
    expect(response.parsed_body.fetch("next_before")).to be_nil
    get path, params: { history: "1" }
    expect(response.parsed_body.fetch("decisions").sole.dig("decision", "reason")).to eq("Duplicate")
  end

  it "keeps inbox queries constant across distinct sets of repositories" do
    propose(filing)
    get path
    baseline = capture_performance_budget { get path }
    4.times do |i|
      other = Factories.repository(user: user)
      propose(filing.merge(idempotency_key: "other-#{i}", proposal: filing[:proposal].merge(repository_ids: [ other.id ])))
    end
    # Warm the session user after writes clear the query cache, as for the baseline.
    get path
    many = capture_performance_budget { get path }
    expect(response.parsed_body.fetch("decisions").size).to eq(5)
    expect(many[:sql_count]).to be <= baseline[:sql_count]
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

  let(:users) { Array.new(2) { Factories.user(admin: false) } }
  let(:repo) { Factories.repository(user: users.first) }
  let(:incident) do
    Incidents::Incident.create!(title: "Delay", level: "L2", impact: "Slow",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
  end
  let(:sessions) do
    users.map do |user|
      Incidents::Responder.create!(user_id: user.id, incident: incident)
      user.sessions.create!
    end
  end

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    @plugin = PluginRecord.find_by!(name: "incidents")
    @previous = @plugin.enabled
    @plugin.update!(enabled: true)
    RepositoryMembership.create!(repository: repo, user: users.last, role: "read")
  end

  def cleanup_for(row = nil, *extra_repositories)
    lambda do
      if row
        Incidents::DecisionEvent.where(decision_request: row).delete_all
        Incidents::DecisionRequest.where(id: row.id).delete_all
      end
      Incidents::ParticipationEvent.where(incident: incident).delete_all
      Incidents::Responder.where(incident: incident).delete_all
      # Another writer may have linked a repository after the association was loaded.
      incident.reload.destroy!
      repo.destroy!
      extra_repositories.each(&:destroy!)
      users.each { |user| complete_memory_offboarding!(user) }
      @plugin.update!(enabled: @previous)
    end
  end

  it "serializes a new team reader behind the signed expansion and its audit event" do
    target = Factories.repository(user: users.first)
    team = Team.create!(name: SecureRandom.uuid)
    TeamRepository.create!(repository: target, team: team, role: "read")
    reader = Factories.user(admin: false)
    row = Current.set(session: sessions.first) do
      Incidents::Decisions.propose!(action: "expand_audience", incident_id: incident.id, idempotency_key: SecureRandom.uuid,
        proposal: { repository_id: target.id }, rationale: "Coordinate", evidence: "Shared failure")
    end

    # SQLite serializes all writers, so also require the parent row lock
    # that protects an initially empty team on databases with row locks.
    scope = Team.where(id: [ team.id ])
    allow(Team).to receive(:where).and_call_original
    allow(Team).to receive(:where).with(id: [ team.id ]).and_return(scope)
    expect(scope).to receive(:lock).and_call_original

    checked = Queue.new
    observed = Queue.new
    approval_barrier = nil
    allow_any_instance_of(Incidents::DecisionPolicy::Expansion).to receive(:apply!).and_wrap_original do |original, actor|
      checked << true
      approval_barrier.wait(:inserting)
      # A serialized insert waits for commit, so this barrier times out.
      # An unguarded insert can complete and observe the missing signature.
      approval_barrier.wait(:inserted)
      original.call(actor)
    end
    approve = lambda do |barrier|
      approval_barrier = barrier
      Current.set(session: sessions.first) do
        Incidents::Decisions.decide!(id: row.id, revision: row.revision, outcome: "accepted")
      end
    end
    add_reader = lambda do |barrier|
      checked.pop
      barrier.wait(:inserting)
      team.team_memberships.create!(user: reader, role: "member")
      observed << Incidents::DecisionRequest.find(row.id).decision&.outcome
      barrier.wait(:inserted)
    end
    cleanup = lambda do
      team.destroy!
      complete_memory_offboarding!(reader)
      cleanup_for(row, target).call
    end
    run_concurrent_writers([ approve, add_reader ], cleanup:) do
      expect(observed.pop).to eq("accepted")
      expect(incident.incident_repositories.exists?(repository_id: target.id)).to be(true)
    end
  end

  it "rejects expansion when a simultaneous downgrade holds the target repository lock first" do
    target = Factories.repository(user: users.first)
    grant = RepositoryMembership.create!(repository: target, user: users.last, role: "write")
    row = Current.set(session: sessions.first) do
      Incidents::Decisions.propose!(action: "expand_audience", incident_id: incident.id, idempotency_key: SecureRandom.uuid,
        proposal: { repository_id: target.id }, rationale: "Coordinate", evidence: "Shared failure")
    end
    outcomes = Queue.new
    downgrade = lambda do |barrier|
      target.with_lock do
        grant.update!(role: "read")
        barrier.wait(:downgraded)
        barrier.wait(:checking_access)
      end
    end
    approval_barrier = nil
    approve = lambda do |barrier|
      approval_barrier = barrier
      Current.set(session: sessions.last) do
        barrier.wait(:downgraded)
        # SQLite serializes writers at transaction start. On MySQL the
        # approval can read the old grant until it waits on the target.
        Incidents::Decisions.decide!(id: row.id, revision: row.revision, outcome: "accepted")
        outcomes << :accepted
      rescue Incidents::Decisions::Forbidden
        outcomes << :forbidden
      end
    end
    allow_any_instance_of(Incidents::DecisionPolicy::Expansion).to receive(:lock_access!).and_wrap_original do |original, actor|
      approval_barrier.wait(:checking_access)
      original.call(actor)
    end
    run_concurrent_writers([ downgrade, approve ], cleanup: cleanup_for(row, target)) do
      expect(outcomes.pop).to eq(:forbidden)
      expect(row.reload.decision).to be_nil
      expect(incident.incident_repositories.count).to eq(1)
    end
  end

  it "keeps one human responder when both volunteers try to leave together" do
    outcomes = Queue.new
    writers = sessions.map do |session|
      lambda do |barrier|
        Current.set(session: session) do
          team = Incidents::Participation.new(incident.display_id)
          barrier.wait(:leave)
          team.change!("leave")
          outcomes << :left
        rescue Incidents::Decisions::Conflict
          outcomes << :retained
        end
      end
    end
    run_concurrent_writers(writers, cleanup: cleanup_for) do
      expect([ outcomes.pop, outcomes.pop ]).to contain_exactly(:left, :retained)
      expect(Incidents::Responder.where(incident: incident).count).to eq(1)
      expect(Incidents::ParticipationEvent.where(incident: incident, operation: "leave").count).to eq(1)
    end
  end

  it "serializes opposite merges so only one canonical incident survives" do
    other = Incidents::Incident.create!(title: "Also delayed", level: "L2", impact: "Slow",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
    session = sessions.first
    Incidents::Responder.create!(incident: other, user_id: users.first.id)
    rows = Current.set(session: session) do
      [ [ incident, other ], [ other, incident ] ].map do |source, destination|
        Incidents::Decisions.propose!(action: "merge", incident_id: source.id, idempotency_key: SecureRandom.uuid,
          proposal: { canonical_id: destination.id }, rationale: "Duplicate", evidence: "Shared impact")
      end
    end
    cleanup = lambda do
      Incidents::DecisionEvent.where(decision_request: rows).delete_all
      Incidents::DecisionRequest.where(id: rows.map(&:id)).delete_all
      Incidents::Responder.where(incident: other).delete_all
      other.destroy!
      cleanup_for.call
    end
    writers = rows.map do |row|
      lambda do |barrier|
        Current.set(session: session) do
          barrier.wait(:merge)
          Incidents::Decisions.decide!(id: row.id, revision: row.revision, outcome: "accepted")
        rescue Incidents::Decisions::Conflict
          nil
        end
      end
    end
    run_concurrent_writers(writers, cleanup:) do
      expect(rows.map { |row| row.reload.decision.outcome }).to contain_exactly("accepted", "superseded")
      expect([ incident.reload, other.reload ].count(&:merged_into_id)).to eq(1)
    end
  end

  it "commits only one signature when two eligible responders accept together" do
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
    run_concurrent_writers(writers, cleanup: cleanup_for(row)) do
      expect([ outcomes.pop, outcomes.pop ]).to contain_exactly("accepted", "conflict")
      expect(Incidents::DecisionEvent.where(decision_request: row, terminal: true).count).to eq(1)
    end
  end
end
