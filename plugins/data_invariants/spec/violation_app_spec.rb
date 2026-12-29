require "rails_helper"

RSpec.describe "Violation history", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:credential) do
    CredentialStore::Credential.create!(name: "Reports", credential_type: "data_invariants.postgresql",
      scope_type: "instance", created_by: admin, payload: "private", allowed_surfaces: %w[admin api])
  end
  let(:target) { DataInvariants::Target.create!(name: "Reports", adapter: "postgresql", credential_id: credential.id) }
  let(:rule) { target.rules.create!(name: "Owners") }
  let(:version) do
    record = rule.versions.build(number: 1, sql: "SELECT private_sql", evaluation: { identity_generation: 1 })
    record.save!(validate: false) # Already published, no external database connection.
    rule.update_columns(enabled: true, active_version_id: record.id)
    record
  end
  let(:episode) { detection(rule) }
  let(:path) { "/data_invariants/violations" }
  let(:api) { "/api/v1/app#{path}" }
  let(:url) { "#{api}/#{episode.id}" }

  before do
    %w[credential_store data_invariants].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
    sign_in_as(user)
  end

  def detection(owner)
    owner.violations.create!(target: target, fingerprint: "private_digest_#{owner.id}", identity_values: "private_identity",
      identity_generation: 1, first_detected_at: Time.current, last_detected_at: Time.current,
      detection_count: 2, current_evidence: { note: "private_row" })
  end

  def grant(resource = "violations")
    rule.view_grants.create!(user_id: user.id, resource: resource)
  end

  it "guards direct shell and API links and scopes filtered results to a violation-only viewer" do
    hidden = detection(target.rules.create!(name: "Hidden"))
    [ path, "#{path}/#{episode.id}", api, url ].each do |link|
      get link
      expect(response).to have_http_status(:not_found)
    end
    grant
    [ path, "#{path}/#{episode.id}", api, url ].each do |link|
      get link
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("private_digest", "private_identity", "private_row")
    end
    expect(response.parsed_body.fetch("violation")).to include("decide" => false, "recheck_version" => nil,
      "can_view_rule" => false, "checks" => false, "suspended" => true)
    [ "#{path}/#{hidden.id}", "#{api}/#{hidden.id}" ].each do |link|
      get link
      expect(response).to have_http_status(:not_found)
    end
    search = Filters::QueryParam.encode(and: [ { field: "search", op: "contains", value: "Owners" } ])
    get api, params: { q: search }
    expect(response.parsed_body.fetch("violations")).to be_empty
    grant("rules")
    get api, params: { q: search }
    expect(response.parsed_body.fetch("violations").sole["rule_name"]).to eq("Owners")
    episode.waive!(reason: "Known import")
    %w[waived resolved].each do |status|
      tree = { and: [ { field: "search", op: "contains", value: "import" }, { field: "status", op: "is", value: status } ] }
      get api, params: { q: Filters::QueryParam.encode(tree) }
      expect(response.parsed_body.fetch("violations").pluck("id")).to eq(status == "waived" ? [ episode.id ] : [])
    end
  end

  it "rejects excessive filters before compiling any SQL predicates" do
    grant
    chip = { field: "status", op: "is", value: "resolved" }
    exclusion = { not: chip }
    expect(Filters::Compiler).not_to receive(:call)
    [
      { and: [ exclusion ] * 5 },
      { and: [ { or: [ exclusion ] * 3 }, { and: [ exclusion ] * 2 } ] },
      { or: [ chip ] * 32 }
    ].each do |tree|
      get api, params: { q: Filters::QueryParam.encode(tree) }
      expect(response).to have_http_status(:not_found)
    end
  end

  it "keeps permitted exclusions within the viewer's rule grants" do
    grant
    visible = episode
    detection(target.rules.create!(name: "Hidden"))
    exclusions = %w[resolved waived acknowledged accepted_legacy].map do |status|
      { not: { field: "status", op: "is", value: status } }
    end
    get api, params: { q: Filters::QueryParam.encode(and: exclusions) }
    expect(response.parsed_body.fetch("violations").pluck("id")).to eq([ visible.id ])
  end

  it "records reasoned decisions once, never resolves, and distinguishes later recurrence" do
    grant
    body = { decision: "prevention_claimed", reason: "Writer changed" }
    post "#{url}/disposition", params: body, as: :json
    expect(response).to have_http_status(:not_found)
    target.action_grants.create!(action: "acknowledge", user_id: user.id)
    post "#{url}/recheck", params: { version_id: version.id }, as: :json
    expect(response).to have_http_status(:not_found)
    post "#{url}/disposition", params: body.merge(decision: "resolved"), as: :json
    expect(response).to have_http_status(:not_found)
    post "#{url}/disposition", params: body.merge(reason: " "), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    post "#{url}/disposition", params: body, as: :json
    expect(episode.reload).to have_attributes(open_slot: 1, disposition_reason: "Writer changed")
    post "#{url}/disposition", params: body.merge(decision: "waived"), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    episode.resolve!(reason: "targeted check 42")
    recurrence = detection(rule)
    get "#{api}/#{recurrence.id}"
    expect(response.parsed_body.fetch("violation")).to include("identity" => episode.id, "prior_claim" => episode.id, "disposition" => nil)
    get url
    expect(response.parsed_body.fetch("violation")).to include("basis" => "targeted", "disposition_reason" => "Writer changed")
  end

  it "shows only authorized Jobs and checks, comparing masked snapshots" do
    grant
    job = Factories.job(repository: Factories.repository(user: user))
    # Historical links predate instruction snapshots.
    episode.job_links.insert_all!([ { job_id: job.id } ])
    [ nil, "private_value" ].each do |note|
      check = rule.checks.create!(rule_version: version, target: target, trigger_kind: "manual", scheduled_at: Time.current)
      episode.occurrences.create!(check: check, fingerprint: episode.fingerprint, detected_at: Time.current, evidence: { note: note })
    end
    get url
    expect(response.parsed_body.fetch("jobs")).to be_empty
    expect(response.parsed_body.fetch("occurrences").first).to include("changed" => true, "check_id" => nil)
    grant("checks")
    grant("job_links")
    get url
    expect(response.parsed_body.fetch("jobs").sole["job_id"]).to eq(job.id)
    expect(response.parsed_body.fetch("occurrences").first["check_id"]).to eq(rule.checks.last.id)
    expect(response.body).not_to include("private")
    get api, params: { check_id: rule.checks.last.id }
    expect(response.parsed_body.fetch("violations").sole["id"]).to eq(episode.id)
  end

  it "compares across history pages and refuses a recheck after an identity reset" do
    grant
    target.action_grants.create!(action: "run", user_id: user.id)
    stub_const("DataInvariants::ViolationHistory::LIMIT", 1)
    [ nil, "masked" ].each do |note|
      check = rule.checks.create!(rule_version: version, target: target, trigger_kind: "manual", scheduled_at: Time.current)
      episode.occurrences.create!(check: check, fingerprint: episode.fingerprint, detected_at: Time.current, evidence: { note: note })
    end
    get url
    expect(response.parsed_body.fetch("occurrences").sole["changed"]).to be(true)
    get url, params: { before_id: response.parsed_body.fetch("next_before_id") }
    expect(response.parsed_body.fetch("occurrences").sole["evidence"]).to eq("note" => nil)
    replacement = rule.versions.build(number: 2, sql: "SELECT id", evaluation: { identity_generation: 2 })
    replacement.save!(validate: false)
    rule.update_columns(active_version_id: replacement.id)
    get url
    expect(response.parsed_body.fetch("violation")).to include("suspended" => true, "recheck_version" => nil)
    post "#{url}/recheck", params: { version_id: replacement.id }, as: :json
    expect(response).to have_http_status(:not_found)
  end

  it "queues the enabled version as the caller only with view, run and usable credentials" do
    target.action_grants.create!(action: "run", user_id: user.id)
    body = { version_id: version.id }
    post "#{url}/recheck", params: body, as: :json
    expect(response).to have_http_status(:not_found)
    grant
    get url
    expect(response.parsed_body.fetch("violation")).to include("recheck_version" => version.id, "decide" => false)
    post "#{url}/recheck", params: { version_id: version.id + 1 }, as: :json
    expect(response).to have_http_status(:not_found)
    post "#{url}/recheck", params: body, as: :json
    expect(response.parsed_body).to include("state" => "queued")
    expect(response.parsed_body).not_to have_key("check_id")
    expect(rule.checks.sole).to have_attributes(user_id: user.id, rule_version_id: version.id, trigger_kind: "manual")
    credential.update!(allowed_tools: [ "other" ])
    post "#{url}/recheck", params: body, as: :json
    expect(response).to have_http_status(:not_found)
    expect(episode.reload.resolved_at).to be_nil
  end
end
