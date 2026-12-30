require "rails_helper"
require_relative "../../support/mysql_diagnostics"

RSpec.describe AdminMysql::ChatToolSet do
  include MysqlDiagnostics
  let!(:admin) { Factories.user(admin: true) }
  let(:admin_chat) { ChatSession.create!(user: admin) }
  let(:regular_chat) { ChatSession.create!(user: Factories.user(admin: false)) }

  it "is shared with coworker chats; availability stays gated on the owner being an admin" do
    expect(Mcp::ChatToolParity.plugin_exceptions([ described_class ])).to be_empty
    expect(Mcp::ChatToolParity.plugin_report([ described_class ])).to eq([])
  end

  it "is unavailable outside MySQL even for admins" do
    allow(AdminMysql).to receive(:mysql?).and_return(false)

    expect(described_class.available_for?(admin_chat, tier: :essential)).to be(false)
  end

  it "is unavailable for non-admin chats" do
    allow(AdminMysql).to receive(:mysql?).and_return(true)

    expect(described_class.available_for?(regular_chat, tier: :essential)).to be(false)
  end

  it "exposes live status and kill-query MCP commands" do
    tools = described_class.tool_definitions(tier: :essential)

    expect(tools.map { |tool| tool.fetch(:name) }).to include(
      "admin_mysql_status",
      "admin_mysql_kill_query"
    )
    expect(tools.find { |tool| tool.fetch(:name) == "admin_mysql_kill_query" }.dig(:input_schema, :required)).to eq([ "thread_id" ])
    expect(tools.to_h { |tool| [ tool.fetch(:name), tool.fetch(:capability_descriptor).operation ] }).to include(
      "admin_mysql_status" => "mysql.admin/status@v1",
      "admin_mysql_kill_query" => "mysql.admin/kill_query@v1"
    )
  end

  it "creates a pending action with the current statement instead of killing immediately" do
    stub_mysql(processes: [
      { "Id" => 42, "Info" => "SELECT * FROM jobs WHERE token = 'top-secret'", "User" => "syrus",
        "Host" => "worker:3306", "db" => "syrus_production", "Time" => 12, "State" => "executing" }
    ])
    verifier = AdminMysql::Inspector.new.process(42).fetch(:statement_verifier)

    response = described_class.new.handle("admin_mysql_kill_query", { "thread_id" => 42 }, { chat_session: admin_chat })

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    action = admin_chat.pending_actions.find(payload.fetch("pending_action_id"))
    expect(action).to have_attributes(
      action: "admin_mysql_kill_query",
      state: "pending",
      user: admin,
      payload: {
        "thread_id" => 42,
        "statement" => "SELECT * FROM jobs WHERE token = ?",
        "user" => "syrus",
        "host" => "worker:3306",
        "database" => "syrus_production",
        "time_seconds" => 12,
        "query_state" => "executing",
        "statement_verifier" => verifier
      }
    )
    expect(payload).to include(
      "thread_id" => 42,
      "statement" => "SELECT * FROM jobs WHERE token = ?",
      "user" => "syrus",
      "host" => "worker:3306",
      "database" => "syrus_production",
      "time_seconds" => 12,
      "query_state" => "executing"
    )
    expect(response.content.first[:text]).not_to include("top-secret")
    expect(mysql_connection).not_to have_received(:execute).with(/\AKILL /)
  end

  it "refuses kill-query dispatch outside an admin chat context" do
    stub_mysql

    response = described_class.new.handle("admin_mysql_kill_query", { "thread_id" => 42 }, { run_id: 1 })

    expect_no_mysql_access
    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("Unauthorized")
  end

  it "refuses direct kill-query dispatch from non-admin chats" do
    stub_mysql

    response = described_class.new.handle("admin_mysql_kill_query", { "thread_id" => 42 }, { chat_session: regular_chat })

    expect_no_mysql_access
    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("Unauthorized")
  end

  it "refuses direct status dispatch from non-admin chats" do
    stub_mysql

    response = described_class.new.handle("admin_mysql_status", {}, { chat_session: regular_chat })

    expect_no_mysql_access
    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("Unauthorized")
  end
end
