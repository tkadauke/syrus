require "rails_helper"
require_relative "support/external_reader"

RSpec.describe DataInvariants::Violation do
  let(:user) { Factories.user(admin: true) }
  let(:context) { Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: user) }
  include_context "authorized external invariant reader"
  let(:admin) { user }
  let(:engine) { "mysql" }
  let(:rule) { target.rules.create!(name: "Owners", evidence_columns: [ "note" ]) }
  let(:database) { target.database(context: context) }
  let(:rows) { [ { "id" => "private key", "part" => 1, "note" => "private evidence" } ] }
  let(:options) do
    { rule: rule, context: context, adapter: "mysql", sql: "SELECT id, part, note FROM accounts",
      identity_columns: [ "id" ], discriminator_column: "part" }
  end

  before do
    %w[credential_store data_invariants].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
    allow(DataInvariants::Database).to receive(:for).and_call_original
    allow(DataInvariants::Database).to receive(:for).with(target, any_args).and_return(database)
    # Reuse the driver's two-pass fixture for the activation preview.
    allow(database).to receive(:preview) do |sql, binds:, timeout_ms:, on_columns:, **, &block|
      database.verify(sql, binds: binds, timeout_ms: timeout_ms, on_columns: on_columns, &block)
    end
    allow(database).to receive(:source_current?).and_return(true)
    allow(database).to receive(:verify) do |_, on_columns:, **, &block|
      2.times do |pass|
        on_columns.call(%w[id part note], pass)
        rows.each { |row| block.call(row, pass) }
      end
      source
    end
    allow(database).to receive(:scan) do |pages|
      pages.observe!("epoch" => "123456")
      pages.each do |_, pass|
        pages.columns!(%w[id part note], pass)
        rows.each { |row| pages.add!(row) }
      end
      source
    end
    DataInvariants::RuleVersions.publish!(**options, expected_number: 0)
    DataInvariants::RuleActivation.new(rule, context).activate!(version_id: rule.current_version.id, operation: "full_reset")
    rule.reload
  end

  # Reject writes on this SQLite connection regardless of how the page or link is saved.
  def with_failed_insert(model)
    connection = model.connection
    table = connection.quote_table_name(model.table_name)
    connection.execute(<<~SQL)
      CREATE TEMP TRIGGER reject_invariant_write BEFORE INSERT ON #{table}
      BEGIN SELECT RAISE(ABORT, 'simulated write failure'); END
    SQL
    begin
      yield
    ensure
      connection.execute("DROP TRIGGER reject_invariant_write")
    end
  end

  def scan
    check = DataInvariants::Scheduler.manual!(rule, user: user)
    DataInvariants::CheckJob.perform_now(check.id)
    check.reload
  end

  it "keeps masked per-check evidence and one episode across versions, edits and repeated delivery" do
    first = scan
    episode = rule.violations.sole
    expect(episode.identity_values_before_type_cast).not_to include("private key")
    expect(JSON.parse(episode.identity_values)).to eq("id" => "private key", "part" => 1)
    expect(episode.current_evidence).to eq("note" => "[redacted]")
    expect(first.occurrences.sole.evidence).to eq(episode.current_evidence)
    DataInvariants::CheckJob.perform_now(first.id)
    rule.update!(name: "Renamed", severity: "critical")
    rows.first["note"] = nil
    DataInvariants::RuleVersions.publish!(**options, expected_number: 1, settings: { max_rows: 20 })
    DataInvariants::RuleActivation.new(rule, context).activate!(version_id: rule.current_version.id, operation: "full_reset")
    second = scan
    expect(second.rule_version_id).not_to eq(first.rule_version_id)
    expect(episode.reload).to have_attributes(detection_count: 2, first_detected_at: first.occurrences.sole.detected_at,
      last_detected_at: second.occurrences.sole.detected_at, current_evidence: { "note" => nil })
    expect(episode.occurrences.order(:id).pluck(:evidence)).to eq([ { "note" => "[redacted]" }, { "note" => nil } ])
  end

  it "bounds evidence by serialized bytes and ignores undeclared fields" do
    check = DataInvariants::Scheduler.manual!(rule, user: user)
    names = Array.new(32) { |i| "column_#{i}_" + "x" * 150 }
    page = DataInvariants::ViolationPage.new(check, check.rule_version.evaluation.merge("evidence_columns" => names))
    page.add!(rows.first.merge(names.index_with { "sensitive" }))
    check.with_lock { page.persist! }
    evidence = check.occurrences.sole.evidence
    expect(evidence.keys).to eq(names.first(evidence.size))
    expect(evidence.size).to be_between(1, 31)
    expect(evidence.values.uniq).to eq([ "[redacted]" ])
    expect(JSON.generate(evidence).bytesize).to be <= 4096
    expect(rule.violations.sole.current_evidence).to eq(evidence)
  end

  it "scopes fingerprints to the target and stable rule regardless of result column order" do
    check = scan
    fingerprint = check.occurrences.sole.fingerprint
    config = check.rule_version.evaluation
    fingerprint_for = lambda do |record|
      page = DataInvariants::ViolationPage.new(record, config)
      page.add!(rows.first.to_a.reverse.to_h)
      page.fingerprints.sole
    end
    expect(fingerprint_for.call(check)).to eq(fingerprint)
    expect(fingerprint_for.call(check.dup.tap { |copy| copy.target_id += 1 })).not_to eq(fingerprint)
    expect(fingerprint_for.call(check.dup.tap { |copy| copy.rule_id += 1 })).not_to eq(fingerprint)
  end

  it "distinguishes discriminator values, identity values and explicit identity resets" do
    rows << rows.first.merge("part" => 2) << rows.first.merge("id" => "other")
    expect(scan.occurrences.count).to eq(3)
    expect { DataInvariants::RuleVersions.publish!(**options, expected_number: 1, discriminator_column: nil) }
      .to raise_error(DataInvariants::RuleVersions::ResetRequired)
    DataInvariants::RuleVersions.reset_identity!(**options, expected_number: 1)
    DataInvariants::RuleActivation.new(rule, context).activate!(version_id: rule.current_version.id, operation: "full_reset")
    scan
    expect(rule.violations.distinct.count(:fingerprint)).to eq(6)
  end

  %i[waive! accept_legacy!].zip(%w[waived accepted_legacy]).each do |action, disposition|
    it "retains #{disposition} with its reason until resolution and starts a fresh episode on recurrence" do
      scan
      episode = rule.violations.sole
      expect { episode.public_send(action, reason: " ") }.to raise_error(ActiveRecord::RecordInvalid)
      episode.reload.public_send(action, reason: "Imported records")
      scan
      expect(episode.reload).to have_attributes(disposition: disposition, detection_count: 2)
      expect { episode.resolve!(reason: "") }.to raise_error(ActiveRecord::RecordInvalid)
      episode.reload.resolve!(reason: "Confirmed corrected")
      scan
      recurrence = rule.violations.unresolved.sole
      expect(recurrence).to have_attributes(fingerprint: episode.fingerprint, detection_count: 1, disposition: nil)
      expect(episode.reload).to have_attributes(resolution_reason: "Confirmed corrected", resolved_at: be_present,
        disposition_reason: "Imported records", disposition_at: be_present)
      expect(episode.occurrences.count).to eq(2)
      recurrence.resolve!(reason: "Corrected again")
      expect(rule.violations.unresolved).to be_empty
    end
  end

  it "enforces the open slot and per-check uniqueness in the database" do
    check = scan
    episode = rule.violations.sole
    expect { episode.dup.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
    expect { episode.update_columns(open_slot: nil) }.to raise_error(ActiveRecord::StatementInvalid)
    expect { check.occurrences.sole.dup.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "rolls back episode changes and progress together on occurrence failure and resolves only after a complete check" do
    scan
    episode = rule.violations.sole
    with_failed_insert(DataInvariants::Occurrence) do
      expect(scan).to have_attributes(state: "failed", pages_completed: 0, violation_count: 0)
    end
    expect(episode.reload).to have_attributes(detection_count: 1, resolved_at: nil)
    rows.clear
    complete = scan
    expect(complete.outcome).to eq("passing")
    expect(episode.reload).to have_attributes(detection_count: 1, resolved_at: be_present,
      resolution_reason: "complete check #{complete.id}")
  end

  context "with automatic prevention instructions" do
    let(:repo) { Factories.repository(user: user) }
    let(:settings) do
      { "repository_id" => repo.id, "requested_outcome" => "prevent_future_instances",
        "prompt_template" => "Prevent new inconsistencies. Leave difficult historical data alone.",
        "max_violations" => 3, "max_evidence_bytes" => 512, "confirmations" => 1, "minimum_age_seconds" => 0,
        "cooldown_seconds" => 600, "max_active_jobs" => 1, "grouping_key" => "rule" }
    end

    before { rule.update!(job_mode: "automatic", job_policy_user_id: user.id, job_settings: settings) }

    def observations(episode)
      DataInvariants::ReadQueries.new(DataInvariants::ViewPolicy.new(user), violation_id: episode.id)
        .list_data_invariant_job_links[:job_links].sole.fetch(:observations)
    end

    it "links repeated and new detections once, separating completion, continuing data, recurrence and authoritative resolution" do
      expect { scan }.to change(Job, :count).by(1)
      episode = rule.violations.sole
      job = Job.find(episode.job_links.sole.job_id)
      expect(job.issue_body).to include(settings["prompt_template"], "/data_invariants/rules/#{rule.id}")
      expect(job.issue_body).not_to include("private", "/admin/")
      rows << rows.first.merge("part" => 2)
      expect { 2.times { scan } }.not_to change(Job, :count)
      expect(DataInvariants::JobLink.where(job_id: job.id).pluck(:violation_id)).to match_array(rule.violations.ids)
      job.close!
      scan
      expect(episode.reload.resolved_at).to be_nil
      expect(observations(episode)).to include(completed_at: be_present, resolved_by_check_at: nil, recurrence_observed_at: nil)
      rows << rows.first.merge("part" => 3)
      expect { scan }.not_to change(Job, :count)
      expect(observations(episode)).to include(recurrence_observed_at: be_present, resolved_by_check_at: nil)
      travel 11.minutes do
        expect { scan }.to change(Job, :count).by(1)
        expect(episode.job_links.count).to eq(1)
        rows.shift
        travel 1.second
        check = scan
        expect(episode.reload.resolution_check_id).to eq(check.id)
        expect(observations(episode)[:resolved_by_check_at]).to eq(episode.resolved_at)
      end
    end

    it "reclaims the slot on reopen and starts cooldown and recurrence at the second closure" do
      scan
      original = rule.violations.sole
      job = repo.jobs.sole
      job.close!
      scan
      expect(DataInvariants::Filing.active).to be_empty
      travel 11.minutes do
        job.reopen!
        expect(observations(original)).to include(completed_at: nil, recurrence_observed_at: nil)
        rows << rows.first.merge("part" => 2)
        expect { scan }.not_to change(Job, :count)
        expect(DataInvariants::Filing.active.sole.job_id).to eq(job.id)
        expect(rule.violations.last.job_links.sole.job_id).to eq(job.id)
        travel 1.minute
        job.close!
        expect(observations(original)).to include(completed_at: job.finished_at, recurrence_observed_at: nil)
        travel 1.minute
        rows << rows.first.merge("part" => 3)
        expect { scan }.not_to change(Job, :count)
        expect(DataInvariants::Filing.sole.completed_at).to eq(job.finished_at)
        expect(observations(original)[:recurrence_observed_at]).to be_present
      end
    end

    it "keeps the current owner when an older Job reopens and reuses the older Job when the owner closes" do
      scan
      older = repo.jobs.sole
      older.close!
      travel 11.minutes do
        rows << rows.first.merge("part" => 2)
        scan
        current = repo.jobs.where.not(id: older.id).sole
        older.reopen!
        rows << rows.first.merge("part" => 3)
        scan
        expect(rule.violations.last.job_links.sole.job_id).to eq(current.id)
        current.close!
        rows << rows.first.merge("part" => 4)
        scan
        expect(DataInvariants::Filing.active.sole.job_id).to eq(older.id)
        expect(rule.violations.last.job_links.sole.job_id).to eq(older.id)
        expect(repo.jobs.count).to eq(2)
      end
    end

    %w[violation rule].each do |grouping|
      it "counts both open Jobs for one identity toward the limit when grouping by #{grouping}" do
        policy = settings.merge("grouping_key" => "violation", "max_active_jobs" => 2)
        rule.update!(job_settings: policy)
        scan
        older = repo.jobs.sole
        older.close!
        saved = rows.shift
        scan
        travel 11.minutes do
          rows << saved
          scan
          current = repo.jobs.where.not(id: older.id).sole
          older.reopen!
          rule.update!(job_settings: policy.merge("grouping_key" => grouping))
          rows << saved.merge("part" => 2)
          expect { scan }.not_to change(Job, :count)
          waiting = rule.violations.last
          expect(waiting.job_links).to be_empty
          expect(rule.reload.pending_filing_check_id).to be_nil
          expect(DataInvariants::Filing.active.sole.job_id).to eq(current.id)

          current.close!
          expect { scan }.to change(Job, :count).by(1)
          expect(waiting.reload.job_links.sole.job_id).to eq(repo.jobs.where.not(id: [ older.id, current.id ]).sole.id)
          expect(repo.jobs.open_threads.count).to eq(2)
        end
      end
    end

    it "requires violation access on initial automatic filing and again on retry" do
      operator = Factories.user(admin: false)
      repo.repository_memberships.create!(user: operator, role: "write")
      %w[manage_job_policy file_job].each { |action| target.action_grants.create!(user_id: operator.id, action: action) }
      rule.view_grants.create!(user_id: operator.id, resource: "rules")
      rule.update!(job_policy_user_id: operator.id)
      expect { scan }.not_to change(Job, :count)
      expect(rule.reload.automatic_job_filing_eligible?).to be(false)
      visibility = rule.view_grants.create!(user_id: operator.id, resource: "violations")
      expect(rule.automatic_job_filing_eligible?).to be(true)
      with_failed_insert(DataInvariants::JobLink) do
        scan
        expect(rule.reload.pending_filing_check_id).to be_present
      end
      visibility.destroy!
      expect { DataInvariants::JobFiling.process(rule) }.not_to change(Job, :count)
      expect(rule.reload.pending_filing_check_id).to be_nil
      rule.view_grants.create!(user_id: operator.id, resource: "violations")
      expect { scan }.to change(Job, :count).by(1)
      expect(repo.jobs.sole.user_id).to eq(operator.id)
    end

    it "loads initial identity prompts in constant reads with separate evidence for each Job" do
      policy = settings.merge("grouping_key" => "violation", "max_active_jobs" => 4)
      reads = [ 1, 3 ].map do |count|
        rule.update!(job_mode: "disabled", job_settings: {})
        rows.replace((1..count).map { |part| rows.first.merge("part" => count * 10 + part) })
        check = scan
        rule.reload.update!(job_mode: "automatic", job_settings: policy, pending_filing_check_id: check.id)
        queries = []
        capture = lambda do |event|
          sql = event.payload[:sql]
          queries << sql if sql.match?(/\ASELECT .*FROM [`"]data_invariants_(rule_versions|violations|occurrences)[`"]/i)
        end
        expect do
          ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { DataInvariants::JobFiling.process(rule) }
        end.to change(Job, :count).by(count)
        rule.violations.unresolved.each do |episode|
          expect(episode.job_links.sole.instructions.fetch("violations").pluck("id")).to eq([ episode.id ])
        end
        queries.size
      end
      expect(reads.first).to be_positive
      expect(reads.last).to eq(reads.first)
    end

    it "reads active identity owners and instructions in constant queries across recurrences" do
      rule.update!(job_settings: settings.merge("grouping_key" => "violation", "max_active_jobs" => 3))
      samples = (1..3).map { |part| rows.first.merge("part" => part) }
      rows.replace(samples)
      scan
      owners = DataInvariants::Filing.active.pluck(:group_key, :job_id).to_h
      expect(owners.size).to eq(3)
      reads = [ 1, 3 ].map do |count|
        rows.clear
        scan
        rows.replace(samples.first(count))
        queries = []
        capture = lambda do |event|
          sql = event.payload[:sql]
          queries << sql if sql.match?(/\ASELECT .*FROM [`"](?:jobs|data_invariants_filings|data_invariants_job_links)[`"]/i)
        end
        ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { scan }
        expect(rule.reload.pending_filing_check_id).to be_nil
        episodes = rule.violations.unresolved
        expect(episodes.count).to eq(count)
        episodes.each { |episode| expect(episode.job_links.sole.job_id).to eq(owners.fetch(episode.fingerprint)) }
        queries.size
      end
      expect(reads.first).to be_positive
      expect(reads.last).to eq(reads.first)
    end

    it "isolates a Job reopened in a previous destination from other identities" do
      rule.update!(job_settings: settings.merge("grouping_key" => "violation", "max_active_jobs" => 2))
      scan
      job = repo.jobs.sole
      job.close!
      saved = rows.shift
      scan
      other = Factories.repository(user: user)
      rule.update!(job_settings: rule.job_settings.merge("repository_id" => other.id))
      job.reopen!
      rows.push(saved, saved.merge("part" => 2))
      expect { scan }.to change { other.jobs.count }.by(1)
      expect(rule.reload.pending_filing_check_id).to be_nil
      expect(rule.violations.unresolved.first.job_links).to be_empty
      expect(rule.violations.unresolved.last.job_links.sole.job_id).to eq(other.jobs.sole.id)
    end

    it "rechecks the reader grant when retrying deferred filing" do
      with_failed_insert(DataInvariants::JobLink) do
        expect(scan.state).to eq("completed")
        expect(rule.reload.pending_filing_check_id).to be_present
      end
      credential.update!(revoked_at: Time.current)
      expect { DataInvariants::JobFiling.process(rule) }.not_to change(Job, :count)
      expect(rule.violations.sole.job_links).to be_empty
    end

    it "keeps completed evidence and rolls back a Job if the link fails, then retries once" do
      with_failed_insert(DataInvariants::JobLink) do
        expect { expect(scan.state).to eq("completed") }.not_to change(Job, :count)
        expect(rule.reload.pending_filing_check_id).to be_present
        expect(DataInvariants::Filing.count).to be_zero
      end
      expect { 2.times { DataInvariants::JobFiling.process(rule) } }.to change(Job, :count).by(1)
      expect(rule.reload.pending_filing_check_id).to be_nil
    end

    it "attaches a reopened identity to its active Job even at capacity and ignores other identities for recurrence" do
      rule.update!(job_settings: settings.merge("grouping_key" => "violation"))
      scan
      original = rule.violations.sole
      job = Job.find(original.job_links.sole.job_id)
      saved = rows.shift
      scan
      rows << saved
      expect { scan }.not_to change(Job, :count)
      expect(rule.violations.unresolved.sole.job_links.sole.job_id).to eq(job.id)
      job.close!
      rows << saved.merge("part" => 2)
      scan
      expect(observations(original)[:recurrence_observed_at]).to be_nil
      expect(rule.violations.order(:id).last.job_links.sole.job_id).not_to eq(job.id)
    end

    it "enforces age, confirmation and active limits and isolates outcomes" do
      rows << rows.first.merge("part" => 2)
      rule.update!(job_settings: settings.merge("confirmations" => 2, "minimum_age_seconds" => 60, "grouping_key" => "violation"))
      expect { 2.times { scan } }.not_to change(Job, :count)
      travel 61.seconds do
        expect { scan }.to change(Job, :count).by(1)
        filing = DataInvariants::Filing.sole
        expect { filing.dup.tap { |copy| copy.job_id += 1 }.save! }.to raise_error(ActiveRecord::RecordNotUnique)
        rule.update!(job_settings: settings.merge("requested_outcome" => "repair_existing_instances", "max_active_jobs" => 2))
        expect { scan }.to change(Job, :count).by(1)
      end
    end
  end
end
