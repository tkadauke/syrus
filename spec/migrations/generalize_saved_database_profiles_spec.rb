require "rails_helper"
require Rails.root.join("db/migrate/20261228234828_generalize_saved_database_profiles")

RSpec.describe GeneralizeSavedDatabaseProfiles do
  let(:migration) { described_class.new }

  def reset_models
    DatabaseProfile.reset_column_information
    MysqlConnection.reset_column_information
  end

  after { reset_models }

  it "upgrades and rolls back repeatedly without rewriting IDs, ciphertext, flags or audit targets" do
    migration.down
    reset_models
    legacy = Factories.mysql_connection(password: "old secret", agentic_access_enabled: true)
    scoped = Factories.mysql_connection(credential_store_credential_id: 123, allow_writes: true)
    audit = MysqlQueryAudit.create!(mysql_connection: scoped, user: Factories.user, statement: "SELECT 1")
    rows = -> { ActiveRecord::Base.connection.select_all("SELECT * FROM mysql_connections ORDER BY id").to_a }
    before_upgrade = rows.call
    expect(before_upgrade.to_json).not_to include("old secret")

    2.times { migration.up }
    reset_models
    expect(DatabaseProfile.where(id: [ legacy.id, scoped.id ]).pluck(:engine)).to eq(%w[mysql mysql])
    expect(MysqlConnection.find(legacy.id).password).to eq("old secret")
    expect(audit.reload.mysql_connection).to eq(scoped)
    expect(rows.call.map { |row| row.slice(*before_upgrade.first.keys) }).to eq(before_upgrade)

    2.times { migration.down }
    expect(rows.call).to eq(before_upgrade)
    migration.up
  end

  it "refuses a lossy downgrade before dropping any settings" do
    profile = DatabaseProfile.create!(label: "Reports", host: "db", username: "reader", engine: "postgresql",
      port: 5432, tls_mode: "verify_full", default_database: "sales", credential_store_credential_id: 42)
    expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration)
    expect(profile.reload.engine).to eq("postgresql")
    profile.destroy!
    Factories.mysql_connection(tls_mode: "verify_full")
    expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration)
  end
end
