require "rails_helper"

RSpec.describe DatabaseProfile do
  let(:attributes) do
    { label: "Reporting", engine: "postgresql", host: "db.example.org", port: 5432,
      username: "reader", default_database: "warehouse", default_schema: "reports",
      search_path: %w[reports public], tls_mode: "verify_full", credential_store_credential_id: 12 }
  end

  it "round-trips settings without exposing a legacy secret field or opting into access" do
    profile = described_class.create!(attributes).reload
    expect(profile).to have_attributes(**attributes, agentic_access_enabled: false, allow_writes: false)
    expect(profile.attributes).not_to have_key("credentials")
    expect(profile).not_to respond_to(:password)
    expect(MysqlConnection.find_by(id: profile.id)).to be_nil
    expect(MysqlConnection.new(attributes)).not_to be_valid
    expect(profile.update(engine: "mysql", default_schema: nil, search_path: nil)).to be(false)
  end

  it "rejects unknown engines, malformed schema options and insecure PostgreSQL profiles" do
    [ { engine: "other" }, { tls_mode: "require" }, { tls_mode: nil }, { search_path: [ {} ] },
      { credential_store_credential_id: nil }, { default_database: "" } ].each do |changes|
      expect(described_class.new(attributes.merge(changes))).not_to be_valid
    end
  end

  it "only exposes metadata to admin management contexts" do
    legacy = Factories.mysql_connection(password: "private")
    profile = described_class.create!(attributes)
    api = Syrus::Host::DatabaseProfiles
    admin = Factories.user(admin: true)
    context = McpToolContext.new(surface: :admin, role: nil, user: admin)
    expect(api.list(context:).map(&:id)).to contain_exactly(legacy.id, profile.id)
    expect(api.find(profile.id, context:)).to have_attributes(attributes)
    entry = api.find(legacy.id, context:)
    expect(entry.engine).to eq("mysql")
    expect(entry.to_h.keys).not_to include(:credentials, :password)
    expect(entry.to_h.to_json).not_to include("private")
    [ nil, McpToolContext.new(surface: :admin, role: nil, user: Factories.user(admin: false)),
      McpToolContext.new(surface: :admin, role: AgentRole::COWORKER, user: admin),
      McpToolContext.new(surface: :chat, role: nil, user: admin) ].each do |denied|
      expect(api.list(context: denied)).to be_empty
      expect(api.find(profile.id, context: denied)).to be_nil
    end
  end
end
