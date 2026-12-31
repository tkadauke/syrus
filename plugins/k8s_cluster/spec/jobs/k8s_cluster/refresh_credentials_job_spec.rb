require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::RefreshCredentialsJob do
  include KubeToolExamples

  it "runs on the plugin queue" do
    expect(described_class.new.queue_name).to eq("plugin_k8s_cluster")
  end

  it "checks every cluster while the plugin is enabled" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    user = Factories.user(admin: true)
    clusters = Array.new(2) do
      cluster = Factories.kubernetes_cluster
      payload = K8sCluster::ClusterCredential.build_kubeconfig(api_server_url: cluster.api_server_url, credentials: { "token" => "expiring" })
      credential = kube_credential(user:, payload:, expires_at: 5.minutes.from_now)
      cluster.update!(credential_store_credential_id: credential.id)
      cluster
    end

    described_class.perform_now

    expect(clusters.map(&:reload)).to all(have_attributes(credential_refresh_status: "expiring", credential_refresh_attempted_at: be_present))
  end
end
