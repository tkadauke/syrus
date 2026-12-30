require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::NodesTool do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:chat_session) { cluster_chat }

  let(:cluster) { Factories.kubernetes_cluster(agentic_access_enabled: true) }

  def call(cluster_id:, name: nil)
    described_class.call(server_context: { chat_session: chat_session }, cluster_id: cluster_id, name: name)
  end

  it "lists nodes when no name is given" do
    stub_core_discovery(cluster.api_server_url)
    stub_resource_list("api/v1/nodes", "node-1")

    response = call(cluster_id: cluster.id)

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.fetch("nodes")).to include(hash_including("name" => "node-1"))
  end

  it "describes a single node when name is given" do
    stub_core_discovery(cluster.api_server_url)
    stub_kube_get("#{cluster.api_server_url}/api/v1/nodes/node-1", { metadata: { name: "node-1" } })

    response = call(cluster_id: cluster.id, name: "node-1")

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.dig("node", "metadata", "name")).to eq("node-1")
  end

  it "refuses when the cluster has agentic access disabled" do
    disabled = Factories.kubernetes_cluster(agentic_access_enabled: false)

    response = call(cluster_id: disabled.id)

    expect_tool_error(response, K8sCluster::AgenticAccess::AccessDisabled)
  end
end
