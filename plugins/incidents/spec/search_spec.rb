require "rails_helper"

RSpec.describe "Incident history search", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:plugin) { PluginRecord.find_by!(name: "incidents") }
  let(:incident) { file(repo) }
  let(:index) { Incidents::SearchIndex }
  let(:source) { Incidents::SearchSource }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    plugin.update!(enabled: true)
    sign_in_as(user)
  end

  def file(repository, title = "Connection stalls")
    Incidents::Incident.create!(title: title, level: "L2", impact: "Timeouts",
      intake: { symptoms: "Disconnections", cause: "Saturation" },
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repository) ])
  end

  def search(query)
    index.search(query, user: user).pluck(:incident_id)
  end

  def comment(body)
    Incidents::TimelineEntry.create!(incident: incident, user_id: user.id, actor_kind: "human",
      body: body, occurred_at: Time.current)
  end

  it "shows only readable repositories and the latest recorded activity on ordinary and filtered rows" do
    incident.incident_repositories.create!(repository: Factories.repository)
    incident.update!(lead_user_id: user.id)
    travel 1.minute do
      entry = comment("Recovered")
      q = Filters::QueryParam.encode("and" => [ { field: "level", op: "is", value: "L2" } ])
      [ "/api/v1/app/incidents", "/api/v1/app/repositories/#{repo.id}/incidents?q=#{q}" ].each do |path|
        get path
        expect(response.parsed_body.fetch("incidents")).to contain_exactly(include(
          "repository_slugs" => [ repo.slug ], "lead_user_id" => user.id, "state" => "active",
          "last_activity_at" => entry.created_at.iso8601))
      end
    end
  end

  it "searches history locally with Global Search off, including exact references and old slugs" do
    PluginRecord.find_or_create_by!(name: "global_search").update!(enabled: false, disableable: true)
    expect(Syrus::PluginRegistry.providers_for("global_search:source")).not_to include(source)
    original = incident.slug
    incident.update!(slug: "region-west")
    file(repo, "Reference #{incident.display_id}")
    expect(search(incident.display_id)).to eq([ incident.id ])
    [ original, incident.slug, "timeouts", "disconnections", "saturation" ].each do |query|
      expect(search(query)).to include(incident.id)
    end
    entry = comment("Latency recovered")
    q = Filters::QueryParam.encode("and" => [ { field: "search", op: "contains", value: "latency" } ])
    get "/api/v1/app/repositories/#{repo.id}/incidents", params: { q: q }
    expect(response.parsed_body.fetch("incidents")).to contain_exactly(include(
      "web_path" => "#{incident.web_path}?entry=#{entry.id}#timeline", "snippet" => "Latency recovered"))
  end

  it "keeps incident titles and comments on one safe terminal row in CLI search" do
    PluginRecord.find_or_create_by!(name: "global_search").update!(enabled: true, disableable: true)
    Syrus::Host::SearchDatabaseTasks.prepare!
    incident.update!(title: "Connection\tstalls")
    comment("Nightprobe\x1b[31m\r\nrecovered\a\u009b\u2028today")

    post "/api/v1/app/cli_commands/execute", params: {
      plugin: "global_search", path: %w[search], args: [ "Nightprobe" ], flags: {}
    }, as: :json

    expect(response).to have_http_status(:ok)
    output = response.parsed_body.fetch("result").fetch("text")
    expect(output.delete("\n")).not_to match(/[\p{Cc}\p{Zl}\p{Zp}]/)
    row = output.lines.find { |line| line.include?(incident.display_id) }
    expect(row).to include("Connection stalls", "Nightprobe", "recovered", "today")
  end

  it "applies the global level filter before taking the highest ranked hit" do
    PluginRecord.find_or_create_by!(name: "global_search").update!(enabled: true, disableable: true)
    incident.update!(level: "L1")
    other = file(repo, "Timeouts timeouts timeouts")
    expect(search("timeouts").first).to eq(other.id)
    q = Filters::QueryParam.encode("and" => [ { field: "level", op: "is", value: "L1" } ])
    get "/api/v1/app/search", params: { query: "timeouts", types: [ "incident" ], limit: 1, q: q }
    expect(response.parsed_body.fetch("results")).to contain_exactly(include("slug" => incident.display_id))
  end

  it "rechecks global hits and loads their current states in batches" do
    PluginRecord.find_or_create_by!(name: "global_search").update!(enabled: true, disableable: true)
    records = Array.new(6) do |i|
      record = file(repo, "Backlog region #{i}")
      Incidents::Responder.create!(incident: record, user_id: user.id)
      revision = Incidents::ResponseHistory.new(record).payload.fetch(:revision)
      post "/api/v1/app/incidents/#{record.display_id}/response", params: { operation: "mitigate",
        proposal: { intervention: "Rollback", impact: "Reduced" }, rationale: "Recovery", evidence: "Probe",
        revision: revision, idempotency_key: SecureRandom.uuid }, as: :json
      expect(response).to be_successful
      record
    end
    measure = lambda do |limit|
      metrics = capture_performance_budget do
        get "/api/v1/app/search", params: { query: "backlog", types: [ "incident" ], limit: limit }
      end
      results = response.parsed_body.fetch("results")
      expect(results.size).to eq(limit)
      expect(results.pluck("slug")).to match_array(records.map(&:display_id)) if limit == records.size
      expect(results).to all(include("state" => "mitigated"))
      metrics.fetch(:queries).grep(/\b(?:incidents|incident_\w+)\b/i).size
    end
    single = measure.call(1)
    expect(measure.call(records.size)).to be <= single + 1
  end

  it "checks grants before limiting and again before rendering a global result" do
    PluginRecord.find_or_create_by!(name: "global_search").update!(enabled: true, disableable: true)
    expect(Syrus::PluginRegistry.providers_for("global_search:source")).to include(source)
    incident
    file(Factories.repository, "Timeouts timeouts timeouts")
    row = source.search_rows(query: "timeouts", user: user, limit: 1).fetch(0)
    expect(source.result_json(row: row, user: user)).to include(id: incident.id, path: incident.web_path)
    get "/api/v1/app/search", params: { query: "timeouts", types: [ "incident" ], controls: true }
    expect(response.parsed_body.fetch("results")).to contain_exactly(include("slug" => incident.display_id, "type" => "incident"))
    repo.repository_memberships.where(user: user).delete_all
    expect(source.result_json(row: row, user: user)).to be_nil
    expect(search("timeouts")).to be_empty
  end

  it "applies delegation to the same repository as the grant, including for in-flight results" do
    private_repo = Factories.repository
    incident.incident_repositories.create!(repository: private_repo)
    row = index.search("timeouts", user: user).fetch(0)
    context = Struct.new(:allowed_repository_ids).new([ private_repo.id ])
    session = Struct.new(:user, :invocation_context).new(user, context)
    Current.set(session: session) do
      expect(search("timeouts")).to be_empty
      expect(source.result_json(row: row, user: user)).to be_nil
    end
    tree = { "and" => [ { "field" => "repository_id", "op" => "is", "value" => private_repo.id } ] }
    expect(source.filtered_scope(ids: [ incident.id ], tree: tree, user: user)).to be_empty
  end

  it "backfills existing incidents in resumable batches and removes deleted incidents" do
    first = incident
    second = file(repo, "Another outage")
    index.connection.execute("DELETE FROM incident_fts")
    task = MaintenanceTask.new(checkpoint: {}, batch_size: 1)
    source.search_database_rebuild_batch(task: task, reason: "integrity_repair")
    expect(task.checkpoint["incidents_done"]).to be_falsey
    source.search_database_rebuild_batch(task: task, reason: "integrity_repair")
    expect(task.checkpoint["incidents_done"]).to be(true)
    expect(search("timeouts")).to contain_exactly(first.id, second.id)
    first.destroy!
    expect(search("timeouts")).to eq([ second.id ])
    expect(source.search_database_integrity_repair_needed?).to be(false)
  end

  it "purges edits and redactions and rejects both stale stored and in-flight matches" do
    entry = comment("Superseded")
    entry.update!(body: "Confidential")
    expect(search("superseded")).to be_empty
    row = index.search("confidential", user: user).fetch(0)
    old = index.connection.select_value("SELECT body FROM incident_fts WHERE rowid = #{incident.id}")
    entry.update!(body: nil)
    expect(index.connection.select_value("SELECT body FROM incident_fts WHERE rowid = #{incident.id}")).not_to match(/Confidential|Superseded/)
    index.connection.execute("UPDATE incident_fts SET body = #{index.connection.quote(old)} WHERE rowid = #{incident.id}")
    expect(search("confidential")).to be_empty
    expect(source.result_json(row: row, user: user)).to be_nil
  end

  it "hides disabled records and rebuilds from current text on enable" do
    row = index.search(incident.display_id, user: user).fetch(0)
    plugin.update!(enabled: false)
    expect(search("stalls")).to be_empty
    expect(source.result_json(row: row, user: user)).to be_nil
    incident.update!(impact: "Brownout")
    plugin.update!(enabled: true)
    Incidents::Callbacks.on_enable
    expect(search("brownout")).to eq([ incident.id ])
    expect(search("timeouts")).to be_empty
  end
end
