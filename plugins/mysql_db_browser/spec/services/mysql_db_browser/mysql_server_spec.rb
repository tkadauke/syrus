require "rails_helper"

# Opt in only on a disposable local MySQL 8 instance with a root test account.
if ENV["BROWSER_MYSQL_PORT"]
  RSpec.describe "MySQL browser server contract", type: :request do
    it "isolates same-named tables, pages previews, caps raw reads and records server timeouts" do
      admin = Factories.user(admin: true)
      PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
      Syrus::PluginRegistry.clear_plugin_record_cache!
      sign_in_as(admin)
      port = Integer(ENV.fetch("BROWSER_MYSQL_PORT"))
      db = Mysql2::Client.new(host: "127.0.0.1", port:, username: "root")
      connection = Factories.mysql_connection(host: "127.0.0.1", port:, username: "root", password: "", default_database: nil)
      path = "/api/v1/app/admin/mysql_connections/#{connection.id}"
      names = Array.new(2) { "browser_#{SecureRandom.hex(6)}" }
      names.each_with_index do |name, index|
        db.query("CREATE DATABASE `#{name}`")
        db.query("CREATE TABLE `#{name}`.`order` (id int PRIMARY KEY, label varchar(60))")
        db.query("INSERT INTO `#{name}`.`order` VALUES (1,'#{index}a'), (2,'#{index}b')")
        get "#{path}/schema/#{name}/tables/order/content", params: { page: 2, per_page: 1 }
        expect(response.parsed_body.fetch("rows")).to eq([ [ 2, "#{index}b" ] ])
      end
      source = "FROM information_schema.columns a CROSS JOIN information_schema.columns b"
      post "#{path}/query", params: { mysql_query: { sql: "SELECT 1 #{source}" } }
      expect(response.parsed_body).to include("row_count" => 100, "truncated" => true)
      stub_const("MysqlDbBrowser::QueryExecutor::QUERY_TIMEOUT_MS", 10)
      post "#{path}/query", params: { mysql_query: { sql: "SELECT COUNT(*) #{source}" } }
      expect(response.parsed_body.fetch("available")).to be(false)
      expect(MysqlQueryAudit.last).to have_attributes(success: false, error_message: /time|interrupt/i)
    ensure
      names&.each { |name| db.query("DROP DATABASE IF EXISTS `#{name}`") }
      db&.close
    end
  end
end
