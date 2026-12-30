require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::OverviewTool do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:chat_session) { cluster_chat }

  let(:cluster) { Factories.kubernetes_cluster(agentic_access_enabled: true) }

  def call(cluster_id:)
    described_class.call(server_context: { chat_session: chat_session }, cluster_id: cluster_id)
  end

  it "returns the metrics overview" do
    base = "#{cluster.api_server_url}/apis/metrics.k8s.io/v1beta1"
    stub_kube_get("#{base}/pods", { items: [] })
    stub_kube_get("#{base}/nodes", { items: [] })

    response = call(cluster_id: cluster.id)

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload).to include("nodes" => hash_including("available" => true), "pods" => hash_including("available" => true))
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
