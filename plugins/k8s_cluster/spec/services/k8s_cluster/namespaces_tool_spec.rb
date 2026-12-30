require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::NamespacesTool do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:chat_session) { cluster_chat }

  let(:cluster) { Factories.kubernetes_cluster(agentic_access_enabled: true) }

  def call(cluster_id:, name: nil)
    described_class.call(server_context: { chat_session: chat_session }, cluster_id: cluster_id, name: name)
  end

  it "lists namespaces when no name is given" do
    stub_core_discovery(cluster.api_server_url)
    stub_resource_list("api/v1/namespaces", "default")

    response = call(cluster_id: cluster.id)

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.fetch("namespaces")).to include(hash_including("name" => "default"))
    expect(payload["available"]).to be(true)
  end

  it "describes a single namespace when name is given" do
    stub_core_discovery(cluster.api_server_url)
    stub_kube_get("#{cluster.api_server_url}/api/v1/namespaces/default", { metadata: { name: "default" } })

    response = call(cluster_id: cluster.id, name: "default")

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.dig("namespace", "metadata", "name")).to eq("default")
  end

  it "returns an error response when the cluster cannot be reached" do
    stub_core_discovery(cluster.api_server_url)
    stub_kube_error("#{cluster.api_server_url}/api/v1/namespaces", 503)

    response = call(cluster_id: cluster.id)

    expect_tool_error(response, K8sCluster::ResourceService::Unavailable)
  end

  it "refuses when the cluster has agentic access disabled" do
    disabled = Factories.kubernetes_cluster(agentic_access_enabled: false)

    response = call(cluster_id: disabled.id)

    expect_tool_error(response, K8sCluster::AgenticAccess::AccessDisabled)
  end

  it "refuses for an unknown cluster id" do
    response = call(cluster_id: -1)

    expect_tool_error(response, K8sCluster::AgenticAccess::ClusterNotFound)
  end
end
