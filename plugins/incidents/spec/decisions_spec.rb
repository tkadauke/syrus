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

  it "keeps renewed impact actionable when another responder submits an old sign-off" do
    [ user, peer ].each { |actor| Incidents::Responder.create!(user_id: actor.id, incident: incident) }
    decide(propose(resolution))
    review = propose(resolution.merge(operation: "sign_off", idempotency_key: "review",
      proposal: { review_revision: "v1", review: "Recovered", follow_up: "Monitor" }))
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
