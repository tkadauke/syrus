require "rails_helper"

RSpec.describe DataInvariants::Violation do
  let(:user) { Factories.user(admin: true) }
  let(:context) { Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: user) }
  let(:credential) do
    CredentialStore::Credential.create!(name: "Reports", credential_type: "database",
      scope_type: "instance", created_by: user, payload: "private connection")
  end
  let(:target) { DataInvariants::Target.create!(name: "Reports", adapter: "mysql", credential_id: credential.id) }
  let(:rule) { target.rules.create!(name: "Owners", evidence_columns: [ "note" ]) }
  let(:database) { target.database(context: context) }
  let(:source) { DataInvariants::Database::Source.new("reports", 1) }
  let(:rows) { [ { "id" => "private key", "part" => 1, "note" => "private evidence" } ] }
  let(:options) do
    { rule: rule, context: context, adapter: "mysql", sql: "SELECT id, part, note FROM accounts",
      identity_columns: [ "id" ], discriminator_column: "part" }
  end

  before do
    %w[credential_store data_invariants].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
    allow(DataInvariants::Database).to receive(:for).and_return(database)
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
    allow(DataInvariants::Occurrence).to receive(:insert_all!).and_raise(ActiveRecord::StatementInvalid)
    expect(scan).to have_attributes(state: "failed", pages_completed: 0, violation_count: 0)
    expect(episode.reload).to have_attributes(detection_count: 1, resolved_at: nil)
    rows.clear
    complete = scan
    expect(complete.outcome).to eq("passing")
    expect(episode.reload).to have_attributes(detection_count: 1, resolved_at: be_present,
      resolution_reason: "complete check #{complete.id}")
  end
end
