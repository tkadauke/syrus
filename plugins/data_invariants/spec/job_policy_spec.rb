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

  it "batches inventory authorization across operators and keeps their grants separate" do
    version
    grant
    save
    headers = { "Authorization" => "Bearer #{admin.generate_api_token!}" }
    inventory = lambda do
      metrics = capture_performance_budget { get "/api/v1/admin/data_invariants/rules", headers: headers }
      expect(response).to have_http_status(:ok)
      metrics.fetch(:queries).grep(/\ASELECT/i).size
    end
    inventory.call # Warm request initialization before comparing reads.
    baseline = inventory.call
    teammate = Factories.user(admin: false)
    team = Team.create!(name: "Operators")
    team.team_memberships.create!(user: teammate, role: "member")
    team.team_repositories.create!(repository: repo, role: "write")
    target.action_grants.create!(user_id: teammate.id, action: "manage_job_policy")
    other = Factories.repository(user: admin)
    add_rule = lambda do |name, operator, repository|
      record = target.rules.create!(name: name, job_mode: "automatic", job_policy_user_id: operator.id,
        job_settings: automatic.merge(repository_id: repository.id).stringify_keys)
      record.view_grants.create!(user_id: operator.id, resource: "rules")
      published = record.versions.build(number: 1, sql: "SELECT private_sql", evaluation: { identity_generation: 1 })
      published.save!(validate: false)
      record.update_columns(enabled: true, active_version_id: published.id)
      record
    end
    shared = add_rule.call("Team", teammate, repo)
    restricted = add_rule.call("Restricted", teammate, other)
    privileged = add_rule.call("Admin", admin, other)
    expect(inventory.call).to eq(baseline)
    flags = -> { response.parsed_body.fetch("rules").to_h { |row| [ row.fetch("id"), row.fetch("automatic_job_filing_eligible") ] } }
    expect(flags.call).to eq(rule.id => true, shared.id => true, restricted.id => false, privileged.id => true)

    shared.view_grants.delete_all
    target.action_grants.where(user_id: user.id).delete_all
    other.update!(archived_at: Time.current)
    inventory.call
    expect(flags.call.values).to all(be(false))
  end

  it "loads the latest active-version observations in constant reads and rejects missing observations" do
    grant
    checks = Array.new(2) do
      rule.checks.create!(rule_version: version, target: target, trigger_kind: "manual", scheduled_at: Time.current)
    end
    draft = rule.versions.build(number: 2, sql: "SELECT other", evaluation: { identity_generation: 1 })
    draft.save!(validate: false)
    checks << rule.checks.create!(rule_version: draft, target: target, trigger_kind: "manual", scheduled_at: Time.current)
    episodes = 5.times.map do |i|
      episode = rule.violations.create!(target: target, fingerprint: i.to_s, identity_values: "private_key",
        identity_generation: 1, first_detected_at: Time.current, last_detected_at: Time.current,
        detection_count: 2, current_evidence: {})
      checks.each_with_index do |check, index|
        next if i == 4 && check != checks.last

        episode.occurrences.create!(check: check, fingerprint: episode.fingerprint, detected_at: Time.current,
          evidence: { "observation_#{index}" => "private" })
      end
      episode
    end
    save(automatic.merge(max_violations: 5, max_evidence_bytes: 1024))
    job = Factories.job(repository: repo)
    reads = lambda do |group|
      links = nil
      metrics = capture_performance_budget do
        links = DataInvariants::JobLink.record!(rule: rule, job_id: job.id, violation_ids: group.map(&:id))
      end
      expect(links.map(&:violation_id)).to eq(group.map(&:id))
      expect(links.first.instructions.fetch("violations").pluck("evidence")).to all(eq("observation_1" => "[redacted]"))
      metrics.fetch(:queries).grep(/\ASELECT/i).size
    end
    baseline = reads.call(episodes.first(1))
    expect(reads.call(episodes[1, 3])).to eq(baseline)
    expect { reads.call(episodes.last(1)) }.to raise_error(ActiveRecord::RecordNotFound)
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
