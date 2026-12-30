require "rails_helper"
require Rails.root.join("plugins/mysql_db_browser/spec/support/mysql_schema_client")

RSpec.describe MysqlDbBrowser::ListDatabasesTool do
  include MysqlSchemaClient

  let(:connection) { Factories.mysql_connection(agentic_access_enabled: true) }
  let(:chat_session) { ChatSession.create!(user: Factories.user(admin: true)) }

  def call(mysql_connection_id:)
    described_class.call(server_context: { chat_session: chat_session }, mysql_connection_id: mysql_connection_id)
  end

  it "returns the connection's databases payload" do
    MysqlDbBrowser::CredentialMaterial.store!(connection, "secret", user: chat_session.user)
    stub_schema_client

    response = call(mysql_connection_id: connection.id)

    expect(response.error?).to be(false)
    expect(JSON.parse(response.content.first[:text], symbolize_names: true)).to include(
      available: true, databases: [ include(name: "app_prod", system_schema: false) ]
    )
    expect(MysqlQueryAudit.last).to have_attributes(mysql_connection: connection, user: chat_session.user, success: true)
  end

  it "refuses when the connection has agentic access disabled" do
    disabled = Factories.mysql_connection(agentic_access_enabled: false)

    response = call(mysql_connection_id: disabled.id)

    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("Agentic access is disabled")
  end

  it "refuses for an unknown connection id" do
    response = call(mysql_connection_id: -1)

    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("was not found")
  end

  it "surfaces a connection failure as an error response" do
    MysqlDbBrowser::CredentialMaterial.store!(connection, "secret", user: chat_session.user)
    stub_schema_client(unavailable: true)

    response = call(mysql_connection_id: connection.id)

    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("Access denied")
  end
end
