require "rails_helper"
require "pg"
require "mysql2"

# Invoked explicitly by native-smoke. The databases, roles and grants live
# only for the lifetime of its disposable servers.
RSpec.describe "Shared invariant readers", type: :request do
  let(:admin) { Factories.user(admin: true) }
  let(:operator) { Factories.user(admin: false) }
  let(:context) { Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: admin) }
  let(:api) { "/api/v1/app/data_invariants" }
  let(:name) { "fixture_#{SecureRandom.hex(5)}" }
  let(:login) { { host: "127.0.0.1", port:, default_database: name, username: name, label: name } }
  let(:password) { SecureRandom.hex(16) }
  let(:credential) { CredentialStore::Credential.find(profile.credential_store_credential_id) }
  let(:draft) do
    { sql: "SELECT id FROM accounts", identity_columns: [ "id" ],
      pagination: { columns: [ "id" ], page_size: 2 },
      cursor: { strategy: "append_only", columns: [ "id" ], overlap: 0, reconcile_interval_seconds: 600 } }
  end

  before do
    %w[credential_store mysql_db_browser data_invariants].each { |plugin| PluginRecord.find_by!(name: plugin).update!(enabled: true) }
    sign_in_as(admin)
    expect(Rails.env).to be_test
    provision
    sql("CREATE TABLE accounts (id INTEGER PRIMARY KEY)")
    sql("INSERT INTO accounts VALUES (1), (4), (6), (8)")
    sql("GRANT SELECT ON accounts TO #{name}")
  end

  after { @owner&.close }

  def access(mode)
    patch "/api/v1/app/credential_store/credentials/#{credential.id}", as: :json,
      params: { credential: { invariant_access: mode, allowed_surfaces: %w[admin api] } }
    expect(response).to have_http_status(:ok)
  end

  def register
    access("checks")
    get "#{api}/targets"
    expect(response.parsed_body.fetch("connections")).to include(hash_including("id" => profile.id, "engine" => engine))
    post "#{api}/targets", params: { name:, adapter: engine, connection_id: profile.id }, as: :json
    expect(response).to have_http_status(:ok)
    DataInvariants::Target.find(response.parsed_body.dig("target", "id"))
  end

  def perform(check)
    DataInvariants::CheckJob.perform_now(check.id)
    check.reload
  end

  def publish(target, definition = draft)
    post "#{api}/targets/#{target.id}/rules", params: { name: "Missing owners", draft: definition }, as: :json
    expect(response.parsed_body.dig("test", "status")).to eq("ok"), response.body
    rule = target.rules.sole
    expect(rule).not_to be_enabled
    post "#{api}/rules/#{rule.id}/activate", params: { version_id: rule.current_version.id, operation: "full_reset" }, as: :json
    expect(rule.reload).to be_enabled, response.body
    rule
  end

  shared_examples "a shared reader" do
    it "previews a released rule on a compatible schema and masks evidence" do
      seed_pack
      pack = DataInvariants::RulePack.load(pack_id, version: 1)
      expect(pack.adapter).to eq(engine)
      release = File.join(DataInvariants::RulePack::ROOT, pack.id, "v1.json")
      entry = JSON.parse(File.read(release)).fetch("rules").find { |item| item.fetch("id") == rule_key }
      rule = register.rules.build
      result = DataInvariants::RuleTest.call(rule:, context:, adapter: engine, **entry.except("id").symbolize_keys)
      expect(result).to include(status: :ok, rows: 1)
      expect(result.fetch(:samples).sole.fetch(:evidence)).to eq([ "[redacted]" ] * entry.dig("settings", "evidence_columns").size)
    end

    it "uses a rotated password on queued work and stops before leasing a revoked reader" do
      rule = publish(register)
      queued = DataInvariants::Scheduler.manual!(rule, user: admin)
      fresh = SecureRandom.hex(16)
      PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: false)
      hide_const("MysqlDbBrowser")
      rotate(fresh)
      credential.reload.update!(payload: fresh, last_rotated_at: Time.current)
      expect(perform(queued)).to have_attributes(state: "completed", rows_processed: 4)
      episodes = rule.violations.order(:id).map(&:attributes)
      pending = DataInvariants::Scheduler.manual!(rule, user: admin)
      credential.update!(revoked_at: Time.current)
      expect { perform(pending) }.not_to change(credential.access_events.where(action: "lease"), :count)
      expect(pending).to have_attributes(outcome: "unknown", pages_completed: 0)
      expect(rule.violations.order(:id).map(&:attributes)).to eq(episodes)
      expect(ids).to eq([ 1, 4, 6, 8 ])
    end

    it "fences queued work and preserves episodes when rebinding to a different source" do
      target = register
      rule = publish(target)
      first = perform(DataInvariants::Scheduler.manual!(rule, user: admin))
      expect(first.state).to eq("completed")
      episodes = rule.violations.order(:id).map(&:attributes)
      pending = DataInvariants::Scheduler.manual!(rule, user: admin)
      replacement = DatabaseProfile.find(profile.id).dup
      replacement.update!(label: "Replacement", default_database: "#{name}_next")
      replace_database(replacement.default_database)
      sql("CREATE TABLE accounts (id INTEGER PRIMARY KEY)")
      sql("INSERT INTO accounts VALUES (1)")
      sql("GRANT SELECT ON accounts TO #{name}")
      url = "#{api}/targets/#{target.id}"
      params = { name:, connection_id: replacement.id }
      post url, params:, as: :json
      expect(response).to have_http_status(:not_found)
      expect(rule.reload).to be_enabled
      post url, params: params.merge(confirm_reset: true), as: :json
      expect(response).to have_http_status(:ok)
      expect(rule.reload).to be_connection_changed
      expect(perform(pending).state).to eq("disabled")
      post "#{api}/rules/#{rule.id}/versions", params: { expected_number: 1, draft: }, as: :json
      expect(rule.reload.current_version.number).to eq(2), response.body
      post "#{api}/rules/#{rule.id}/activate", params: { version_id: rule.current_version.id, operation: "full_reset" }, as: :json
      expect(rule.reload).to be_enabled
      expect(perform(DataInvariants::Scheduler.manual!(rule, user: admin))).to have_attributes(state: "completed", cursor_upper: [ 1 ])
      expect(rule.violations.order(:id).limit(4).map(&:attributes)).to eq(episodes)
      expect(rule.violations.pluck(:identity_generation)).to match_array([ 1, 1, 1, 1, 2 ])
      expect(ids).to eq([ 1 ])
    end

    it "files only after opt-in and links repeat detections to one test Job" do
      rule = publish(register)
      repo = Factories.repository(user: admin)
      job = Factories.job_record(repository: repo)
      sink = instance_double(Syrus::Host::DirectJobCreator)
      allow(Syrus::Host::DirectJobCreator).to receive(:new).and_return(sink)
      allow(sink).to receive(:call).and_return(double(success?: true, job:))
      expect(perform(DataInvariants::Scheduler.manual!(rule, user: admin)).state).to eq("completed")
      expect(sink).not_to have_received(:call)
      settings = { repository_id: repo.id, requested_outcome: "investigate", prompt_template: "Review {{rule}}",
        max_violations: 5, max_evidence_bytes: 512, grouping_key: "rule", confirmations: 2,
        minimum_age_seconds: 0, cooldown_seconds: 60, max_active_jobs: 1 }
      post "#{api}/rules/#{rule.id}/job_policy", params: { mode: "automatic", settings: }, as: :json
      expect(response).to have_http_status(:ok)
      2.times do
        expect(perform(DataInvariants::Scheduler.manual!(rule, user: admin)).state).to eq("completed")
        expect(DataInvariants::JobLink.where(job_id: job.id).pluck(:violation_id)).to match_array(rule.violations.ids)
      end
      expect(sink).to have_received(:call).with(repository: repo, title: rule.name, prompt_text: include(rule.name)).once
      expect(ids).to eq([ 1, 4, 6, 8 ])
    end

    it "allows a scoped preview through the app without granting connection management" do
      target = register
      target.action_grants.create!(user_id: operator.id, action: "test")
      sign_in_as(operator)
      path = "/data_invariants/targets/#{target.id}"
      get "/api/v1/app/sidebar_pages"
      expect(response.parsed_body.fetch("pages")).to include(hash_including("path" => "/data_invariants"))
      get path
      expect(response).to have_http_status(:ok)
      url = "/api/v1/app#{path}"
      get url
      expect(response.parsed_body.fetch("target").keys).not_to include("connections", "management_path", "connection_id")
      post "#{url}/test", params: { draft: }, as: :json
      expect(response.parsed_body).to include("status" => "ok", "rows" => 2, "stable_order" => "observed")
      expect(response.parsed_body.fetch("warnings")).not_to include("check_adapter_explain_support")
      post "#{url}/test", params: { draft: draft.merge(sql: "DELETE FROM accounts") }, as: :json
      expect(response.parsed_body.fetch("status")).not_to eq("ok")
      post url, params: { name: "Changed", connection_id: profile.id }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(target.reload.name).to eq(name)
      expect(target.rules).to be_empty

      management_url = "/api/v1/app/admin/mysql_connections/#{profile.id}"
      rename = { mysql_connection: { engine:, label: "Renamed reader" } }
      patch management_url, params: rename, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("error", "code")).to eq("forbidden")
      expect(Syrus::Host::DatabaseProfiles.find(profile.id, context:).label).to eq(name)

      sign_in_as(admin)
      patch management_url, params: rename, as: :json
      expect(response).to have_http_status(:ok)
      expect(Syrus::Host::DatabaseProfiles.find(profile.id, context:).label).to eq("Renamed reader")
      expect(ids).to eq([ 1, 4, 6, 8 ])
    end

    it "reopens a lost keyset reader at the last committed page" do
      rule = publish(register, draft.except(:cursor))
      check = DataInvariants::Scheduler.manual!(rule, user: admin)
      # Interrupt the real socket only after the checkpoint transaction returns.
      allow(DataInvariants::CheckPages).to receive(:new).and_wrap_original do |build, *args|
        build.call(*args).tap do |pages|
          allow(pages).to receive(:persist!).and_wrap_original do |persist, **attributes|
            persist.call(**attributes)
            disconnect_reader if attributes[:pages_completed] == 1
          end
        end
      end
      expect(perform(check)).to have_attributes(state: "queued", rows_processed: 2, pages_completed: 1)
      expect(check.page_checkpoint).to include("key" => [ 4 ], "retried" => true)
      sql("INSERT INTO accounts VALUES (2), (5)")
      expect(perform(check)).to have_attributes(state: "completed", rows_processed: 5)
      expect(check.occurrences.count).to eq(5)
      expect(rule.violations.pluck(:identity_values).map { |value| JSON.parse(value).fetch("id") }).to match_array([ 1, 4, 5, 6, 8 ])
      expect(ids).to eq([ 1, 2, 4, 5, 6, 8 ])
    end

    it "resumes a frozen interval, probes old identities and reconciles late arrivals" do
      target = register
      rule = publish(target)
      target.update!(runtime_limits: { "pages" => 1 })
      partial = perform(DataInvariants::Scheduler.manual!(rule, user: admin))
      expect(partial).to have_attributes(state: "failed", pages_completed: 1, cursor_upper: [ 8 ])
      expect(partial.page_checkpoint.fetch("key")).to eq([ 4 ])
      target.update!(runtime_limits: {})
      sql("INSERT INTO accounts VALUES (10)")
      resumed = perform(DataInvariants::Scheduler.manual!(rule, user: admin, operation: "resume", from_check_id: partial.id))
      expect(resumed).to have_attributes(state: "completed", rows_processed: 4, cursor_upper: [ 8 ])
      expect(rule.violations.unresolved.count).to eq(4)
      sql("DELETE FROM accounts WHERE id = 1")
      sql("INSERT INTO accounts VALUES (2)")
      delta = perform(DataInvariants::Scheduler.manual!(rule, user: admin))
      expect(delta).to have_attributes(state: "completed", cursor_lower: [ 8 ], cursor_upper: [ 10 ], rows_processed: 1)
      expect(rule.violations.first.resolution_reason).to eq("targeted check #{delta.id}")
      sql("DELETE FROM accounts WHERE id = 4")
      DataInvariants::Scheduler.schedule_due!
      full = perform(rule.checks.last)
      expect(full).to have_attributes(trigger_kind: "reconciliation", state: "completed", rows_processed: 4)
      expect(rule.violations.where(resolution_reason: "complete check #{full.id}").count).to eq(1)
      expect(rule.violations.unresolved.count).to eq(4)
      expect(perform(DataInvariants::Scheduler.due!(rule))).to have_attributes(trigger_kind: "scheduled", state: "completed", cursor_lower: [ 10 ])
      expect(ids).to eq([ 2, 6, 8, 10 ])
    end
  end

  context "with MySQL" do
    let(:engine) { "mysql" }
    let(:pack_id) { "syrus_core" }
    let(:rule_key) { "connection_port" }

    def seed_pack
      sql("CREATE TABLE mysql_connections (id INTEGER PRIMARY KEY, port INTEGER)")
      sql("GRANT SELECT ON mysql_connections TO #{name}")
      sql("INSERT INTO mysql_connections VALUES (1, 0), (2, 3306)")
    end

    def disconnect_reader
      id = sql("SELECT id FROM information_schema.processlist WHERE user = '#{name}'").to_a.sole.fetch("id")
      sql("KILL CONNECTION #{Integer(id)}")
    end

    def rotate(value) = sql("ALTER USER #{name} IDENTIFIED BY '#{value}'")

    def replace_database(database)
      sql("CREATE DATABASE #{database}")
      sql("USE #{database}")
    end

    it "registers Syrus separately and stages its smoke pack without an external binding" do
      sql("CREATE TABLE jobs (id INTEGER PRIMARY KEY)")
      sql("INSERT INTO jobs VALUES (-1), (2)")
      sql("GRANT SELECT ON jobs TO #{name}")
      allow(DataInvariants::Database::LocalMysql).to receive(:primary).and_return(
        adapter: "mysql2", host: "127.0.0.1", port:, database: name, username: "writer")
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("SYRUS_INVARIANTS_READER_CREDENTIAL_ID").and_return(credential.id.to_s)
      expect(Syrus::Host::DatabaseProfiles).not_to receive(:connections)
      pack = DataInvariants::RulePack.load("syrus_smoke", version: 1)
      expect(DataInvariants::Target.count).to eq(0)
      post "#{api}/targets", params: { name: "Syrus", adapter: "syrus" }, as: :json
      target = DataInvariants::Target.sole
      expect(target).to have_attributes(connection_id: nil, credential_id: nil, adapter: "syrus")
      expect(DataInvariants::ProfileMigration.new(user: admin).call).to be_empty
      version = pack.install!(target:, context:).sole
      expect(version.evaluation).not_to have_key("connection_id")
      rule = version.rule
      expect(rule).not_to be_enabled
      expect(rule.job_mode).to eq("disabled")
      expect(DataInvariants::Scheduler.due!(rule)).to be_nil
      DataInvariants::RuleActivation.new(rule, context).activate!(version_id: version.id, operation: "full_reset")
      expect(perform(DataInvariants::Scheduler.due!(rule.reload))).to have_attributes(state: "completed", violation_count: 1)
      expect(sql("SELECT id FROM jobs ORDER BY id").map { |row| row.fetch("id") }).to eq([ -1, 2 ])
    end

    let(:port) { Integer(ENV.fetch("BROWSER_MYSQL_PORT")) }
    let(:profile) do
      Syrus::Host::MysqlConnection.create!(**login).tap do |connection|
        MysqlDbBrowser::CredentialMaterial.store!(connection, password, user: admin, scope_type: "instance")
      end
    end

    def sql(statement) = @owner.query(statement)
    def ids = sql("SELECT id FROM accounts ORDER BY id").map { |row| row.fetch("id") }

    def provision
      @owner = Mysql2::Client.new(host: "127.0.0.1", port:, username: "root")
      expect(File.realpath(sql("SELECT @@datadir AS dir").first.fetch("dir"))).to eq(File.realpath(File.join(ENV.fetch("BROWSER_FIXTURE_ROOT"), "mysql")))
      sql("CREATE DATABASE #{name}")
      sql("USE #{name}")
      sql("CREATE USER #{name} IDENTIFIED BY '#{password}'")
    end

    include_examples "a shared reader"
  end

  context "with PostgreSQL" do
    let(:engine) { "postgresql" }
    let(:pack_id) { "syrus_operational_postgresql" }
    let(:rule_key) { "proved_unreachable" }

    def seed_pack
      table = "work_engine_reconciler_activity_events"
      sql("CREATE TABLE #{table} (issue_kind VARCHAR(100), occurred_at TIMESTAMP)")
      sql("GRANT SELECT ON #{table} TO #{name}")
      sql("INSERT INTO #{table} VALUES ('closed_job_requested_work_intent', CURRENT_TIMESTAMP), ('other', CURRENT_TIMESTAMP)")
    end

    def disconnect_reader
      sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '#{name}'")
    end

    def rotate(value) = sql("ALTER USER #{name} PASSWORD '#{value}'")

    def replace_database(database)
      sql("CREATE DATABASE #{database}")
      @owner.close
      @owner = PG.connect(host: "127.0.0.1", port:, user: "postgres", sslmode: "verify-full", dbname: database)
    end

    let(:port) { Integer(ENV.fetch("BROWSER_PG_PORT")) }
    let(:profile) do
      saved = MysqlDbBrowser::PostgresqlProfile.new(context).save(id: nil, attributes: login.merge(default_schema: "public"),
        password:) { { scope_type: "instance" } }
      Syrus::Host::DatabaseProfiles.find(saved.fetch(:id), context:)
    end

    def sql(statement) = @owner.exec(statement)
    def ids = sql("SELECT id FROM accounts ORDER BY id").column_values(0).map(&:to_i)

    def provision
      options = { host: "127.0.0.1", port:, user: "postgres", sslmode: "verify-full" }
      PG.connect(**options, dbname: "postgres") do |db|
        expect(db.exec("SHOW data_directory").getvalue(0, 0)).to eq(File.realpath(File.join(ENV.fetch("BROWSER_FIXTURE_ROOT"), "pg")))
        db.exec("CREATE DATABASE #{name}")
      end
      @owner = PG.connect(**options, dbname: name)
      sql("CREATE USER #{name} PASSWORD '#{password}'")
      sql("REVOKE CREATE ON SCHEMA public FROM PUBLIC")
      sql("REVOKE TEMP ON DATABASE #{name} FROM PUBLIC")
    end

    include_examples "a shared reader"
  end
end
