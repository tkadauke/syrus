require "rails_helper"
require_relative "support/external_reader"

RSpec.describe "Invariant actions", type: :request do
  include_context "authorized external invariant reader"
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:engine) { "postgresql" }
  let(:rule) { target.rules.create!(name: "Owners") }
  let(:plugin) { PluginRecord.find_by!(name: "data_invariants") }
  let(:api) { "/api/v1/app/data_invariants" }
  let(:version) do
    saved = rule.versions.build(number: 1, sql: "SELECT id FROM owners",
      evaluation: { identity_columns: [ "id" ], identity_generation: 1, target_id: target.id,
        credential_id: credential.id, author_id: admin.id, source_fingerprint: source.fingerprint })
    saved.save!(validate: false) # Already sampled by the external database at publication.
    rule.update_columns(active_version_id: saved.id, enabled: true)
    saved
  end
  let(:check) do
    rule.checks.create!(rule_version: version, target:, trigger_kind: "manual", scheduled_at: Time.current).tap(&:start!)
  end
  let(:episode) do
    rule.violations.create!(target:, fingerprint: "private", identity_values: "customer", identity_generation: 1,
      first_detected_at: Time.current, last_detected_at: Time.current, detection_count: 1, current_evidence: {})
  end

  before do
    PluginRecord.find_by!(name: "credential_store").update!(enabled: true)
    plugin.update!(enabled: true)
    sign_in_as(admin)
  end

  def read(command = nil, actor: admin, current: nil, query: "")
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", as: :json,
      params: { provider: "data_invariants.invariants", route: "/", account: actor.id, current:, selection: [], command:, query: }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows")
  end

  def intent(command, choice, actor: admin)
    { intent: command, actor: actor.id, revision: choice.fetch("revision") }.to_query
  end

  it "creates and renames an authorized target and refuses stale edits and switched accounts" do
    post "#{api}/targets?intent=create_target&actor=#{admin.id}", as: :json,
      params: { name: "Customers", adapter: engine, connection_id: profile.id }
    record = DataInvariants::Target.find_by!(name: "Customers")
    choice = read("update_target", query: "Customers").sole
    path = "#{api}/targets/#{record.id}?"
    post path + intent("update_target", choice, actor: user), params: { name: "Other" }, as: :json
    expect(response).to have_http_status(:not_found)
    post path + intent("update_target", choice), params: { name: "Accounts" }, as: :json
    expect(record.reload.name).to eq("Accounts")
    post path + intent("update_target", choice), params: { name: "Other" }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(record.reload.name).to eq("Accounts")
  end

  it "previews, stages, tests, republishes and activates only a verified version" do
    # Replace remote SQL execution while exercising the actual publication and activation gates.
    database = target.database(context: DataInvariants::AppAccess.new(admin).context)
    allow(DataInvariants::Database).to receive(:for).and_call_original
    allow(DataInvariants::Database).to receive(:for).with(target, context: anything).and_return(database)
    allow(database).to receive(:preview) do |_, on_columns:, **|
      2.times { |pass| on_columns.call([ "id" ], pass) }
      source
    end
    allow(database).to receive(:verify) do |_, on_columns:, **|
      2.times { |pass| on_columns.call([ "id" ], pass) }
      source
    end
    draft = { sql: "SELECT id FROM owners", identity_columns: [ "id" ] }
    path = "#{api}/targets/#{target.id}"
    choice = read("preview").sole
    post "#{path}/test?#{intent('preview', choice)}", params: { draft: }, as: :json
    expect(response.parsed_body).to include("status" => "ok")
    expect(target.rules).to be_empty
    post "#{path}/rules?#{intent('create_rule', choice)}", params: { draft:, name: "Current owners" }, as: :json
    staged = target.rules.reload.sole
    expect(staged).not_to be_enabled
    path = "#{api}/rules/#{staged.id}"
    choice = read("test").sole
    post "#{path}/test?#{intent('test', choice)}", params: { version_id: staged.current_version.id }, as: :json
    expect(response.parsed_body).to include("status" => "ok")
    post "#{path}/versions?#{intent('publish', choice)}", params: { draft:, expected_number: 1 }, as: :json
    expect(staged.current_version.number).to eq(2)
    activation = { version_id: staged.current_version.id, operation: "full_reset" }
    post "#{path}/activate?#{intent('activate', choice)}", params: activation, as: :json
    expect(response).to have_http_status(:not_found)
    expect(staged.reload).not_to be_enabled
    post "#{path}/test?#{intent('activate', choice)}", params: activation.slice(:version_id), as: :json
    expect(response).to have_http_status(:not_found)
    selected = read("activate").sole
    post "#{path}/test?#{intent('activate', selected)}", params: { draft: }, as: :json
    expect(response).to have_http_status(:not_found)
    post "#{path}/test?#{intent('activate', selected)}", params: activation.slice(:version_id), as: :json
    expect(response.parsed_body).to include("status" => "ok")
    expect(staged.reload).not_to be_enabled
    post "#{path}/activate?#{intent('activate', selected)}", params: activation, as: :json
    expect(staged.reload).to be_enabled
    expect(staged.active_version).to eq(staged.current_version)
  end

  [ false, true ].each do |rebind|
    it "rejects a concurrent rename after selection when rebind is #{rebind}" do
      target
      choice = read("update_target").sole
      body = { name: "Stale name" }
      body[:connection_id] = profile.id if rebind
      # Interleave a committed edit after the request reads its first target snapshot.
      changed = false
      edit = lambda do |*args|
        next if changed || args.last[:class_name] != "DataInvariants::Target"

        changed = true
        target.update!(name: "Concurrent name")
      end
      ActiveSupport::Notifications.subscribed(edit, "instantiation.active_record") do
        post "#{api}/targets/#{target.id}?#{intent('update_target', choice)}", params: body, as: :json
      end
      expect(target.reload.name).to eq("Concurrent name")
      expect(response).to have_http_status(:not_found)
    end
  end

  it "finds an eligible episode beyond a page of obsolete identities" do
    version
    episode
    41.times do |index|
      episode.dup.update!(fingerprint: "other-#{index}", identity_generation: 2)
    end
    expect(read.pluck("key")).to include("recheck")
    expect(read("recheck").pluck("id")).to include(episode.id.to_s)
    expect(read("recheck", query: "##{episode.id}").sole.fetch("id")).to eq(episode.id.to_s)
  end

  def lookup_queries(command)
    metrics = capture_performance_budget { yield read(command) }
    metrics.fetch(:queries).grep(/\ASELECT/i).size
  end

  it "batches version and target reads as more rules match" do
    version
    read("test")
    baseline = lookup_queries("test") { |rows| expect(rows.pluck("id")).to include(rule.id.to_s) }
    others = 10.times.map do |i|
      other = target.rules.create!(name: "Owners #{i}")
      copy = version.dup
      copy.rule = other
      copy.save!(validate: false)
      other
    end
    expanded = lookup_queries("test") { |rows| expect(rows.pluck("id")).to include(*others.map { |r| r.id.to_s }) }
    # Allow two extra fixed preload queries, independent of the ten added rules.
    expect(expanded).to be <= baseline + 2
  end

  it "opens and changes the job policy only for the selected rule" do
    rule
    choice = read("job_policy").sole
    settings = { repository_id: Factories.repository(user: admin).id, requested_outcome: "investigate",
      prompt_template: "Review the violation", max_violations: 2, max_evidence_bytes: 256 }
    post "#{api}/rules/#{rule.id}/job_policy?#{intent('job_policy', choice)}", params: { mode: "manual", settings: }, as: :json
    expect(rule.reload.job_mode).to eq("manual")
    expect(rule.job_settings).to eq(settings.stringify_keys)
  end

  it "projects only authorized identities and binds schedule changes to the selected revision" do
    rule.view_grants.create!(resource: "rules", user_id: user.id)
    target.rules.create!(name: "Hidden")
    sign_in_as(user)
    expect(read(actor: user)).to be_empty
    %w[edit activate].each { |action| target.action_grants.create!(user_id: user.id, action:) }
    choices = read("schedule", actor: user, query: "own")
    expect(choices).to contain_exactly(include("id" => rule.id.to_s, "type" => "invariant_rule"))
    choice = choices.first
    url = "#{api}/rules/#{rule.id}/schedule?#{intent('schedule', choice, actor: user)}"
    post url, params: { interval_seconds: 45 }, as: :json
    expect(rule.reload.interval_seconds).to eq(45)
    post url, params: { interval_seconds: 60 }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(rule.reload.interval_seconds).to eq(45)
    expect(read(actor: user, current: choice).pluck("key")).not_to include("schedule")
  end

  it "routes eligible targets and versions to their scoped forms without publishing" do
    version
    %w[update_target create_rule preview test publish activate job_policy schedule].each do |command|
      choice = read(command).fetch(0)
      resource = choice.fetch("type").delete_prefix("invariant_")
      get "#{api}/#{resource}s/#{choice.fetch('id')}?#{intent(command, choice)}"
      expect(response).to have_http_status(:ok), command
      expect(response.parsed_body.fetch("current")).to eq(choice.except("label"))
      expect(response.parsed_body.dig("version", "editable")).to be(true) if command == "publish"
    end
    expect(rule.current_version).to eq(version)
    expect(read.pluck("key")).to include("create_target")
  end

  it "only cancels the selected running attempt for an administrator" do
    check
    rule.view_grants.create!(resource: "checks", user_id: user.id)
    choice = read("cancel_check").fetch(0)
    path = "#{api}/checks/#{check.id}/cancel?"
    sign_in_as(user)
    expect(read(actor: user).pluck("key")).not_to include("cancel_check")
    post path + intent("cancel_check", choice, actor: user), as: :json
    expect(response).to have_http_status(:not_found)
    sign_in_as(admin)
    post path + intent("cancel_check", choice), as: :json
    expect(check.reload.state).to eq("cancelling")
    expect(read.pluck("key")).not_to include("cancel_check")
    post path + intent("cancel_check", choice), as: :json
    expect(response).to have_http_status(:not_found)
  end

  it "queues manual checks and rechecks and rejects a disabled rule" do
    version
    episode
    run = read("run").fetch(0)
    recheck = read("recheck").fetch(0)
    expect(recheck.fetch("type")).to eq("invariant_violation")
    post "#{api}/rules/#{rule.id}/checks?#{intent('run', run)}", as: :json
    expect(response.parsed_body).to include("state" => "queued")
    expect { post "#{api}/violations/#{episode.id}/recheck?#{intent('recheck', recheck)}", as: :json }
      .to change { rule.checks.where(rule_version: version, trigger_kind: "manual").count }.by(1)
    post "#{api}/rules/#{rule.id}/disable?#{intent('disable', run)}", as: :json
    expect(rule.reload).not_to be_enabled
    get "#{api}/rules/#{rule.id}"
    current = response.parsed_body.fetch("current")
    expect(read(current:)).to include(include("key" => "run", "disabled" => be_present))
    post "#{api}/rules/#{rule.id}/checks?#{intent('run', run)}", as: :json
    expect(response).to have_http_status(:not_found)
  end

  it "withdraws a classification on grant loss and plugin disablement" do
    episode
    rule.view_grants.create!(resource: "violations", user_id: user.id)
    grant = target.action_grants.create!(user_id: user.id, action: "acknowledge")
    sign_in_as(user)
    choice = read("disposition", actor: user).fetch(0)
    url = "#{api}/violations/#{episode.id}/disposition?#{intent('disposition', choice, actor: user)}"
    body = { decision: "waived", reason: "Reviewed" }
    grant.destroy!
    post url, params: body, as: :json
    expect(response).to have_http_status(:not_found)
    target.action_grants.create!(user_id: user.id, action: "acknowledge")
    plugin.update!(enabled: false)
    post url, params: body, as: :json
    expect(response).to have_http_status(:not_found)
    expect(episode.reload.disposition).to be_nil
    plugin.update!(enabled: true)
    post url, params: body, as: :json
    expect(episode.reload.disposition).to eq("waived")
    expect(read("disposition", actor: user)).to be_empty
  end
end
