require "rails_helper"
require Rails.root.join("plugins/mysql_db_browser/spec/support/mysql_schema_client")

RSpec.describe MysqlDbBrowser::ListTablesTool do
  include MysqlSchemaClient

  let(:connection) { Factories.mysql_connection(agentic_access_enabled: true) }
  let(:chat_session) { ChatSession.create!(user: Factories.user(admin: true)) }

  def call(mysql_connection_id:, database:)
    described_class.call(server_context: { chat_session: chat_session }, mysql_connection_id: mysql_connection_id, database: database)
  end

  it "returns the database's tables payload" do
    MysqlDbBrowser::CredentialMaterial.store!(connection, "secret", user: chat_session.user)
    stub_schema_client

    response = call(mysql_connection_id: connection.id, database: "app_prod")

    expect(response.error?).to be(false)
    expect(JSON.parse(response.content.first[:text], symbolize_names: true)).to include(
      available: true, database: "app_prod", tables: [ include(name: "users") ]
    )
    expect(MysqlQueryAudit.last).to have_attributes(mysql_connection: connection, user: chat_session.user, success: true)
  end

  it "surfaces a degraded (available: false) payload as an error response" do
    MysqlDbBrowser::CredentialMaterial.store!(connection, "secret", user: chat_session.user)
    stub_schema_client(deny_tables: true)

    response = call(mysql_connection_id: connection.id, database: "app_prod")

    expect(response.error?).to be(true)
    expect(JSON.parse(response.content.first[:text])).to include("available" => false, "error" => include("class" => "Mysql2::Error"))
  end

  it "refuses when the connection has agentic access disabled" do
    disabled = Factories.mysql_connection(agentic_access_enabled: false)

    response = call(mysql_connection_id: disabled.id, database: "app_prod")

    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("Agentic access is disabled")
  end
end
