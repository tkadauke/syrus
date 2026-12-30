require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::RestartRolloutTool do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:chat_session) { cluster_chat }

  let(:cluster) { Factories.kubernetes_cluster(agentic_access_enabled: true, allow_writes: true) }

  def call(cluster_id:, namespace: "default", name: "web")
    described_class.call(server_context: { chat_session: chat_session }, cluster_id: cluster_id, namespace: namespace, name: name)
  end

  it "restarts the deployment's rollout" do
    stub_apps_discovery(cluster.api_server_url)
    stub_resource_patch("apis/apps/v1/namespaces/default/deployments/web", { spec: { replicas: 2 } })

    response = call(cluster_id: cluster.id)

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.dig("after", "restarted_at")).to be_present
  end

  it "refuses when the cluster does not exist" do
    response = call(cluster_id: -1)

    expect_tool_error(response, K8sCluster::AgenticAccess::ClusterNotFound)
  end

  it "refuses when the cluster has agentic access disabled" do
    disabled = Factories.kubernetes_cluster(agentic_access_enabled: false, allow_writes: true)

    response = call(cluster_id: disabled.id)

    expect_tool_error(response, K8sCluster::AgenticAccess::AccessDisabled)
  end

  it "refuses when writes are disabled even though agentic access is enabled" do
    read_only = Factories.kubernetes_cluster(agentic_access_enabled: true, allow_writes: false)

    response = call(cluster_id: read_only.id)

    expect_tool_error(response, K8sCluster::AgenticAccess::WriteAccessDisabled)
  end
end
