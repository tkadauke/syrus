require "rails_helper"
require_relative "support/postgresql_commands"
require "pg"
require "mysql2"

RSpec.describe "Data Invariants credential management", type: :request do
  let_it_be(:user) { Factories.user(admin: true) }
  let(:context) { Syrus::Host::ToolContext.new(surface: :admin, role: nil, user:) }
  let(:credential) { CredentialStore::Credential.find(profile.credential_store_credential_id) }
  let(:target) { DataInvariants::Target.create!(name: "Reports", adapter: engine, credential_id: credential.id, connection_id: profile.id) }
  let(:rule) { target.rules.create!(name: "Accounts") }
  let(:draft) { { rule:, context:, adapter: engine, sql: "SELECT id FROM accounts", identity_columns: [ "id" ] } }
  let(:attributes) { { label: "Reporting", host: "reports.example.org", default_database: "reports", username: "reader" } }

  before do
    %w[credential_store data_invariants mysql_db_browser].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
    sign_in_as(user)
  end

  def edit(mode, **changes)
    patch "/api/v1/app/credential_store/credentials/#{credential.id}", as: :json, params: {
      credential: { invariant_access: mode, **changes }
    }
    credential.reload
  end

  shared_examples "managed read access" do
    it "opts in through Credential Store, runs a scheduled check and denies queued work after withdrawal" do
      original = credential.allowed_tools
      expect(DataInvariants::RuleTest.call(**draft)[:status]).to eq(:unavailable)
      edit("preview")
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("credential", "invariant_access")).to eq("preview")
      expect(DataInvariants::RuleTest.call(**draft)[:status]).to eq(:ok)
      expect { target.database(context:).authorize_execution!(context) }.to raise_error(DataInvariants::Database::Rejected)
      edit("checks", allowed_surfaces: credential.allowed_surfaces | [ "api" ])
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("credential", "invariant_access")).to eq("checks")
      expect(credential.access_events.last.metadata.dig("after", "allowed_tools")).to include("database.scheduled_read")
      version = DataInvariants::RuleVersions.publish!(**draft, expected_number: 0)
      DataInvariants::RuleActivation.new(rule, context).activate!(version_id: version.id, operation: "full_reset")
      check = DataInvariants::Scheduler.due!(rule.reload)
      DataInvariants::CheckJob.perform_now(check.id)
      expect(check.reload.outcome).to eq("violations")
      queued = DataInvariants::Scheduler.manual!(rule, user:)
      edit("off")
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("credential", "invariant_access")).to eq("off")
      expect(credential.allowed_tools).to eq(original)
      expect { DataInvariants::CheckJob.perform_now(queued.id) }.not_to change(credential.access_events.where(action: "lease"), :count)
      expect(queued.reload).to have_attributes(outcome: "unknown", pages_completed: 0)
      expect(DataInvariants::RuleTest.call(**draft)[:status]).to eq(:unavailable)
    end

    it "rejects arbitrary tool changes and unknown access modes" do
      original = credential.allowed_tools
      edit("checks", allowed_tools: [ "credential.exec" ])
      expect(response).to have_http_status(:unprocessable_content)
      edit("credential.exec")
      expect(response).to have_http_status(:unprocessable_content)
      expect(credential.allowed_tools).to eq(original)
    end
  end

  context "with MySQL" do
    let(:engine) { "mysql" }
    let(:profile) do
      Syrus::Host::MysqlConnection.create!(**attributes, port: 3306).tap do |connection|
        MysqlDbBrowser::CredentialMaterial.store!(connection, "private-login", user:)
      end
    end

    before do
      result = instance_double(Mysql2::Result, fields: [ "id" ])
      allow(result).to receive(:each).and_yield({ "id" => 1 })
      statement = instance_double(Mysql2::Statement, execute: result, close: nil)
      client = instance_double(Mysql2::Client, prepare: statement, query: nil, close: nil)
      allow(client).to receive(:query).with(/SELECT UNIX_TIMESTAMP/).and_return([ { "epoch" => 123456 } ])
      allow(Mysql2::Client).to receive(:new).and_return(client)
    end

    include_examples "managed read access"
  end

  context "with PostgreSQL" do
    let(:engine) { "postgresql" }
    let(:client) { instance_double(PG::Connection) }
    include_context "responsive PostgreSQL connection"
    let(:profile) do
      saved = MysqlDbBrowser::PostgresqlProfile.new(context).save(id: nil, password: "private-login",
        attributes: attributes.merge(port: 5432, default_schema: "public")) { { scope_type: "user", scope_id: user.id } }
      Syrus::Host::DatabaseProfiles.find(saved.fetch(:id), context:)
    end

    before do
      allow(PG).to receive(:connect).and_yield(client)
      allow(client).to receive_messages(set_notice_processor: nil, send_query: nil, set_single_row_mode: nil)
      allow(client).to receive(:type_map_for_results=)
      allow(client).to receive(:send_query_params) do
        result = instance_double(PG::Result, fields: [ "id" ], check: nil, clear: nil)
        allow(result).to receive(:each).and_yield({ "id" => 1 })
        allow(client).to receive(:get_result).and_return(result, nil)
      end
    end

    include_examples "managed read access"
  end
end
