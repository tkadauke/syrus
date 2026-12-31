require "rails_helper"
require Rails.root.join("plugins/mysql_db_browser/spec/support/mysql_schema_client")

RSpec.describe MysqlDbBrowser::DescribeTableTool do
  include MysqlSchemaClient

  let(:connection) { Factories.mysql_connection(agentic_access_enabled: true) }
  let(:chat_session) { ChatSession.create!(user: Factories.user(admin: true)) }

  def call(mysql_connection_id:, database:, table:)
    described_class.call(server_context: { chat_session: chat_session }, mysql_connection_id: mysql_connection_id, database: database, table: table)
  end

  it "returns the table's detail payload" do
    MysqlDbBrowser::CredentialMaterial.store!(connection, "secret", user: chat_session.user)
    stub_schema_client

    response = call(mysql_connection_id: connection.id, database: "app_prod", table: "users")

    expect(response.error?).to be(false)
    expect(JSON.parse(response.content.first[:text], symbolize_names: true)).to include(
      database: "app_prod", table: "users", columns: include(available: true, rows: [ include(name: "id") ])
    )
    expect(MysqlQueryAudit.last).to have_attributes(mysql_connection: connection, user: chat_session.user, success: true)
  end

  it "returns an error response when the table does not exist" do
    MysqlDbBrowser::CredentialMaterial.store!(connection, "secret", user: chat_session.user)
    stub_schema_client

    response = call(mysql_connection_id: connection.id, database: "app_prod", table: "missing")

    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("was not found")
  end

  it "refuses when the connection has agentic access disabled" do
    disabled = Factories.mysql_connection(agentic_access_enabled: false)

    response = call(mysql_connection_id: disabled.id, database: "app_prod", table: "users")

    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("Agentic access is disabled")
  end
end
