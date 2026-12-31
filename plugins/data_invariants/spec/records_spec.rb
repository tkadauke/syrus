require "rails_helper"

RSpec.describe "Data Invariants records" do
  let_it_be(:target) { DataInvariants::Target.create!(name: "Local", adapter: "syrus") }
  let_it_be(:rule) { target.rules.create!(name: "Missing owners") }
  # Historical records predate the publication service.
  def historical_version(owner, **attributes)
    owner.versions.build(attributes).tap { |record| record.save!(validate: false) }
  end

  let(:version) { historical_version(rule, number: 1, sql: "SELECT id FROM accounts WHERE owner_id IS NULL",
    evaluation: { "identity_columns" => [ "id" ] }) }

  it "keeps configuration on the stable rule and selects the highest version within it" do
    expect(rule).to have_attributes(enabled: false, evidence_columns: [], job_policy: nil)
    first = version
    expect { rule.update!(enabled: true) }.to raise_error(ActiveRecord::RecordInvalid)
    rule.reload.update!(severity: "critical", interval_seconds: 60, evidence_columns: [ "id" ],
      job_policy: "root_cause", timeout_ms: 750, max_rows: 10, max_bytes: 2048)
    second = historical_version(rule, number: 2, sql: "SELECT 1")
    historical_version(target.rules.create!(name: "Other"), number: 3, sql: "SELECT 2")
    expect(rule.reload.current_version).to eq(second)
    expect(first.reload.evaluation).to eq("identity_columns" => [ "id" ])
    expect(rule.state).to eq("draft")
    expect(rule.destroy).to be(false)
    expect(target.destroy).to be(false)
  end

  it "rejects edits and deletion of saved definitions" do
    expect { version.update!(sql: "SELECT 2") }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect { version.update_columns(evaluation: {}) }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect { version.destroy! }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect { version.delete }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect(version.reload.sql).to include("owner_id")
  end

  it "prevents counter writes from changing the current version" do
    first = version
    current = historical_version(rule, number: 3, sql: "SELECT 3")
    expect { first.increment!(:number, 3) }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect { current.decrement!(:number) }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect(first.reload.number).to eq(1)
    expect(current.reload.number).to eq(3)
    expect(rule.reload.current_version).to eq(current)
  end

  it "validates version ownership, numbering, SQL and evaluation columns" do
    expect(DataInvariants::RuleVersion.new(number: 1, sql: "SELECT 1")).to be_invalid
    version
    [ { number: 1 }, { number: 0 }, { sql: " " }, { evaluation: [] },
      { evaluation: { "password" => "secret" } }, { evaluation: { "identity_columns" => [ "*" ] } } ].each do |attrs|
      expect(rule.versions.build({ number: 2, sql: "SELECT 1" }.merge(attrs))).to be_invalid
    end
  end

  it "requires a saved version before enabling and localizes the refusal" do
    rule.enabled = true
    expect(rule).to be_invalid
    messages = %i[en de la].map { |locale| I18n.with_locale(locale) { rule.errors[:enabled].first } }
    expect(messages.uniq.size).to eq(3)
    expect(messages).to all(be_present)
  end

  it "rejects invalid policies, nonpositive limits and unsafe evidence lists" do
    [ { severity: "other" }, { job_policy: "auto" }, { interval_seconds: 0 }, { max_rows: -1 },
      { max_bytes: 0 }, { timeout_ms: 1.5 }, { evidence_columns: {} }, { evidence_columns: [ "id", "id" ] },
      { evidence_columns: [ "*" ] }, { evidence_columns: [ nil ] } ].each do |attrs|
      expect(target.rules.build(name: "Test", **attrs)).to be_invalid
    end
  end

  it "requires an explicit adapter and only accepts active external credential IDs" do
    credential = CredentialStore::Credential.create!(name: "Reporting", credential_type: "database",
      scope_type: "instance", created_by: Factories.user(admin: true), payload: "private connection")
    external = DataInvariants::Target.create!(name: "Reporting", adapter: "mysql", credential_id: credential.id)
    expect(external.reload.attributes.to_json).not_to include("private connection")
    replica = external.dup
    replica.assign_attributes(name: "Replica", adapter: "postgresql")
    expect(replica).to be_valid
    [ { adapter: "postgresql" }, { adapter: "mysql", credential_id: credential.id + 1 },
      { adapter: "mysql", credential_id: "mysql://user:password@host" },
      { adapter: "syrus", credential_id: credential.id }, { adapter: "auto" }, {} ].each do |attrs|
      expect(DataInvariants::Target.new(name: "Other", **attrs)).to be_invalid
    end
    credential.update!(expires_at: 1.minute.ago)
    expect(external).to be_invalid
    credential.update!(expires_at: nil, revoked_at: Time.current)
    expect(external).to be_invalid
  end

  it "enforces unique version numbers, limits and adapter constraints even without validation" do
    expect { version.dup.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
    expect { rule.update_column(:max_rows, 0) }.to raise_error(ActiveRecord::StatementInvalid)
    expect { target.update_column(:adapter, "mysql") }.to raise_error(ActiveRecord::StatementInvalid)
  end
end
