require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::PodsTool do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:chat_session) { cluster_chat }

  let(:cluster) { Factories.kubernetes_cluster(agentic_access_enabled: true) }

  def call(cluster_id:, namespace: nil, name: nil)
    described_class.call(server_context: { chat_session: chat_session }, cluster_id: cluster_id, namespace: namespace, name: name)
  end

  it "lists pods across all namespaces when neither name nor namespace is given" do
    stub_core_discovery(cluster.api_server_url)
    stub_resource_list("api/v1/pods", "web-1")

    response = call(cluster_id: cluster.id)

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.fetch("pods")).to include(hash_including("name" => "web-1"))
  end

  it "scopes the list to one namespace" do
    stub_core_discovery(cluster.api_server_url)
    stub_resource_list("api/v1/namespaces/default/pods", "web-1")

    response = call(cluster_id: cluster.id, namespace: "default")

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.fetch("pods")).to include(hash_including("name" => "web-1"))
  end

  it "describes a single pod when name and namespace are given" do
    stub_core_discovery(cluster.api_server_url)
    stub_kube_get("#{cluster.api_server_url}/api/v1/namespaces/default/pods/web-1", { metadata: { name: "web-1" } })

    response = call(cluster_id: cluster.id, namespace: "default", name: "web-1")

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.dig("pod", "metadata", "name")).to eq("web-1")
  end

  it "refuses to describe a pod without a namespace" do
    response = call(cluster_id: cluster.id, name: "web-1")

    expect_tool_error(response, K8sCluster::AgenticToolResponse::MissingNamespace)
  end

  it "refuses when the cluster has agentic access disabled" do
    disabled = Factories.kubernetes_cluster(agentic_access_enabled: false)

    response = call(cluster_id: disabled.id)

    expect_tool_error(response, K8sCluster::AgenticAccess::AccessDisabled)
  end
end
