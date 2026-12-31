require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::CredentialRefresher do
  include KubeToolExamples

  let(:admin) { Factories.user(admin: true) }
  let(:cluster) { Factories.kubernetes_cluster }
  let(:now) { Time.zone.parse("2026-10-17 12:00:00") }

  def jwt(expiry)
    [ { alg: "none" }, { exp: expiry.to_i }, "" ].map { |part| Base64.urlsafe_encode64(JSON.generate(part), padding: false) }.join(".")
  end

  def kubeconfig(id_token:, refresh_token: nil)
    YAML.dump(
      "current-context" => "default",
      "clusters" => [ { "name" => "cluster", "cluster" => { "server" => "https://k8s.example.com" } } ],
      "contexts" => [ { "name" => "default", "context" => { "cluster" => "cluster", "user" => "user" } } ],
      "users" => [ { "name" => "user", "user" => { "auth-provider" => { "name" => "oidc", "config" => {
        "id-token" => id_token, "refresh-token" => refresh_token, "client-id" => "syrus", "idp-issuer-url" => "https://idp.example.com"
      }.compact } } } ]
    )
  end

  def attach(payload, expires_at:)
    credential = kube_credential(user: admin, payload:, expires_at:, allowed_surfaces: %w[admin], allowed_tools: %w[k8s_cluster_admin])
    cluster.update!(credential_store_credential_id: credential.id)
    credential
  end

  def stub_refresh(body)
    stub_request(:get, "https://idp.example.com/.well-known/openid-configuration")
      .to_return(body: JSON.generate(token_endpoint: "https://idp.example.com/token"))
    stub_request(:post, "https://idp.example.com/token").to_return(body: body)
  end

  def oidc_payload(credential)
    YAML.safe_load(credential.reload.payload).fetch("users").first.fetch("user").fetch("auth-provider").fetch("config")
  end

  it "marks an expiring non-refreshable credential for operator rotation" do
    credential = attach(kubeconfig(id_token: jwt(now + 5.minutes)), expires_at: now + 5.minutes)

    expect(described_class.call(cluster, now: now)).to eq(:operator_action_required)
    expect(cluster.reload.credential_refresh_status).to eq("expiring")
    expect(cluster.credential_refresh_error).to include("Paste a replacement kubeconfig")
    expect(oidc_payload(credential)).to include("id-token" => jwt(now + 5.minutes))
  end

  it "records refresh failure without replacing encrypted material" do
    credential = attach(kubeconfig(id_token: jwt(now + 5.minutes), refresh_token: "refresh-secret"), expires_at: now + 5.minutes)
    stub_request(:get, "https://idp.example.com/.well-known/openid-configuration").to_return(status: 502)

    expect(described_class.call(cluster, now: now)).to eq(:failed)
    expect(cluster.reload.credential_refresh_status).to eq("failed")
    expect(oidc_payload(credential)).to include("refresh-token" => "refresh-secret")
    expect(credential.access_events.last).to have_attributes(action: "rotate", surface: "api", result: "failed")
  end

  it "atomically stores refreshed OIDC material and recovers health" do
    credential = attach(kubeconfig(id_token: jwt(now + 5.minutes), refresh_token: "old-refresh"), expires_at: now + 5.minutes)
    refreshed_expiry = now + 1.hour
    stub_refresh(JSON.generate(id_token: jwt(refreshed_expiry), refresh_token: "new-refresh"))

    expect(described_class.call(cluster, now: now)).to eq(:refreshed)
    expect(credential.reload.expires_at).to eq(refreshed_expiry)
    expect(oidc_payload(credential)).to include("refresh-token" => "new-refresh", "id-token" => jwt(refreshed_expiry))
    expect(credential.payload).not_to include("old-refresh")
    expect(cluster.reload).to have_attributes(credential_refresh_status: "healthy", credential_refresh_error: nil)
    expect(credential.access_events.last).to have_attributes(action: "rotate", surface: "api", result: "allowed")
  end

  it "rejects an already-expired token returned by the identity provider" do
    credential = attach(kubeconfig(id_token: jwt(now + 5.minutes), refresh_token: "old-refresh"), expires_at: now + 5.minutes)
    stub_refresh(JSON.generate(id_token: jwt(now - 1.minute)))

    expect(described_class.call(cluster, now: now)).to eq(:failed)
    expect(oidc_payload(credential)).to include("refresh-token" => "old-refresh")
    expect(cluster.reload.credential_refresh_status).to eq("failed")
  end

  it "keeps a rotated refresh token when the response has no id token" do
    old_id_token = jwt(now + 5.minutes)
    credential = attach(kubeconfig(id_token: old_id_token, refresh_token: "old-refresh"), expires_at: now + 5.minutes)
    stub_refresh(JSON.generate(refresh_token: "new-refresh"))

    expect(described_class.call(cluster, now: now)).to eq(:failed)
    expect(oidc_payload(credential)).to include("refresh-token" => "new-refresh", "id-token" => old_id_token)
    expect(credential.expires_at).to eq(now + 5.minutes)
    expect(cluster.reload.credential_refresh_status).to eq("failed")
  end

  it "keeps a rotated refresh token when the new id token has no future expiry" do
    old_id_token = jwt(now + 5.minutes)
    credential = attach(kubeconfig(id_token: old_id_token, refresh_token: "old-refresh"), expires_at: now + 5.minutes)
    stub_refresh(JSON.generate(id_token: jwt(now - 1.minute), refresh_token: "new-refresh"))

    expect(described_class.call(cluster, now: now)).to eq(:failed)
    expect(oidc_payload(credential)).to include("refresh-token" => "new-refresh", "id-token" => old_id_token)
    expect(credential.expires_at).to eq(now + 5.minutes)
    expect(cluster.reload.credential_refresh_status).to eq("failed")
  end

  it "keeps a rotated refresh token when the rotated kubeconfig will not parse" do
    old_id_token = jwt(now + 5.minutes)
    credential = attach(kubeconfig(id_token: old_id_token, refresh_token: "old-refresh"), expires_at: now + 5.minutes)
    stub_refresh(JSON.generate(id_token: jwt(now + 1.hour), refresh_token: "new-refresh"))
    credential.update!(payload: credential.payload.sub("https://k8s.example.com", "invalid-server"))

    expect(described_class.call(cluster, now: now)).to eq(:failed)
    expect(oidc_payload(credential)).to include("refresh-token" => "new-refresh", "id-token" => old_id_token)
    expect(credential.expires_at).to eq(now + 5.minutes)
    expect(cluster.reload.credential_refresh_status).to eq("failed")
  end

  it "requires operator action when the provider may have rotated before the response was lost" do
    credential = attach(kubeconfig(id_token: jwt(now + 5.minutes), refresh_token: "old-refresh"), expires_at: now + 5.minutes)
    stub_request(:get, "https://idp.example.com/.well-known/openid-configuration")
      .to_return(body: JSON.generate(token_endpoint: "https://idp.example.com/token"))
    stub_request(:post, "https://idp.example.com/token").to_raise(Net::ReadTimeout)

    expect(described_class.call(cluster, now: now)).to eq(:operator_action_required)
    expect(oidc_payload(credential)).to include("refresh-token" => "old-refresh")
    expect(cluster.reload.credential_refresh_status).to eq("operator_action_required")
    expect(cluster.credential_refresh_error).to be_present
    expect(credential.access_events).to include(have_attributes(action: "rotate", result: "failed"))
  end

  it "requires operator action when a successful token response is malformed" do
    credential = attach(kubeconfig(id_token: jwt(now + 5.minutes), refresh_token: "old-refresh"), expires_at: now + 5.minutes)
    stub_refresh("not-json")

    expect(described_class.call(cluster, now: now)).to eq(:operator_action_required)
    expect(oidc_payload(credential)).to include("refresh-token" => "old-refresh")
    expect(cluster.reload.credential_refresh_status).to eq("operator_action_required")
    expect(cluster.credential_refresh_error).to be_present
    expect(credential.access_events).to include(have_attributes(action: "rotate", result: "failed"))
  end

  it "requires operator action when a successful token response is valid non-object JSON" do
    credential = attach(kubeconfig(id_token: jwt(now + 5.minutes), refresh_token: "old-refresh"), expires_at: now + 5.minutes)
    stub_refresh(JSON.generate([]))

    expect(described_class.call(cluster, now: now)).to eq(:operator_action_required)
    expect(oidc_payload(credential)).to include("refresh-token" => "old-refresh")
    expect(cluster.reload.credential_refresh_status).to eq("operator_action_required")
    expect(cluster.credential_refresh_error).to be_present
    expect(credential.access_events).to include(have_attributes(action: "rotate", result: "failed"))
  end

  it "records malformed discovery as an ordinary refresh failure" do
    credential = attach(kubeconfig(id_token: jwt(now + 5.minutes), refresh_token: "old-refresh"), expires_at: now + 5.minutes)
    stub_request(:get, "https://idp.example.com/.well-known/openid-configuration").to_return(body: "not-json")

    expect(described_class.call(cluster, now: now)).to eq(:failed)
    expect(oidc_payload(credential)).to include("refresh-token" => "old-refresh")
    expect(cluster.reload.credential_refresh_status).to eq("failed")
  end

  it "checks the latest credential even when the job holds a stale cluster" do
    credential = attach(kubeconfig(id_token: jwt(now + 5.minutes)), expires_at: now + 5.minutes)
    # Another writer already rotated the credential after the job loaded its cluster.
    stale_cluster = KubernetesCluster.find(cluster.id)
    replacement = attach(kubeconfig(id_token: jwt(now + 1.hour)), expires_at: now + 1.hour)

    expect(described_class.call(stale_cluster, now: now)).to eq(:current)
    expect(cluster.reload.credential_store_credential_id).to eq(replacement.id)
    expect(cluster.credential_refresh_attempted_at).to be_nil
    expect(credential.reload.expires_at).to eq(now + 5.minutes)
  end
end
