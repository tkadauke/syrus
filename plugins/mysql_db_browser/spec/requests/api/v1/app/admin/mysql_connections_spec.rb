require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/mysql_connections", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:member) { Factories.user(admin: false) }

  def parse_body = JSON.parse(response.body)

  def enable_plugin!
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
  end

  it "is disabled by default (plugin disabled)" do
    sign_in_as(admin)

    get "/api/v1/app/admin/mysql_connections"

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("plugin_disabled")
  end

  it "rejects non-admins" do
    enable_plugin!
    sign_in_as(member)

    get "/api/v1/app/admin/mysql_connections"

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  describe "as an admin with the plugin enabled" do
    before do
      enable_plugin!
      sign_in_as(admin)
    end

    it "lists connections without exposing plaintext credentials" do
      Factories.mysql_connection(label: "Staging", password: "s3cret")

      get "/api/v1/app/admin/mysql_connections"

      expect(response).to have_http_status(:ok)
      connection = parse_body.fetch("mysql_connections").first
      expect(connection["label"]).to eq("Staging")
      expect(connection["has_password"]).to be(true)
      expect(connection).not_to have_key("password")
      expect(connection).not_to have_key("credentials")
      expect(response.body).not_to include("s3cret")
      expect(parse_body).not_to have_key("credential_scope_options")

      get "/api/v1/app/admin/mysql_connections/credential_scope_options"
      expect(parse_body.dig("credential_scope_options", "scopes").pluck("value")).to contain_exactly("user", "instance")
    end

    it "bulk-loads backing credentials for the connection list" do
      add_connection = lambda do |index|
        connection = Factories.mysql_connection(label: "Connection #{index}")
        MysqlDbBrowser::CredentialMaterial.store!(
          connection, "secret-#{index}", user: admin,
          scope_type: "user", scope_id: admin.id
        )
        connection.id
      end
      ids = [ add_connection.call(0) ]
      credential_reads = lambda do
        metrics = capture_performance_budget { get "/api/v1/app/admin/mysql_connections" }
        expect(response).to have_http_status(:ok)
        expect(parse_body.fetch("mysql_connections").pluck("id")).to match_array(ids)
        queries = metrics.fetch(:queries)
        queries.grep(/FROM ["`]?credential_store_credentials["`]?/i).size
      end

      one = credential_reads.call
      3.times { ids << add_connection.call(ids.length) }
      expect(credential_reads.call).to be <= one
    end

    it "creates a connection with credential-store-backed credentials" do
      post "/api/v1/app/admin/mysql_connections", params: {
        mysql_connection: {
          label: "Prod", host: "db.example.com", port: 3306, username: "app", password: "hunter2"
        }
      }

      expect(response).to have_http_status(:created)
      expect(response.body).not_to include("hunter2")

      connection = MysqlConnection.find(parse_body.dig("mysql_connection", "id"))
      expect(connection.password).to be_nil
      expect(MysqlDbBrowser::CredentialMaterial.credential_for(connection)).to have_attributes(
        credential_type: "mysql_db_browser.connection",
        scope_type: "user",
        scope_id: admin.id,
        payload: "hunter2",
        safe_metadata: include("host" => "db.example.com", "port" => 3306, "username" => "app"),
        target_constraints: include("allowed_hosts" => [ "db.example.com" ]),
        allowed_tools: match_array(MysqlDbBrowser::CredentialMaterial::ALLOWED_TOOLS)
      )
      expect(MysqlDbBrowser::CredentialMaterial.credential_for(connection).allowed_tools).not_to include("credential.exec")
      expect(connection.agentic_access_enabled).to be false
    end

    it "creates a connection with an explicitly selected manageable scope" do
      repository = Factories.repository(user: admin)

      post "/api/v1/app/admin/mysql_connections", params: {
        mysql_connection: {
          label: "Repo DB", host: "db.example.com", port: 3306, username: "app", password: "secret",
          credential_scope_type: "repository", credential_scope_id: repository.id
        }
      }

      expect(response).to have_http_status(:created)
      connection = MysqlConnection.find(parse_body.dig("mysql_connection", "id"))
      expect(MysqlDbBrowser::CredentialMaterial.credential_for(connection)).to have_attributes(
        scope_type: "repository", scope_id: repository.id
      )
      expect(parse_body.fetch("mysql_connection")).to include(
        "credential_scope_type" => "repository", "credential_scope_id" => repository.id, "legacy_credentials" => false
      )
    end

    it "rejects invalid params" do
      post "/api/v1/app/admin/mysql_connections", params: { mysql_connection: { label: "", host: "", username: "" } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(MysqlConnection.count).to eq(0)
    end

    it "updates a connection, optionally rotating the password" do
      connection = Factories.mysql_connection(password: "old-pass")

      patch "/api/v1/app/admin/mysql_connections/#{connection.id}", params: {
        mysql_connection: { label: "Renamed", password: "new-pass" }
      }

      expect(response).to have_http_status(:ok)
      connection.reload
      expect(connection.label).to eq("Renamed")
      expect(connection.password).to be_nil
      expect(MysqlDbBrowser::CredentialMaterial.credential_for(connection).payload).to eq("new-pass")
    end

    it "leaves the password untouched when not supplied on update" do
      connection = Factories.mysql_connection(password: "keep-me")

      patch "/api/v1/app/admin/mysql_connections/#{connection.id}", params: { mysql_connection: { label: "Renamed" } }

      expect(response).to have_http_status(:ok)
      expect(connection.reload.password).to eq("keep-me")
    end

    it "leaves a credential-store-backed password untouched and syncs metadata when not supplied on update" do
      post "/api/v1/app/admin/mysql_connections", params: {
        mysql_connection: { label: "Prod", host: "db.example.com", port: 3306, username: "app", password: "keep-me" }
      }
      connection = MysqlConnection.find(parse_body.dig("mysql_connection", "id"))
      credential = MysqlDbBrowser::CredentialMaterial.credential_for(connection)
      rotated_at = credential.last_rotated_at

      patch "/api/v1/app/admin/mysql_connections/#{connection.id}", params: {
        mysql_connection: { label: "Renamed", host: "db.example.com", port: 3306, username: "reporter" }
      }

      expect(response).to have_http_status(:ok)
      connection.reload
      credential.reload
      expect(credential.payload).to eq("keep-me")
      expect(credential.last_rotated_at.to_i).to eq(rotated_at.to_i)
      expect(credential.safe_metadata).to include("host" => "db.example.com", "port" => 3306, "username" => "reporter")
      expect(credential.target_constraints).to include("allowed_hosts" => [ "db.example.com" ])

      expect(Mysql2::Client).to receive(:new).with(hash_including(host: "db.example.com", port: 3306, username: "reporter", password: "keep-me"))
        .and_return(instance_double(Mysql2::Client, query: [], close: nil))
      post "/api/v1/app/admin/mysql_connections/#{connection.id}/test"

      expect(response).to have_http_status(:ok)
      expect(parse_body["success"]).to be(true)
    end

    %i[inline credential_store].each do |storage|
      it "protects the #{storage} password when changing the MySQL host or port" do
        connection = Factories.mysql_connection(host: "original.example.com", password: "old-pass")
        if storage == :credential_store
          credential = MysqlDbBrowser::CredentialMaterial.store!(connection, "old-pass", user: admin)
        end
        path = "/api/v1/app/admin/mysql_connections/#{connection.id}"

        [ { host: "new.example.com" }, { port: 3307, password: "  " } ].each do |change|
          patch path, params: { mysql_connection: change }, as: :json

          expect(response).to have_http_status(:unprocessable_content)
          expect(response.body).not_to include("old-pass")
          expect(connection.reload).to have_attributes(host: "original.example.com", port: 3306,
            credential_store_credential_id: credential&.id)
          if credential
            expect(credential.reload).to have_attributes(payload: "old-pass",
              safe_metadata: include("host" => "original.example.com", "port" => 3306),
              target_constraints: include("allowed_hosts" => [ "original.example.com" ]))
          else
            expect(connection.password).to eq("old-pass")
          end
        end

        patch path, params: { mysql_connection: { host: "new.example.com", port: 3307, password: "new-pass" } }, as: :json
        expect(response).to have_http_status(:ok)
        expect(connection.reload).to have_attributes(host: "new.example.com", port: 3307, password: nil)
        expect(MysqlDbBrowser::CredentialMaterial.credential_for(connection)).to have_attributes(payload: "new-pass",
          target_constraints: include("allowed_hosts" => [ "new.example.com" ]))
      end
    end

    it "allows a passwordless MySQL profile to change ports without adding a password" do
      connection = Factories.mysql_connection
      patch "/api/v1/app/admin/mysql_connections/#{connection.id}", params: { mysql_connection: { port: 3307 } }
      expect(response).to have_http_status(:ok)
      expect(connection.reload.port).to eq(3307)
      expect(connection.has_password?).to be(false)
    end

    it "deletes a connection" do
      connection = Factories.mysql_connection

      delete "/api/v1/app/admin/mysql_connections/#{connection.id}"

      expect(response).to have_http_status(:no_content)
      expect(MysqlConnection.where(id: connection.id)).not_to exist
    end

    describe "test_connection" do
      it "reports success without persisting a draft connection" do
        allow(Mysql2::Client).to receive(:new).and_return(instance_double(Mysql2::Client, query: [], close: nil))

        expect {
          post "/api/v1/app/admin/mysql_connections/test", params: {
            mysql_connection: { label: "Draft", host: "db.example.com", port: 3306, username: "app", password: "x" }
          }
        }.not_to change(MysqlConnection, :count)

        expect(response).to have_http_status(:ok)
        expect(parse_body["success"]).to be(true)
      end

      it "reports failure without persisting anything" do
        allow(Mysql2::Client).to receive(:new).and_raise(Mysql2::Error, "Access denied")

        expect {
          post "/api/v1/app/admin/mysql_connections/test", params: {
            mysql_connection: { label: "Draft", host: "db.example.com", port: 3306, username: "app", password: "wrong" }
          }
        }.not_to change(MysqlConnection, :count)

        expect(response).to have_http_status(:ok)
        expect(parse_body["success"]).to be(false)
        expect(parse_body["error"]).to eq(I18n.t("mysql_db_browser.test_failed"))
      end

      it "tests an existing connection using its stored credentials" do
        connection = Factories.mysql_connection(password: "stored-pass")
        expect(Mysql2::Client).to receive(:new).with(hash_including(password: "stored-pass"))
          .and_return(instance_double(Mysql2::Client, query: [], close: nil))

        post "/api/v1/app/admin/mysql_connections/#{connection.id}/test"

        expect(response).to have_http_status(:ok)
        expect(parse_body["success"]).to be(true)
      end

      it "tests an existing credential-store-backed connection through a broker lease" do
        post "/api/v1/app/admin/mysql_connections", params: {
          mysql_connection: { label: "Prod", host: "db.example.com", port: 3306, username: "app", password: "stored-pass" }
        }
        connection = MysqlConnection.find(parse_body.dig("mysql_connection", "id"))
        expect(Mysql2::Client).to receive(:new).with(hash_including(password: "stored-pass"))
          .and_return(instance_double(Mysql2::Client, query: [], close: nil))

        post "/api/v1/app/admin/mysql_connections/#{connection.id}/test"

        expect(response).to have_http_status(:ok)
        expect(parse_body["success"]).to be(true)
        expect(CredentialStore::CredentialAccessEvent.where(action: "lease").last).to have_attributes(
          credential: MysqlDbBrowser::CredentialMaterial.credential_for(connection),
          user: admin,
          surface: "admin",
          action: "lease",
          result: "allowed"
        )
      end
    end
  end

  it "rejects schema and editor requests after the selected server changes" do
    enable_plugin!
    sign_in_as(admin)
    profile = Factories.mysql_connection
    review = { engine: profile.engine, revision: profile.updated_at.iso8601(6) }
    profile.update!(host: "replacement.example", updated_at: 1.minute.from_now)
    expect(Mysql2::Client).not_to receive(:new)
    get "/api/v1/app/admin/mysql_connections/#{profile.id}/schema", params: review
    expect(response).to have_http_status(:conflict)
    post "/api/v1/app/admin/mysql_connections/#{profile.id}/query", params: review.merge(mysql_query: { sql: "SELECT 1" }), as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "scopes Actions to admins and returns only connection identities while enabled" do
    enable_plugin!
    connection = Factories.mysql_connection(label: "Warehouse", password: "never-return")
    params = { provider: "mysql_db_browser.connections", route: "/", selection: [], command: "test", query: "ware" }
    sign_in_as(member)
    post "/api/v1/app/actions/discover", params: params.merge(account: member.id), as: :json
    expect(parse_body.fetch("rows")).to be_empty
    sign_in_as(admin)
    post "/api/v1/app/actions/lookup", params: params.merge(account: admin.id), as: :json
    expect(parse_body.fetch("rows").sole).to match("type" => "mysql", "id" => connection.id.to_s,
      "revision" => connection.updated_at.iso8601(6), "label" => include("Warehouse"))
    expect(response.body).not_to include("never-return")
    revision = parse_body.fetch("rows").sole.fetch("revision")
    connection.update!(label: "Replacement", updated_at: 1.minute.from_now)
    post "/api/v1/app/admin/mysql_connections/#{connection.id}/test", params: {
      account: admin.id, revision: revision, mysql_connection: { engine: "mysql" }
    }, as: :json
    expect(response).to have_http_status(:conflict)
    delete "/api/v1/app/admin/mysql_connections/#{connection.id}", params: { revision: revision }
    expect(response).to have_http_status(:conflict)
    expect(connection.reload.label).to eq("Replacement")
    delete "/api/v1/app/admin/mysql_connections/#{connection.id}", params: { revision: connection.updated_at.iso8601(6) }
    expect(response).to have_http_status(:no_content)
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: false)
    post "/api/v1/app/actions/lookup", params: params.merge(account: admin.id), as: :json
    expect(response).to have_http_status(:conflict)
  end
end
