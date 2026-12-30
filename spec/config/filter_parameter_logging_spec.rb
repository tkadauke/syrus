require "rails_helper"

RSpec.describe "parameter log filtering" do
  it "filters credential-bearing request parameters" do
    parameters = {
      "user" => { "codex_auth_json" => "codex-auth" },
      "credential" => { "payload" => "private-key" },
      "kubernetes_cluster" => { "kubeconfig" => "cluster-credentials" },
      "authorization" => "Bearer request-token",
      "Authorization" => "Bearer request-token",
      "api_token" => "api-token",
      "credential_id" => 12,
      "connection_id" => "mysql://private",
      "replica_connection_id" => "postgres://private",
      "draft" => { "sql" => "SELECT ?", "parameters" => [ { "value" => "private" } ] },
      "code" => "oauth-code"
    }

    filtered = ActiveSupport::ParameterFilter
      .new(Rails.application.config.filter_parameters)
      .filter(parameters)

    expect(filtered).to eq(
      "user" => { "codex_auth_json" => "[FILTERED]" },
      "credential" => { "payload" => "[FILTERED]" },
      "kubernetes_cluster" => { "kubeconfig" => "[FILTERED]" },
      "authorization" => "[FILTERED]",
      "Authorization" => "[FILTERED]",
      "api_token" => "[FILTERED]",
      "credential_id" => "[FILTERED]",
      "connection_id" => "[FILTERED]",
      "replica_connection_id" => "[FILTERED]",
      "draft" => { "sql" => "[FILTERED]", "parameters" => "[FILTERED]" },
      "code" => "[FILTERED]"
    )
  end
end
