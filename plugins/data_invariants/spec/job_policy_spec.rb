require "rails_helper"

RSpec.describe DataInvariants::JobPolicy, type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:target) { DataInvariants::Target.create!(name: "Local", adapter: "syrus") }
  let(:rule) { target.rules.create!(name: "Owners") }
  let(:repo) { Factories.repository(user: user) }
  let(:url) { "/api/v1/app/data_invariants/rules/#{rule.id}" }
  let(:manual) do
    { repository_id: repo.id, requested_outcome: "repair_existing_instances",
      prompt_template: "Review {{rule}} v{{version}} for {{requested_outcome}}", max_violations: 2, max_evidence_bytes: 256 }
  end
  let(:automatic) do
    manual.merge(grouping_key: "rule", confirmations: 2, minimum_age_seconds: 300, cooldown_seconds: 600, max_active_jobs: 1)
  end
  let(:version) do
    record = rule.versions.build(number: 1, sql: "SELECT private_sql", evaluation: { identity_generation: 1 })
    record.save!(validate: false) # Historical publication without an external connection.
    rule.update_columns(enabled: true, active_version_id: record.id)
    record
  end

  before do
    PluginRecord.find_by!(name: "data_invariants").update!(enabled: true)
    rule.view_grants.create!(user_id: user.id, resource: "rules")
    sign_in_as(user)
  end

  def grant(action = "manage_job_policy")
    target.action_grants.create!(user_id: user.id, action: action)
  end

  def save(settings = automatic, mode = "automatic")
    post "#{url}/job_policy", params: { mode: mode, settings: settings }, as: :json
  end

  it "defaults to disabled, including legacy intent, and denies viewers, editors and runners" do
    version
    rule.update!(job_policy: "root_cause")
    expect(rule.reload.job_mode).to eq("disabled")
    expect(rule.automatic_job_filing_eligible?).to be(false)
    [ nil, "run", "edit", "activate" ].each do |permission|
      grant(permission) if permission
      save
      expect(response).to have_http_status(:not_found)
      get url
      expect(response.parsed_body.fetch("rule")).not_to have_key("policy_editor")
    end
    expect(rule.reload.job_mode).to eq("disabled")
  end

  it "requires write access to both repositories and rechecks grants after saving" do
    version
    permission = grant
    other = Factories.repository(user: admin)
    other.repository_memberships.create!(user: user, role: "read")
    save(automatic.merge(repository_id: other.id))
    expect(response).to have_http_status(:not_found)
    save
    expect(response).to have_http_status(:ok)
    expect(rule.reload.automatic_job_filing_eligible?).to be(true)
    get url
    editor = response.parsed_body.fetch("rule").fetch("policy_editor")
    expect(editor.fetch("repositories").pluck("id")).to eq([ repo.id ])
    expect(editor.fetch("settings")).to eq(automatic.stringify_keys)
    permission.destroy!
    expect(rule.automatic_job_filing_eligible?).to be(false)
    get url
    expect(response.body).not_to include("Review", "policy_editor")
    grant
    repo.update!(archived_at: Time.current)
    expect(rule.automatic_job_filing_eligible?).to be(false)
    repo.update!(archived_at: nil)
    repo.repository_memberships.find_by!(user: user).update!(role: "read")
    expect(rule.automatic_job_filing_eligible?).to be(false)
    save(automatic.merge(repository_id: Factories.repository(user: user).id))
    expect(response).to have_http_status(:not_found)
  end

  it "requires every automatic setting and rejects malformed or excessive values" do
    grant
    invalid = { requested_outcome: "fixed", prompt_template: "  ", confirmations: 0, minimum_age_seconds: -1,
      grouping_key: "arbitrary", max_violations: 51, max_evidence_bytes: 100_000, cooldown_seconds: 0,
      max_active_jobs: 1.5, repository_id: [ repo.id ], unexpected: true }
    (automatic.keys.map { |key| automatic.except(key) } + invalid.map { |k, v| automatic.merge(k => v) }).each do |settings|
      save(settings)
      expect(response).to have_http_status(:unprocessable_content), settings.inspect
    end
    save(automatic, "auto")
    expect(response).to have_http_status(:unprocessable_content)
    expect(rule.reload.job_mode).to eq("disabled")
  end

  it "keeps manual instructions separate from automatic eligibility and clears them on disable" do
    version
    grant
    described_class::OUTCOMES.each do |outcome|
      save(manual.merge(requested_outcome: outcome), "manual")
      expect(response).to have_http_status(:ok)
      expect(rule.reload.automatic_job_filing_eligible?).to be(false)
    end
    save({}, "disabled")
    expect(response).to have_http_status(:ok)
    expect(rule.reload.job_settings).to eq({})
    get url
    expect(response.parsed_body.dig("rule", "policy_editor", "settings")).to eq({})
    save
    expect(response).to have_http_status(:ok)
  end

  it "keeps the episode ID when even one masked observation exceeds the byte budget" do
    grant
    check = rule.checks.create!(rule_version: version, target: target, trigger_kind: "manual", scheduled_at: Time.current)
    episode = rule.violations.create!(target: target, fingerprint: "example", identity_values: "private_key",
      identity_generation: 1, first_detected_at: Time.current, last_detected_at: Time.current,
      detection_count: 1, current_evidence: {})
    episode.occurrences.create!(check: check, fingerprint: episode.fingerprint, detected_at: Time.current,
      evidence: 32.times.to_h { |i| [ "column_#{i}", "private" ] })
    save(manual.merge(max_evidence_bytes: 128), "manual")
    link = DataInvariants::JobLink.record!(rule: rule, job_id: Factories.job(repository: repo).id, violation_ids: [ episode.id ]).sole
    expect(link.instructions["violations"]).to eq([ { "id" => episode.id, "evidence" => {} } ])
  end

  it "freezes bounded masked observations and the operator request on every link" do
    grant
    check = rule.checks.create!(rule_version: version, target: target, trigger_kind: "manual", scheduled_at: Time.current)
    episodes = 3.times.map do |i|
      episode = rule.violations.create!(target: target, fingerprint: i.to_s, identity_values: "private_key",
        identity_generation: 1, first_detected_at: Time.current, last_detected_at: Time.current,
        detection_count: 2, current_evidence: { note: "private_value" })
      episode.occurrences.create!(check: check, fingerprint: episode.fingerprint, detected_at: Time.current, evidence: episode.current_evidence)
      episode
    end
    job = Factories.job(repository: repo)
    save
    expect(DataInvariants::JobLink.new(violation: episodes.first, job_id: job.id, instructions: { outcome: "fixed" })).to be_invalid
    links = DataInvariants::JobLink.record!(rule: rule, job_id: job.id, violation_ids: episodes.map(&:id))
    expect(links.size).to eq(2)
    rule.view_grants.create!(resource: "job_links", user_id: user.id)
    read = DataInvariants::ReadQueries.new(DataInvariants::ViewPolicy.new(user), violation_id: episodes.first.id)
    result = read.list_data_invariant_job_links[:job_links].sole
    expect(result[:operator_instructions]).to include("requested_outcome" => "repair_existing_instances", "version_number" => 1)
    expect(result.to_json).not_to include("Review", "evidence")
    save({}, "disabled")
    episodes.first.update!(current_evidence: {})
    links.each do |link|
      snapshot = link.reload.instructions
      expect(snapshot).to include("requested_outcome" => "repair_existing_instances", "rule_version_id" => version.id)
      expect(snapshot["rendered_prompt"]).to include("Operator instructions", "Review Owners v1 for repair_existing_instances", "[redacted]")
      expect(snapshot.to_json).not_to include("private")
      expect(snapshot["violations"].pluck("id")).to eq(episodes.first(2).map(&:id))
      expect(snapshot["violations"].to_json.bytesize).to be <= 256
      expect { link.update!(instructions: {}) }.to raise_error(ActiveRecord::ReadOnlyRecord)
    end
    expect { DataInvariants::JobLink.record!(rule: rule, job_id: job.id, violation_ids: [ episodes.last.id ]) }
      .to raise_error(ActiveRecord::RecordNotFound)
  end
end
