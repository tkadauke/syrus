require "rails_helper"
require Rails.root.join("plugins/mysql_db_browser/spec/support/mysql_schema_client")

RSpec.describe "API: /api/v1/app/admin/mysql_connections/:id/schema", type: :request do
  include MysqlSchemaClient

  let!(:admin) { Factories.user(admin: true) }
  let(:member) { Factories.user(admin: false) }
  let(:connection) { Factories.mysql_connection(label: "Staging", password: "s3cret") }

  def parse_body = JSON.parse(response.body)

  def enable_plugin!
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
  end

  it "is disabled by default (plugin disabled)" do
    sign_in_as(admin)

    get "/api/v1/app/admin/mysql_connections/#{connection.id}/schema"

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("plugin_disabled")
  end

  it "rejects non-admins" do
    enable_plugin!
    sign_in_as(member)

    get "/api/v1/app/admin/mysql_connections/#{connection.id}/schema"

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  describe "as an admin with the plugin enabled" do
    before do
      enable_plugin!
      sign_in_as(admin)
    end

    it "404s for an unknown connection id" do
      get "/api/v1/app/admin/mysql_connections/999999/schema"

      expect(response).to have_http_status(:not_found)
    end

    it "lists databases" do
      stub_schema_client

      get "/api/v1/app/admin/mysql_connections/#{connection.id}/schema"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("databases", 0, "name")).to eq("app_prod")
    end

    it "reports a bad gateway when the connection is unavailable" do
      stub_schema_client(unavailable: true)

      get "/api/v1/app/admin/mysql_connections/#{connection.id}/schema"

      expect(response).to have_http_status(:bad_gateway)
      expect(parse_body.dig("error", "code")).to eq("connection_unavailable")
    end

    it "lists tables for a database" do
      stub_schema_client

      get "/api/v1/app/admin/mysql_connections/#{connection.id}/schema/app_prod/tables"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("tables", 0, "name")).to eq("users")
    end

    it "returns table detail" do
      stub_schema_client

      get "/api/v1/app/admin/mysql_connections/#{connection.id}/schema/app_prod/tables/users"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("columns", "rows", 0, "name")).to eq("id")
    end

    it "404s when the requested table does not exist" do
      stub_schema_client

      get "/api/v1/app/admin/mysql_connections/#{connection.id}/schema/app_prod/tables/missing"

      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "code")).to eq("not_found")
    end
  end
end
