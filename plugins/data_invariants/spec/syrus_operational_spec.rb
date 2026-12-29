require "rails_helper"
require_relative "../config/rule_packs/syrus_operational/v1"
require Rails.root.join("lib/syrus/formal_coverage")

RSpec.describe "Syrus operational rule packs v1" do
  include ActiveSupport::Testing::TimeHelpers

  let(:repository) { Factories.repository }
  let(:job) { Factories.job_record(repository: repository, state: "running") }
  let(:db) { ActiveRecord::Base.connection.raw_connection }
  let(:target) { DataInvariants::Target.create!(name: "Fixture", adapter: "syrus") }
  let(:dialects) { [ OperationalPack::Mysql.new, OperationalPack::Postgresql.new ] }

  around { |example| travel_to(Time.utc(2026, 1, 15, 12)) { example.run } }

  before do
    db.create_function("json_unquote", 1) { |fn, value| fn.result = value&.to_s }
    db.create_function("json_extract_path_text", -1) do |fn, value, *keys|
      fn.result = JSON.parse(value).dig(*keys)&.to_s if value
    end
    db.create_function("char_length", 1) { |fn, value| fn.result = value.length }
    db.create_function("seconds_ago", 1) { |fn, seconds| fn.result = seconds.seconds.ago.utc.to_fs(:db) }
  end

  def definition(dialect, name)
    path = File.join(DataInvariants::RulePack::ROOT, dialect.id, "v1.json")
    entry = JSON.parse(File.read(path)).fetch("rules").find { |rule| rule.fetch("id") == name }
    rule = DataInvariants::Rule.new(target: DataInvariants::Target.new(adapter: dialect.adapter))
    DataInvariants::RuleDefinition.draft(rule, adapter: dialect.adapter, **entry.except("id").symbolize_keys)
  end

  # SQLite supplies the fixture tables. Adapt only clock and JSON scalar
  # syntax after compiling each actual release with the runner's SQL guard.
  def rows(name, expected)
    dialects.map do |dialect|
      query = definition(dialect, name)
      sql = query.query_sql.gsub(dialect.ago, "seconds_ago(?)").gsub(dialect.now, "seconds_ago(0)")
        .gsub(/CAST\(([ua]\.\w+) AS JSON\)/, '\1')
      result = db.execute(sql, query.query_binds.map(&:value))
      sample = DataInvariants::RuleSample.new(query, nil)
      sample.columns!(result.first.keys) if result.any?
      result.each { |row| sample.add!(row) }
      expect(sample.identities.to_a).to match_array(expected)
      expect(query.unlimited?).to be(true)
      expect(query.incremental).to be_nil
      result
    end.tap { |mysql, pg| expect(mysql).to match_array(pg) }.first
  end

  it "loads both checksummed releases and pins policy lookups to their sources" do
    dialects.each do |dialect|
      expect(DataInvariants::RulePack.load(dialect.id, version: 1).adapter).to eq(dialect.adapter)
      expect(File.read(File.join(DataInvariants::RulePack::ROOT, dialect.id, "v1.json"))).to eq(OperationalPack.manifest(dialect))
    end
    AgenticStepKind.refresh!
    expect(AgenticStepKind.where(version: 1).pluck(:kind)).to match_array(Step::Kind.agentic_values)
    expect(OperationalPack::LANDING).to match_array(WorkDefinitions.landing_lock_kinds)
    expect(OperationalPack::OUTAGES).to match_array(AutoRetryAttempt::OUTAGE_CLASSIFICATIONS)
    lookup = {}
    Syrus::FormalCoverage.load(Rails.root.join("formal/coverage")).fetch("items").each do |item|
      next unless item["expected"] == "never"

      Array(item["issue_kinds"]).each { |kind| lookup[kind] ||= item.fetch("id") }
    end
    expect(OperationalPack::NEVER).to eq(lookup)
  end

  def blocked(owner, trigger = "ci_failure", reason = "epic_wide_workflow_active")
    flow = Workflow.create!(job: owner, trigger_kind: trigger, state: "queued")
    attach_work_unit(flow, state: "blocked", blocked_reason: reason).tap { |unit| unit.update_columns(blocked_at: 1.hour.ago) }
  end

  it "canonicalizes the cycle independently of traversal, tails, self waits and the youngest block" do
    a, b, c, tail, solo = Array.new(5) { blocked(Factories.job_record(repository: repository, state: "approved")) }
    a.update_columns(blocked_details: { blocking_workflow_id: c.workflow_id })
    c.update_columns(blocked_reason: "active_work_lock", blocked_details: { workflow_id: b.workflow_id })
    b.workflow.set_artifact!("start_blocked_details", { "blocking_workflow_id" => a.workflow_id })
    tail.update_columns(blocked_details: { blocking_workflow_id: b.workflow_id })
    solo.update_columns(blocked_details: { blocking_workflow_id: solo.workflow_id })
    b.update_columns(blocked_at: 899.seconds.ago)
    rows("wait_cycles", [])
    b.update_columns(blocked_at: 900.seconds.ago)
    cycle = Invariants::WaitCycles.call.sole.discriminator
    expect(rows("wait_cycles", [ [ cycle ] ]).sole).to include("work_unit_id" => a.id, "member_count" => 3)
    c.update_columns(state: "running")
    rows("wait_cycles", [])
  end

  def attempt(at, kind: "implement", provider: "codex", state: "failed", code: nil, flow: nil)
    flow ||= Workflow.create!(job: job, trigger_kind: "initial", state: state, finished_at: at)
    step = Step.create!(workflow: flow, kind: kind, position: flow.steps.count, state: state)
    run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "skipped")
    run.update_columns(state: state, finished_at: at, agent_provider: provider)
    if state == "failed"
      RunDiagnostic.create!(run: run, error_class: "Error", error_message: "failure #{run.id}", problem_code: code)
      RunFailureClassification.find_or_initialize_by(run_id: run.id).update!(
        classification: code || "timeout", retryable: true, classified_at: at)
    end
    run
  end

  it "counts parallel shards once, includes window endpoints and updates the normalized error identity" do
    first = attempt(1.hour.ago)
    4.times { attempt(1.minute.ago) }
    attempt(Time.current, flow: first.step.workflow)
    attempt(3601.seconds.ago)
    rows("retry_storms", [])
    last = attempt(Time.current)
    storm = Invariants::RetryStorms.call.sole
    identity = [ job.id, *storm.discriminator.split(":") ]
    expect(rows("retry_storms", [ identity ]).sole.fetch("attempts")).to eq(6)
    RunDiagnostic.find_by!(run: last).update!(error_message: "different")
    rows("retry_storms", [])
  end

  it "allows outage retries until an identical failure occurs in the earlier horizon window" do
    6.times { attempt(Time.current, code: "provider_transient") }
    old = attempt(10801.seconds.ago, code: "provider_transient")
    rows("retry_storms", [])
    old.update_columns(finished_at: 3.hours.ago)
    rows("retry_storms", [ [ job.id, *Invariants::RetryStorms.call.sole.discriminator.split(":") ] ])
    old.update_columns(finished_at: 7199.seconds.ago)
    rows("retry_storms", [])
  end

  it "counts in-place retries after diagnostics expire and enforces the strict outage cap" do
    first = attempt(Time.current, code: "provider_transient")
    RunDiagnostic.find_by!(run: first).destroy!
    30.times do |index|
      rows("retry_storms", []) if index == 29
      run = Run.create!(job: job, step: first.step, trigger_kind: "initial", state: "skipped")
      run.update_columns(state: "failed", finished_at: Time.current)
      RunFailureClassification.create!(run: run, classification: "provider_transient", retryable: true, classified_at: Time.current)
    end
    identity = [ job.id, *Invariants::RetryStorms.call.sole.discriminator.split(":") ]
    expect(rows("retry_storms", [ identity ]).sole.fetch("attempts")).to eq(31)
    RunFailureClassification.find_by!(run: first).update!(classification: "timeout")
    rows("retry_storms", [])
  end

  it "bounds agentic failures by provider, success, duration, limits and the immediate startup threshold" do
    attempt(1.hour.ago)
    3.times { attempt(Time.current) }
    attempt(Time.current, kind: "prepare")
    attempt(Time.current, code: "rate_limited")
    attempt(30.days.ago - 1.second, provider: "muse", code: "agent_start_failed")
    attempt(30.days.ago, provider: "muse", code: "agent_start_failed")
    rows("provider_outages", [])
    attempt(Time.current)
    attempt(Time.current, provider: "muse", code: "agent_start_failed")
    rows("provider_outages", Invariants::ProviderOutages.call.map { |v| [ v.discriminator ] })
    attempt(Time.current, state: "succeeded")
    rows("provider_outages", [ [ "muse" ] ])
  end

  it "reconsiders plugin failures and recovery when the agentic registry changes" do
    provider = Class.new do
      include Syrus::Plugin::WorkflowKinds

      def self.step_kinds
        [ { kind: "fixture_agent", handler: "Implement", label: "Fixture", style: "bg-gray-100", agentic: true } ]
      end
    end
    Syrus::PluginRegistry.register(name: "outage_fixture", version: "1.0.0", default_enabled: false,
      disableable: true, experimental: true, requires_syrus: nil, provides: { workflow_kinds: provider })
    AppSetting.current.update!(beta_mode_enabled: true)
    plugin = PluginRecord.find_by!(name: "outage_fixture")
    plugin.update!(enabled: true)
    2.times do
      attempt(1.minute.ago, kind: "fixture_agent", code: "agent_start_failed")
      attempt(1.minute.ago, provider: "muse", code: "agent_start_failed")
    end
    rows("provider_outages", [ [ "codex" ], [ "muse" ] ])
    attempt(Time.current, kind: "fixture_agent", provider: "muse", state: "succeeded")
    rows("provider_outages", [ [ "codex" ] ])
    plugin.update!(enabled: false)
    rows("provider_outages", [ [ "muse" ] ])
    plugin.update!(enabled: true)
    rows("provider_outages", [ [ "codex" ] ])
    AppSetting.current.update!(beta_mode_enabled: false)
    rows("provider_outages", [ [ "muse" ] ])
    AppSetting.current.update!(beta_mode_enabled: true)
    rows("provider_outages", [ [ "codex" ] ])
  end

  it "follows a paused member up and down its stack and excludes children without PRs" do
    root = Factories.job_record(repository: repository, state: "implemented")
    child = Factories.job_record(repository: repository, state: "approved", parent_job: root, branch_name: "topic", pr_number: 11)
    Factories.job_record(repository: repository, state: "approved", parent_job: root, branch_name: "other", pr_number: nil)
    unit = blocked(child, "stack_rebase", "manual_pause")
    expect(rows("paused_rebase_holds", [ [ Invariants::PausedRebaseHolds.call.sole.subject_id ] ]).sole)
      .to include("held_count" => 1, "held_job_id" => child.id)
    unit.update_columns(blocked_at: 3599.seconds.ago)
    rows("paused_rebase_holds", [])
  end

  it "uses the latest progress, named holds and branch-specific lane capacity" do
    owner = Factories.job_record(repository: repository, state: "approved", approved_at: 2.hours.ago, pr_number: 10)
    LandingQueueProcessor.refresh_snapshot!(Job.where(id: owner.id))
    expect(owner.reload.landing_queue_lock_key).to eq(WorkDefinitions.landing_lock_key_for(owner))
    owner.update_columns(landing_queue_blocked_reason: nil, landing_queue_lock_key: "landing:repository:#{repository.id}:branch:release")
    unit = blocked(job, "auto_merge")
    unit.work_unit_locks.active.each(&:release!)
    lock = WorkUnitLock.create!(work_unit: unit, lock_key: "landing:repository:#{repository.id}:lane:2:branch:release")
    rows("landing_progress", [])
    lock.release!
    rows("landing_progress", [ [ owner.id ] ])
    owner.update_columns(landing_queue_waiting_job_ids: [ job.id ])
    rows("landing_progress", [])
    owner.update_columns(landing_queue_waiting_job_ids: [])
    Workflow.create!(job: owner, trigger_kind: "initial", state: "failed")
    rows("landing_progress", [])
  end

  it "expires only the absent formal identity on a successful complete check" do
    name = "proved_unreachable"
    kinds = OperationalPack::NEVER.keys
    [ [ kinds.first, 24.hours.ago ], [ kinds.last, Time.current ], [ kinds.last, 1.second.from_now ],
      [ "ordinary", Time.current ] ].each do |kind, at|
      WorkEngineReconcilerActivityEvent.create!(event_type: "issues_detected", source: "spec", issue_kind: kind,
        message: "detected", details: {}, occurred_at: at)
    end
    identities = Invariants::ProvedUnreachable.call.map { |v| [ v.subject_id, v.discriminator ] }
    initial = rows(name, identities)
    expect(initial.pluck("sightings")).to eq([ 1, 1 ])
    query = definition(dialects.first, name)
    config = query.evaluation.merge("identity_generation" => 1)
    rule = target.rules.create!(name: name)
    version = rule.versions.build(number: 1, sql: query.sql, evaluation: config)
    version.save!(context: :publication)
    [ initial, nil ].each do |batch|
      unless batch
        travel 2.seconds
        batch = rows(name, [ [ OperationalPack::NEVER.fetch(kinds.last), kinds.last ] ])
      end
      check = DataInvariants::Check.create!(rule: rule, target: target, rule_version: version,
        trigger_kind: "scheduled", started_at: Time.current, scheduled_at: Time.current)
      page = DataInvariants::ViolationPage.new(check, config)
      batch.each { |row| page.add!(row) }
      page.persist!
      DataInvariants::Resolution.new(check, query, nil).finish!
    end
    expect(JSON.parse(DataInvariants::Violation.unresolved.where(rule: rule).sole.identity_values)).to include("issue_kind" => kinds.last)
  end
end
