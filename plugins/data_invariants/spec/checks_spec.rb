require "rails_helper"
require_relative "support/external_reader"
require_relative "support/postgresql_commands"
require "pg"

RSpec.describe DataInvariants::CheckJob, type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include_context "responsive PostgreSQL connection"

  let(:admin) { Factories.user(admin: true) }
  let(:context) { Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: admin) }
  let(:headers) { { "Authorization" => "Bearer #{admin.generate_api_token!}" } }
  let(:path) { "/api/v1/admin/data_invariants" }
  include_context "authorized external invariant reader"
  let(:engine) { "postgresql" }
  let(:rule) { target.rules.create!(name: "Owners", max_rows: 2) }
  let(:client) { double("PostgreSQL") }
  let(:rows) { [ { "id" => 7 }, { "id" => 9 } ] }
  let(:seeks) { [] }
  let(:check) { DataInvariants::Scheduler.manual!(rule, user: admin) }

  before do
    %w[credential_store data_invariants].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
    adapter = target.database(context: context)
    allow(DataInvariants::Database).to receive(:for).and_call_original
    allow(DataInvariants::Database).to receive(:for).with(target, any_args).and_return(adapter)
    # Reuse the driver's two-pass fixture for the activation preview.
    allow(adapter).to receive(:preview) do |sql, binds:, timeout_ms:, on_columns:, **, &block|
      adapter.verify(sql, binds: binds, timeout_ms: timeout_ms, on_columns: on_columns, &block)
    end
    allow(adapter).to receive(:verify) do |_, on_columns:, **|
      2.times { |pass| on_columns.call([ "id" ], pass) }
      source
    end
    DataInvariants::RuleVersions.publish!(rule: rule, context: context, expected_number: 0,
      adapter: "postgresql", sql: "SELECT id FROM accounts WHERE id > ?",
      identity_columns: [ "id" ], parameters: [ { "name" => "start", "type" => "integer", "value" => 3 } ],
      cursor: { "columns" => [ "id" ], "parameters" => [ "start" ] },
      pagination: { "columns" => [ "id" ], "page_size" => 1 }, consistency: "snapshot")
    DataInvariants::RuleActivation.new(rule, context).activate!(version_id: rule.current_version.id, operation: "full_reset")
    rule.reload

    # Exercise the snapshot, bind and result paths without a live external server.
    allow(adapter).to receive(:with_client).and_yield(client, source)
    allow(client).to receive(:send_query)
    allow(client).to receive(:type_map_for_results=)
    allow(client).to receive(:set_single_row_mode)
    allow(client).to receive(:send_query_params) do |_, binds|
      seeks << binds[-2].fetch(:value)&.to_i
      result = double("result", fields: [ "id" ], check: true, clear: nil)
      allow(result).to receive(:each) do |&block|
        rows.select { |row| !seeks.last || row["id"] > seeks.last }.first(binds.last.fetch(:value).to_i).each(&block)
      end
      allow(client).to receive(:get_result).and_return(result, nil)
    end
  end

  {
    PG::UndefinedColumn => "schema_drift",
    PG::UndefinedFunction => "schema_drift",
    PG::DatatypeMismatch => "schema_drift",
    PG::SyntaxError => "invalid_query"
  }.each do |exception, code|
    it "suspends a rule on #{exception} and exposes redacted recovery instructions" do
      allow(client).to receive(:send_query_params).and_raise(exception, "private diagnostic")
      described_class.perform_now(check.id)
      expect(check.reload.outcome).to eq("unknown")
      expect(rule.reload.state).to eq("invalid")
      get "#{path}/rules", headers: headers
      expect(response.parsed_body.fetch("rules").sole).to include("observability" => "suspended",
        "invalid_reason" => { "code" => code, "version_id" => check.rule_version_id }, "recovery" => be_present)
      expect(response.body).not_to include("private", "SELECT", "credential_id")
      expect { DataInvariants::Callbacks.on_tick }.not_to change(rule.checks, :count)
    end
  end

  it "requires a fresh successful test to recover after credential revocation" do
    credential.update!(revoked_at: Time.current)
    described_class.perform_now(check.id)
    expect(rule.reload.invalid_reason.fetch("code")).to eq("missing_credentials")
    expect(seeks).to be_empty
    expect { rule.update!(enabled: true) }.to raise_error(ActiveRecord::RecordInvalid)
    credential.update!(revoked_at: nil)
    restored = source.with(revision: source.revision.with(credential_updated_at: credential.updated_at))
    adapter = target.database(context: context)
    allow(adapter).to receive(:preview) do |_, on_columns:, **|
      2.times { |pass| on_columns.call([ "id" ], pass) }
      restored
    end
    DataInvariants::RuleActivation.new(rule, context).activate!(version_id: check.rule_version_id, operation: "resume")
    expect(rule.reload).to have_attributes(state: "enabled", invalid_reason: nil)
  end

  it "lets an administrator stop queued checks through the UI with a chat-only credential" do
    sign_in_as(admin)
    queued = check
    credential.update!(allowed_surfaces: [ "chat" ])
    post "/api/v1/app/admin/data_invariants/rules/#{rule.id}/disable"
    expect(response).to have_http_status(:ok)
    expect(rule.reload.state).to eq("disabled")
    expect(queued.reload.state).to eq("disabled")
  end

  it "keeps the live version until the publishing chat can run the replacement" do
    publisher = Factories.user(admin: false)
    chat = ChatSession.create!(user: publisher)
    publishing = McpToolContext.from_chat_session(chat)
    %w[edit test].each { |action| target.action_grants.create!(user_id: publisher.id, action: action) }
    original = rule.active_version
    candidate = DataInvariants::RuleVersions.publish!(rule: rule, context: publishing, expected_number: 1,
      **DataInvariants::RuleDefinition.published_options(original))
    activate = -> { DataInvariants::RuleActivation.new(rule, context).activate!(version_id: candidate.id, operation: "full_reset") }
    queued = check
    expect(&activate).to raise_error(DataInvariants::RuleActivation::Invalid)
    expect(rule.reload.active_version).to eq(original)
    expect(queued.reload.state).to eq("queued")

    target.action_grants.create!(user_id: publisher.id, action: "run")
    # Keep the simulated PostgreSQL source revision fixed while isolating surface permissions.
    credential.update_columns(allowed_surfaces: [ "admin" ])
    expect(&activate).to raise_error(DataInvariants::RuleActivation::Invalid)
    expect(rule.reload.active_version).to eq(original)
    credential.update_columns(allowed_surfaces: [])
    activate.call
    DataInvariants::Scheduler.schedule_due!
    scheduled = rule.checks.find_by!(trigger_kind: "scheduled")
    expect(scheduled).to have_attributes(user_id: publisher.id, rule_version: candidate)
    expect(scheduled.runtime_usage.fetch("chat_session_id")).to eq(chat.id)
    # The publishing chat authorizes the read and the scheduled API grant leases it.
    credential.update_columns(allowed_surfaces: %w[chat api])
    allow(DataInvariants::Database).to receive(:for).and_call_original
    allow(client).to receive(:set_notice_processor)
    allow(PG).to receive(:connect).and_yield(client)
    described_class.perform_now(scheduled.id)
    expect(scheduled.reload.state).to eq("completed")
    leases = credential.access_events.where(action: "lease", tool_name: "database.scheduled_read")
    expect(leases).not_to be_empty
    expect(leases).to all(have_attributes(chat_session_id: chat.id, user_id: publisher.id))
  end

  it "serves the same lifecycle controls to signed-in administrators" do
    sign_in_as(admin)
    base = "/api/v1/app/admin/data_invariants/rules"
    get base
    expect(response.parsed_body.fetch("rules").sole).to include("state" => "enabled")
    post "#{base}/#{rule.id}/disable"
    expect(response.parsed_body.fetch("rule")).to include("state" => "disabled")
    post "#{base}/#{rule.id}/activate", params: { operation: "resume", version_id: rule.active_version_id }, as: :json
    expect(response.parsed_body.fetch("rule")).to include("state" => "enabled")
  end

  it "fences a running check even if the rule resumes before its statement finishes" do
    allow(client).to receive(:send_query).with("ROLLBACK") do
      DataInvariants::RuleActivation.disable!(rule)
      DataInvariants::RuleActivation.new(rule, context).activate!(version_id: rule.active_version_id, operation: "resume")
    end
    described_class.perform_now(check.id)
    expect(check.reload).to have_attributes(state: "disabled", outcome: "unknown", failure: { "code" => "rule_disabled" })
    expect(rule.reload).to be_enabled
  end

  it "claims each due interval once, jitters on the consumed plugin queue and keeps manual cadence independent" do
    expect(described_class.queue_name).to eq("plugin_data_invariants_maintenance")
    expect { 2.times { DataInvariants::Callbacks.on_tick } }.to have_enqueued_job(described_class).once
    scheduled = rule.checks.sole
    expect(scheduled).to have_attributes(trigger_kind: "scheduled", user_id: admin.id, rule_version: rule.current_version)
    expect(scheduled.scheduled_at).to be_between(scheduled.created_at - 1.second, scheduled.created_at + 30.seconds)
    scheduled.cancel!
    check.cancel!
    DataInvariants::Callbacks.on_tick
    expect(rule.checks.count).to eq(2)
    scheduled.update_columns(created_at: 2.hours.ago)
    expect { DataInvariants::Callbacks.on_tick }.to change(rule.checks, :count).by(1)
  end

  it "adds no target reads for scheduling jitter beyond manual admission" do
    target_reads = lambda do |&schedule|
      reads = []
      capture = lambda do |*, payload|
        reads << payload[:sql] if payload[:sql].match?(/SELECT .*FROM .*data_invariants_targets/i)
      end
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record", &schedule)
      reads.size
    end
    baseline = target_reads.call { check }
    check.cancel!
    expect(target_reads.call { DataInvariants::Scheduler.schedule_due! }).to be <= baseline
    expect(rule.checks.where(trigger_kind: "scheduled").sole).to be_present
  end

  it "honors cancellation while waiting for replica observations" do
    time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { time }
    allow(client).to receive(:block) do |seconds|
      expect(seconds).to be_positive.and(be <= DataInvariants::RuntimeBudget::POLL_INTERVAL)
      time += seconds
      DataInvariants::Check.find(check.id).cancel!
      false
    end
    described_class.perform_now(check.id)
    expect(check.reload.state).to eq("cancelled")
    expect(seeks).to be_empty
  end

  it "batches the latest scheduled checks for rules that are not due" do
    version = rule.current_version
    DataInvariants::Scheduler.due!(rule)
    reads = lambda do
      queries = []
      capture = lambda do |*, payload|
        queries << payload[:sql] if payload[:sql].match?(/SELECT .*data_invariants_(rules|checks)/i)
      end
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        expect { DataInvariants::Callbacks.on_tick }.not_to have_enqueued_job(described_class)
      end
      queries.size
    end
    baseline = reads.call
    12.times do |index|
      sibling = target.rules.create!(name: "Sibling #{index}", max_rows: rule.max_rows)
      sibling.versions.build(version.attributes.slice("sql", "number", "evaluation")).save!(context: :publication)
      DataInvariants::RuleActivation.new(sibling, context).activate!(version_id: sibling.current_version.id, operation: "full_reset")
      DataInvariants::Scheduler.due!(sibling).cancel!
    end
    expect(reads.call).to be <= baseline
  end

  it "rechecks a shared PostgreSQL grant before committing a resumed page" do
    adapter = target.database(context:)
    allow(adapter).to receive(:with_client).and_call_original
    allow(client).to receive(:set_notice_processor)
    expect(PG).to receive(:connect).with(hash_including(sslmode: "verify-full", options: /default_transaction_read_only=on/)).and_yield(client)
    check.update!(pages_completed: 1, rows_processed: 1, violation_count: 1,
      page_checkpoint: { "key" => [ 7 ] }, cursor_upper: [ 7 ])
    allow(rows).to receive(:select).and_wrap_original do |original, &predicate|
      credential.update!(allowed_tools: [ "data_invariants" ])
      original.call(&predicate)
    end
    described_class.perform_now(check.id)
    expect(seeks).to eq([ 7 ])
    expect(check.reload).to have_attributes(outcome: "unknown", pages_completed: 1, cursor_upper: [ 7 ],
      page_checkpoint: { "key" => [ 7 ] })
    expect(check.occurrences).to be_empty
    expect(credential.access_events.order(:id).pluck(:action)).to eq(%w[lease revoke])
  end

  it "runs a manual check on one snapshot and exposes progress without row data" do
    post "#{path}/rules/#{rule.id}/checks", headers: headers
    expect(response).to have_http_status(:accepted)
    record = rule.checks.sole
    expect(record).to have_attributes(trigger_kind: "manual", outcome: "unknown", target: target)
    2.times { described_class.perform_now(record.id) }
    expect(seeks).to eq([ nil, 7 ])
    expect(client).to have_received(:send_query).with("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY").once
    expect(record.reload).to have_attributes(outcome: "violations", pages_completed: 2, rows_processed: 2,
      violation_count: 2, bytes_processed: rows.sum { |row| row.to_json.bytesize }, cursor_lower: [ 3 ], cursor_upper: [ 9 ],
      started_at: be_present, finished_at: be_present, server_time: Time.at(123456),
      observations: { "available" => true, "replica" => true, "replay_epoch" => "123450", "lag_seconds" => 6.0 })
    get "#{path}/checks/#{record.id}", headers: headers
    expect(response.parsed_body.fetch("check")).to include("outcome" => "violations")
    expect(response.body).not_to include("cursor", "page_checkpoint", "SELECT", "private")
  end

  it "bounds physical reads including lookahead and stops before a page past the budget" do
    target.update!(runtime_limits: { pages: 1, query_ms: 1500 })
    described_class.perform_now(check.id)
    expect(check.reload).to have_attributes(state: "failed", pages_completed: 1, outcome: "unknown",
      failure: { "code" => "limit_exceeded" })
    expect(check.runtime_usage).to include("connections" => 1, "rows" => 2, "pages" => 1, "statements" => 2)
    expect(client).to have_received(:send_query).with("SET LOCAL statement_timeout = 1500")
    expect(seeks).to eq([ nil ])
    expect(rule.reload).to be_enabled
  end

  it "does not grant a new connection or elapsed budget on retry" do
    target.update!(runtime_limits: { connections: 1 })
    check.update!(runtime_usage: { connections: 1 })
    expired = DataInvariants::Scheduler.manual!(rule, user: admin)
    expired.update!(first_started_at: 11.minutes.ago)
    [ check, expired ].each do |record|
      described_class.perform_now(record.id)
      expect(record.reload.failure).to eq("code" => "limit_exceeded")
    end
    expect(client).not_to have_received(:send_query)
  end

  it "defers excess starts without consuming a connection or duplicating delivery" do
    target.update!(runtime_limits: { starts_per_minute: 1 })
    described_class.perform_now(check.id)
    other = DataInvariants::Scheduler.manual!(rule, user: admin)
    expect { 2.times { described_class.perform_now(other.id) } }.to have_enqueued_job(described_class).with(other.id).once
    expect(other.reload).to have_attributes(state: "queued", runtime_usage: { "deferrals" => 1 },
      failure: { "code" => "rate_limited" })
    expect(other.scheduled_at).to be_between(29.seconds.from_now, 61.seconds.from_now)
    other.cancel!
    expect(other.reload.state).to eq("cancelled")
  end

  it "backs off under pool pressure and eventually releases the reservation" do
    allow(DataInvariants::Check.connection_pool).to receive(:stat).and_return(waiting: 1)
    4.times do
      check.update!(scheduled_at: 1.second.ago)
      described_class.perform_now(check.id)
      check.reload
    end
    expect(check).to have_attributes(state: "skipped", failure: { "code" => "pool_pressure" })
    expect(seeks).to be_empty
  end

  it "defers lagging replicas before reading candidates and filters status fields" do
    target.update!(runtime_limits: { max_lag_seconds: 5 })
    observation.merge!("position" => "A/FF", "extra" => "private")
    described_class.perform_now(check.id)
    expect(check.reload).to have_attributes(state: "queued", failure: { "code" => "replica_pressure" })
    expect(check.observations).to include("lag_seconds" => 6, "position" => "A/FF")
    expect(check.observations.to_json).not_to include("private")
    expect(seeks).to be_empty
  end

  [ true, false ].each do |recovered|
    it "allows three lag deferrals then #{recovered ? 'completes on recovery' : 'skips under persistent pressure'}" do
      target.update!(runtime_limits: { max_lag_seconds: 5 })
      3.times do |index|
        described_class.perform_now(check.id)
        expect(check.reload.state).to eq("queued")
        expect(check.runtime_usage).to include("connections" => index + 1, "deferrals" => index + 1)
        travel_to(check.scheduled_at + 1.second)
      end
      expect(seeks).to be_empty
      observation["replay_epoch"] = "123455" if recovered
      described_class.perform_now(check.id)
      expect(check.reload.runtime_usage).to include("connections" => 4)
      expect(check.state).to eq(recovered ? "completed" : "skipped")
      expect(check.failure).to eq(recovered ? nil : { "code" => "replica_pressure" })
    ensure
      travel_back
    end
  end

  it "honors an explicit connection cap during lag backoff" do
    target.update!(runtime_limits: { max_lag_seconds: 5, connections: 1 })
    described_class.perform_now(check.id)
    travel_to(check.reload.scheduled_at + 1.second) { described_class.perform_now(check.id) }
    expect(check.reload.failure).to eq("code" => "limit_exceeded")
    expect(check.runtime_usage).to include("connections" => 1)
  end

  it "samples aggregate work and recurrence without exporting row or credential labels" do
    described_class.perform_now(check.id)
    rule.violations.first.resolve!(reason: "confirmed")
    described_class.perform_now(DataInvariants::Scheduler.manual!(rule, user: admin).id)
    pending = DataInvariants::Scheduler.manual!(rule, user: admin)
    pending.update!(scheduled_at: 1.minute.ago)
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    sampler = DataInvariants::MetricsSampler
    sampler.sample!
    values = Rails.cache.read(sampler::CACHE_KEY)
    expect(values).to include(checks_due: 1, checks_running: 0, checks_failed: 0, violations_open: 2,
      violations_recurring: 1, scan_lag_seconds: be >= 60, cursor_age_seconds: be >= 0,
      "pages" => 4, "rows" => 6, "bytes" => be_positive, "query_ms" => be_positive, "deferrals" => 0)
    expect(values.values).to all(be_a(Numeric))
    Syrus::Host::Installer.sync!
    expect(Syrus::Metrics.samplers).to include(sampler)
    sampler.refresh_gauges!
    rendered = Syrus::Metrics.render.lines.grep(/^syrus_data_invariants_/)
    expect(rendered.size).to eq(values.size)
    expect(rendered.join).not_to include("{", "private", "Reports", "Owners")
    Rails.cache.delete(sampler::CACHE_KEY)
    sampler.refresh_gauges!
    expect(Syrus::Metrics.render.lines.grep(/^syrus_data_invariants_/)).to be_empty
  end

  it "stops a long stream on cancellation before delivering the next row" do
    check.start!
    budget = DataInvariants::RuntimeBudget.new(target, check)
    time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { time }
    expect do
      budget.query(5000) do
        budget.row!(rows.first)
        DataInvariants::Check.find(check.id).cancel!
        time += DataInvariants::RuntimeBudget::POLL_INTERVAL
        budget.row!(rows.last)
      end
    end.to raise_error(DataInvariants::Database::Rejected)
    expect(budget.usage["rows"]).to eq(1)
    expect(check.reload.pages_completed).to eq(0)
  end

  it "keeps bound and inline values out of debug logs and slow SQL samples" do
    samples = []
    performance = Syrus::Host::PerformanceLogging
    allow(performance).to receive(:enabled?).and_return(true)
    allow(performance).to receive(:slow_sql_threshold_ms).and_return(0)
    allow(performance).to receive(:emit) { |event| samples << event.fetch("sql", nil) }
    output = StringIO.new
    logger = ActiveSupport::Logger.new(output)
    allow(ActiveRecord::Base).to receive(:logger).and_return(logger)
    check.update!(cursor_lower: [ 928374 ], cursor_upper: [ 928375 ], page_checkpoint: { "key" => [ 928376 ] })
    DataInvariants::Check.with_connection do |connection|
      connection.unprepared_statement do
        check.update!(page_checkpoint: { "key" => [ "inline_sentinel" ] })
        version = rule.versions.build(number: 2, sql: "SELECT id FROM sql_sentinel",
          evaluation: rule.current_version.evaluation.merge("parameters" => [ "bind_sentinel" ]))
        version.save!(context: :publication)
      end
    end
    expect(check.reload.page_checkpoint).to eq("key" => [ "inline_sentinel" ])
    [ output.string, samples.join ].each do |log|
      expect(log).to include("data_invariants_checks")
      expect(log).not_to match(/92837[456]|inline_sentinel|sql_sentinel|bind_sentinel/)
    end
  end

  it "keeps SQL, bind values and seek keys out of record inspection" do
    check.update!(cursor_lower: [ 928374 ], cursor_upper: [ 928375 ], page_checkpoint: { "key" => [ 928376 ] })
    expect(check.inspect).not_to match(/92837[456]/)
    expect(check.rule_version.inspect).not_to include("SELECT", "parameters")
  end

  it "only passes after a complete empty result" do
    rows.clear
    described_class.perform_now(check.id)
    expect(check.reload.outcome).to eq("passing")
  end

  it "retains completed pages and reports unknown on budget exhaustion" do
    rows << { "id" => 11 }
    described_class.perform_now(check.id)
    expect(check.reload).to have_attributes(outcome: "unknown", pages_completed: 2, failure: { "code" => "limit_exceeded" })
    expect(check.runtime_usage).to include("truncated" => true)
  end

  it "honors cancellation during the read even if no violations are returned" do
    allow(client).to receive(:set_single_row_mode) do
      other = DataInvariants::Scheduler.manual!(rule, user: admin)
      expect(DataInvariants::Check.find(check.id).cancel!.state).to eq("cancelling")
      described_class.perform_now(other.id)
      expect(other.reload.failure).to eq("code" => "target_busy")
    end
    rows.clear
    described_class.perform_now(check.id)
    expect(check.reload).to have_attributes(state: "cancelled", outcome: "unknown")
  end

  it "keeps the target occupied across disable and re-enable until the read returns" do
    plugin = PluginRecord.find_by!(name: "data_invariants")
    queued = DataInvariants::Scheduler.manual!(rule, user: admin)
    rows.clear
    allow(client).to receive(:set_single_row_mode) do
      plugin.update!(enabled: false)
      expect(queued.reload).to have_attributes(state: "disabled", finished_at: be_present)
      expect(check.reload).to have_attributes(state: "disabling", outcome: "unknown", finished_at: nil)
      plugin.update!(enabled: true)
      other = DataInvariants::Scheduler.manual!(rule, user: admin)
      described_class.perform_now(other.id)
      expect(other.reload.failure).to eq("code" => "target_busy")
    end
    described_class.perform_now(check.id)
    expect(check.reload).to have_attributes(state: "disabled", outcome: "unknown", finished_at: be_present,
      failure: { "code" => "plugin_disabled" })
    expect(seeks).to eq([ nil ])
  end

  it "rejects queued checks even when the disable job arrives after re-enablement" do
    plugin = PluginRecord.find_by!(name: "data_invariants")
    scheduled = DataInvariants::Scheduler.due!(rule)
    plugin.update!(enabled: false)
    plugin.update!(enabled: true)
    fresh = DataInvariants::Scheduler.manual!(rule, user: admin)
    PluginLifecycleJob.perform_now(plugin.name, "on_disable")

    described_class.perform_now(scheduled.id)
    expect(seeks).to be_empty
    expect(scheduled.reload).to have_attributes(state: "disabled", outcome: "unknown",
      failure: { "code" => "plugin_disabled" })
    rows.clear
    described_class.perform_now(fresh.id)
    expect(fresh.reload.outcome).to eq("passing")
  end

  it "cannot pass an empty read spanning both toggles before lifecycle delivery" do
    plugin = PluginRecord.find_by!(name: "data_invariants")
    rows.clear
    allow(client).to receive(:send_query).with("ROLLBACK") do
      plugin.update!(enabled: false)
      plugin.update!(enabled: true)
      PluginLifecycleJob.perform_now(plugin.name, "on_disable")
    end
    described_class.perform_now(check.id)
    expect(check.reload).to have_attributes(state: "disabled", pages_completed: 1, outcome: "unknown",
      finished_at: be_present, failure: { "code" => "plugin_disabled" })
  end

  it "preserves completed checks when the plugin is disabled" do
    rows.clear
    described_class.perform_now(check.id)
    expect(check.reload.outcome).to eq("passing")
    expect { PluginRecord.find_by!(name: "data_invariants").update!(enabled: false) }
      .not_to change { check.reload.attributes }
  end

  it "rolls back the stop requests with a failed disable transaction" do
    plugin = PluginRecord.find_by!(name: "data_invariants")
    check
    plugin.transaction(requires_new: true) do
      plugin.update!(enabled: false)
      expect(check.reload.state).to eq("disabled")
      raise ActiveRecord::Rollback
    end
    expect(check.reload.state).to eq("queued")
  end

  it "acknowledges a disable request after the final empty page without passing" do
    rows.clear
    allow(client).to receive(:send_query).with("ROLLBACK") { DataInvariants::Check.disable_active! }
    described_class.perform_now(check.id)
    expect(check.reload).to have_attributes(state: "disabled", pages_completed: 1, outcome: "unknown",
      finished_at: be_present, failure: { "code" => "plugin_disabled" })
  end

  it "recovers abandoned stopping checks and preserves the first stop request" do
    target.update!(max_concurrent_checks: 2)
    check.update!(state: "running", started_at: Time.current)
    check.cancel!
    other = DataInvariants::Scheduler.manual!(rule, user: admin)
    other.update!(state: "running", started_at: Time.current)
    DataInvariants::Check.disable_active!
    expect(check.reload.state).to eq("cancelling")
    other.reload.cancel!
    expect(other.state).to eq("disabling")
    [ check, other ].each { |record| record.update_columns(updated_at: 16.minutes.ago) }
    DataInvariants::Callbacks.on_tick
    expect(check.reload).to have_attributes(state: "cancelled", finished_at: be_present, outcome: "unknown")
    expect(other.reload).to have_attributes(state: "disabled", finished_at: be_present, outcome: "unknown")
  end

  it "rejects a changed source before sending the stored query" do
    changed = DataInvariants::Database::Source.new("other", credential.updated_at)
    allow(DataInvariants::Database.for(target, context: nil)).to receive(:with_client).and_yield(client, changed)
    described_class.perform_now(check.id)
    expect(check.reload).to have_attributes(state: "failed", outcome: "unknown")
    expect(seeks).to be_empty
  end

  it "keeps a jittered check queued until its scheduled time" do
    target.update!(runtime_limits: { jitter_seconds: 1800 })
    rule.update!(interval_seconds: 3600)
    allow(DataInvariants::Scheduler).to receive(:rand).and_call_original
    allow(DataInvariants::Scheduler).to receive(:rand).with(0..1800).and_return(1800)
    scheduled = DataInvariants::Scheduler.due!(rule)
    [ -1.minute, 1.second, 14.minutes ].each do |offset|
      travel_to(scheduled.scheduled_at + offset) { DataInvariants::Callbacks.on_tick }
      expect(scheduled.reload.state).to eq("queued")
    end
    travel_to(scheduled.scheduled_at + 16.minutes) { DataInvariants::Callbacks.on_tick }
    expect(scheduled.reload.failure).to eq("code" => "worker_timeout")
  end

  it "expires abandoned work and ignores late delivery" do
    check.update_columns(updated_at: 16.minutes.ago, scheduled_at: 16.minutes.ago)
    DataInvariants::Callbacks.on_tick
    described_class.perform_now(check.id)
    expect(check.reload).to have_attributes(outcome: "unknown", failure: { "code" => "worker_timeout" })
    expect(seeks).to be_empty
  end

  it "skips a full target before opening a connection" do
    check.update!(state: "running", started_at: Time.current)
    other = DataInvariants::Scheduler.manual!(rule, user: admin)
    described_class.perform_now(other.id)
    expect(other.reload).to have_attributes(outcome: "unknown", failure: { "code" => "target_busy" })
    target.update!(max_pending_checks: 0)
    skipped = DataInvariants::Scheduler.manual!(rule, user: admin)
    expect(skipped).to have_attributes(outcome: "unknown", failure: { "code" => "target_pressure" })
    expect(seeks).to be_empty
  end

  it "does not pass disabled or unavailable checks and never persists diagnostics" do
    allow(client).to receive(:send_query).and_raise(PG::Error, "private diagnostic")
    described_class.perform_now(check.id)
    expect(check.reload).to have_attributes(state: "unavailable", outcome: "unknown")
    expect(check.failure.to_json).not_to include("private")
    rule.update!(enabled: false)
    disabled = DataInvariants::Scheduler.manual!(rule, user: admin)
    expect(disabled).to have_attributes(state: "disabled", outcome: "unknown")
  end

  it "does not run a cancelled request or a rule disabled while queued" do
    post "#{path}/checks/#{check.id}/cancel", headers: headers
    expect(response.parsed_body.fetch("check")).to include("state" => "cancelled", "outcome" => "unknown")
    described_class.perform_now(check.id)
    other = DataInvariants::Scheduler.manual!(rule, user: admin)
    rule.update!(enabled: false)
    described_class.perform_now(other.id)
    expect(other.reload).to have_attributes(state: "disabled", outcome: "unknown")
    expect(seeks).to be_empty
  end
end
