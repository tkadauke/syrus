require "rails_helper"
require_relative "../../../../../support/mysql_diagnostics"

RSpec.describe "API: /api/v1/app/admin/mysql", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }

  def parse_body = JSON.parse(response.body)

  it "is disabled by default" do
    sign_in_as(admin)

    get "/api/v1/app/admin/mysql"

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("plugin_disabled")
  end

  it "requires MySQL when the plugin is enabled" do
    sign_in_as(admin)
    PluginRecord.find_by!(name: "admin_mysql").update!(enabled: true)

    get "/api/v1/app/admin/mysql"

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("mysql_unavailable")
  end

  it "rejects non-decimal thread ids before executing a kill" do
    sign_in_as(admin)
    PluginRecord.find_by!(name: "admin_mysql").update!(enabled: true)
    allow(AdminMysql::Inspector).to receive(:mysql?).and_return(true)

    post "/api/v1/app/admin/mysql/kill_query", params: { thread_id: "0x10" }

    expect(response).to have_http_status(:bad_request)
    expect(parse_body.dig("error", "code")).to eq("bad_request")
  end

  it "does not advertise the admin page on SQLite" do
    sign_in_as(admin)
    PluginRecord.find_by!(name: "admin_mysql").update!(enabled: true)

    get "/api/v1/app/admin/plugin_pages"

    expect(response).to have_http_status(:ok)
    page_ids = parse_body.fetch("pages").map { |page| page.fetch("id") }
    expect(page_ids).not_to include("admin_mysql.mysql")
  end

  include MysqlDiagnostics

  it "withdraws termination targets when MySQL cannot report statement events" do
    sign_in_as(admin)
    PluginRecord.find_by!(name: "admin_mysql").update!(enabled: true)
    stub_mysql(processes: [ { "Id" => 12, "Command" => "Query", "Info" => "SELECT 123" } ])
    allow(mysql_connection).to receive(:exec_query).with(/events_statements_current/).and_raise(ActiveRecord::StatementInvalid)
    post "/api/v1/app/actions/lookup", params: { account: admin.id, provider: "admin_mysql.queries", route: "/",
      selection: [], command: "terminate", query: "" }, as: :json
    expect(parse_body).to include("rows" => [], "failed" => false)
    post "/api/v1/app/admin/mysql/kill_query", params: { thread_id: 12, revision: "stale" }, as: :json
    expect(parse_body).to include("killed" => false)
    expect(mysql_connection).not_to have_received(:execute).with(/KILL/)
  end

  it "keeps SQL out of Actions and declines a replacement statement on the reviewed thread" do
    sign_in_as(admin)
    PluginRecord.find_by!(name: "admin_mysql").update!(enabled: true)
    process = { "Id" => 12, "Command" => "Query", "Info" => "SELECT 123" }
    stub_mysql(processes: [ process, { "Id" => 13, "Command" => "Sleep" } ])
    process.merge!("THREAD_ID" => 42, "EVENT_ID" => 7)
    allow(mysql_connection).to receive(:exec_query).with(/events_statements_current/) { [ process.dup ] }
    post "/api/v1/app/actions/lookup", params: { account: admin.id, provider: "admin_mysql.queries", route: "/",
      selection: [], command: "terminate", query: "" }, as: :json
    row = parse_body.fetch("rows").sole
    expect(row).to match("id" => "12", "type" => "mysql_thread", "revision" => /\A\h{64}\z/, "label" => "#12")
    get "/api/v1/app/admin/mysql", params: { review_thread: row["id"], revision: row["revision"] }
    expect(parse_body.fetch("process")).to include("id" => 12, "info" => "SELECT ?")
    process["Info"] = "SELECT 456"
    post "/api/v1/app/admin/mysql/kill_query", params: { thread_id: 12, revision: row["revision"] }
    expect(parse_body).to include("killed" => false)
    expect(mysql_connection).not_to have_received(:execute).with(/KILL/)
    process.merge!("Info" => "SELECT 123", "EVENT_ID" => 9)
    post "/api/v1/app/admin/mysql/kill_query", params: { thread_id: 12, revision: row["revision"] }
    expect(parse_body).to include("killed" => false)
    process["EVENT_ID"] = nil
    post "/api/v1/app/admin/mysql/kill_query", params: { thread_id: 12, revision: row["revision"] }
    expect(parse_body).to include("killed" => false)
    expect(mysql_connection).not_to have_received(:execute).with(/KILL/)

    process["EVENT_ID"] = 10
    post "/api/v1/app/actions/lookup", params: { account: admin.id, provider: "admin_mysql.queries", route: "/",
      selection: [], command: "terminate", query: "" }, as: :json
    row = parse_body.fetch("rows").sole
    post "/api/v1/app/admin/mysql/kill_query", params: { thread_id: 12, revision: row["revision"] }
    expect(parse_body).to include("killed" => true, "thread_id" => 12)
  end
end
