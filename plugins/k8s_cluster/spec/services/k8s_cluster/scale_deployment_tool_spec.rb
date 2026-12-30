require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::ScaleDeploymentTool do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:chat_session) { cluster_chat }

  let(:cluster) { Factories.kubernetes_cluster(agentic_access_enabled: true, allow_writes: true) }

  def call(cluster_id:, namespace: "default", name: "web", replicas: 5)
    described_class.call(server_context: { chat_session: chat_session }, cluster_id: cluster_id, namespace: namespace, name: name, replicas: replicas)
  end

  it "scales the deployment" do
    stub_apps_discovery(cluster.api_server_url)
    stub_resource_patch("apis/apps/v1/namespaces/default/deployments/web", { spec: { replicas: 2 } })

    response = call(cluster_id: cluster.id, replicas: 5)

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.dig("after", "replicas")).to eq(5)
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

  it "rejects a negative replica count before touching the cluster" do
    # No WebMock stub is registered for this cluster's API server, so if the
    # validation guard inside Deployments#scale didn't short-circuit before
    # the network call, this would fail with a connection error instead.
    response = call(cluster_id: cluster.id, replicas: -1)

    expect_tool_error(response, K8sCluster::ResourceService::InvalidArgument)
  end
end
