# Exercise profile and grant checks even in examples that replace remote I/O.
RSpec.shared_context "authorized external invariant reader" do
  let(:credential) do
    CredentialStore::Credential.create!(name: "Reports", scope_type: "instance", created_by: admin,
      credential_type: { "mysql" => "mysql_db_browser.connection", "postgresql" => "credential_store.postgresql_connection" }.fetch(engine),
      payload: "private connection", allowed_tools: %w[data_invariants database.scheduled_read],
      target_constraints: { allowed_hosts: [ "db.example.org" ] })
  end
  let(:profile) do
    DatabaseProfile.create!(label: "Reports", engine:, host: "db.example.org", port: engine == "mysql" ? 3306 : 5432,
      username: "reader", default_database: "reports", default_schema: ("public" if engine == "postgresql"),
      tls_mode: "verify_full", agentic_access_enabled: true, credential_store_credential_id: credential.id)
  end
  let(:target) do
    DataInvariants::Target.create!(name: "Reports", adapter: engine, credential_id: credential.id, connection_id: profile.id)
  end
  let(:source) do
    fingerprint = DataInvariants::ProfileBinding::Endpoint.new(profile.host, profile.port, profile.default_database, profile.username).fingerprint
    revision = DataInvariants::Database::Revision.new(profile.id, profile.updated_at, credential.updated_at, false)
    DataInvariants::Database::Source.new(fingerprint, revision)
  end
end
