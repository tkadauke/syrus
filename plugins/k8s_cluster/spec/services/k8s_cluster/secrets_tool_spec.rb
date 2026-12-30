require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::SecretsTool do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:chat_session) { cluster_chat }

  let(:cluster) { Factories.kubernetes_cluster(agentic_access_enabled: true) }

  def call(cluster_id:, namespace: nil, name: nil)
    described_class.call(server_context: { chat_session: chat_session }, cluster_id: cluster_id, namespace: namespace, name: name)
  end

  it "lists secrets without ever exposing data values" do
    stub_core_discovery(cluster.api_server_url)
    stub_resource_list("api/v1/namespaces/default/secrets", "db-credentials", data: { password: "c3VwZXItc2VjcmV0" })

    response = call(cluster_id: cluster.id, namespace: "default")

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.fetch("secrets")).to include(hash_including("name" => "db-credentials"))
    expect(response.content.first[:text]).not_to include("c3VwZXItc2VjcmV0")
  end

  it "describes a single secret when name and namespace are given" do
    stub_core_discovery(cluster.api_server_url)
    stub_kube_get("#{cluster.api_server_url}/api/v1/namespaces/default/secrets/db-credentials", { metadata: { name: "db-credentials" }, data: { password: "c3VwZXItc2VjcmV0" } })

    response = call(cluster_id: cluster.id, namespace: "default", name: "db-credentials")

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.fetch("secret")).to include("name" => "db-credentials", "key_names" => [ "password" ])
    expect(response.content.first[:text]).not_to include("c3VwZXItc2VjcmV0")
  end

  it "refuses to describe without a namespace" do
    response = call(cluster_id: cluster.id, name: "db-credentials")

    expect_tool_error(response, K8sCluster::AgenticToolResponse::MissingNamespace)
  end

  it "refuses when the cluster has agentic access disabled" do
    disabled = Factories.kubernetes_cluster(agentic_access_enabled: false)

    response = call(cluster_id: disabled.id)

    expect_tool_error(response, K8sCluster::AgenticAccess::AccessDisabled)
  end
end
