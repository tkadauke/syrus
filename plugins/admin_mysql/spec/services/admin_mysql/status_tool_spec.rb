require "rails_helper"
require_relative "../../support/mysql_diagnostics"

RSpec.describe AdminMysql::StatusTool do
  include MysqlDiagnostics
  let!(:admin) { Factories.user(admin: true) }
  it "refuses direct invocation from a non-admin context" do
    chat = ChatSession.create!(user: Factories.user(admin: false))
    stub_mysql

    response = described_class.call(server_context: { chat_session: chat })

    expect_no_mysql_access
    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("Unauthorized")
  end

  it "reads status when invoked from an admin context" do
    chat = ChatSession.create!(user: admin)
    stub_mysql(processes: status_processes)

    response = described_class.call(server_context: { chat_session: chat }, limit: 5)

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first.fetch(:text))
    expect(payload.fetch("process_list").pluck("id")).to eq([ 6, 5, 4, 3, 2 ])
  end
end
