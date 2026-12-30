require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::DeletePodTool do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:chat_session) { cluster_chat }

  let(:cluster) { Factories.kubernetes_cluster(agentic_access_enabled: true, allow_writes: true) }

  def call(cluster_id:, namespace: "default", name: "web-1")
    described_class.call(server_context: { chat_session: chat_session }, cluster_id: cluster_id, namespace: namespace, name: name)
  end

  it "deletes the pod" do
    stub_core_discovery(cluster.api_server_url)
    url = "#{cluster.api_server_url}/api/v1/namespaces/default/pods/web-1"
    stub_kube_get(url, { status: { phase: "Running" } })
    deletion = stub_request(:delete, url).to_return(body: "{}")

    response = call(cluster_id: cluster.id)

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(deletion).to have_been_requested
    expect(payload.dig("after", "deleted")).to be(true)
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
