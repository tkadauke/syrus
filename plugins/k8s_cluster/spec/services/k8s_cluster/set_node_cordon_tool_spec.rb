require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::SetNodeCordonTool do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:chat_session) { cluster_chat }

  let(:cluster) { Factories.kubernetes_cluster(agentic_access_enabled: true, allow_writes: true) }

  def call(cluster_id:, name: "node-1", cordoned: true)
    described_class.call(server_context: { chat_session: chat_session }, cluster_id: cluster_id, name: name, cordoned: cordoned)
  end

  it "cordons the node" do
    stub_core_discovery(cluster.api_server_url)
    stub_resource_patch("api/v1/nodes/node-1", { spec: { unschedulable: false } })

    response = call(cluster_id: cluster.id, cordoned: true)

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.dig("after", "unschedulable")).to be(true)
  end

  it "uncordons the node" do
    stub_core_discovery(cluster.api_server_url)
    stub_resource_patch("api/v1/nodes/node-1", { spec: { unschedulable: true } })

    response = call(cluster_id: cluster.id, cordoned: false)

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.dig("after", "unschedulable")).to be(false)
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
