require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::PodLogsTool do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:chat_session) { cluster_chat }

  let(:cluster) { Factories.kubernetes_cluster(agentic_access_enabled: true) }

  let(:log_url) { "#{cluster.api_server_url}/api/v1/namespaces/default/pods/web-1/log" }

  def call(cluster_id:, name: "web-1", namespace: "default", container: nil, tail_lines: nil, previous: false, timestamps: false)
    described_class.call(
      server_context: { chat_session: chat_session },
      cluster_id: cluster_id,
      name: name,
      namespace: namespace,
      container: container,
      tail_lines: tail_lines,
      previous: previous,
      timestamps: timestamps
    )
  end

  it "fetches the pod's log tail with the default tail_lines" do
    stub_core_discovery(cluster.api_server_url)
    stub_kube_text("#{log_url}?limitBytes=65536&tailLines=200", "line one\n")

    response = call(cluster_id: cluster.id)

    expect(response.error?).to be(false)
    expect(JSON.parse(response.content.first[:text]).fetch("log")).to eq("line one\n")
  end

  it "passes through container, tail_lines, previous, and timestamps" do
    stub_core_discovery(cluster.api_server_url)
    stub_kube_text("#{log_url}?container=sidecar&limitBytes=65536&tailLines=50&previous=true&timestamps=true", "sidecar logs\n")

    response = call(cluster_id: cluster.id, container: "sidecar", tail_lines: 50, previous: true, timestamps: true)

    expect(JSON.parse(response.content.first[:text]).fetch("log")).to eq("sidecar logs\n")
  end

  it "redacts coworker pod logs and audits the coworker identity" do
    owner = Factories.user(admin: true)
    kubeconfig = K8sCluster::ClusterCredential.build_kubeconfig(
      api_server_url: cluster.api_server_url,
      credentials: { "token" => "broker-only-token" }
    )
    K8sCluster::ClusterCredential.upsert!(cluster: cluster, kubeconfig: kubeconfig, user: owner)
    cluster.save!
    coworker = cluster_coworker(owner, "gilfoyle-logs")
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    coworker.permission_rules.update!(capability: "k8s.read", approval_policy: "confirm", scope: cluster.id, actor: coworker.owner_user)
    coworker_chat = Coworkers::CreateSideChat.call(coworker:, user: owner, repository: nil)
    stub_core_discovery(cluster.api_server_url)
    stub_kube_text("#{log_url}?limitBytes=65536&tailLines=200", "API_TOKEN=very-secret-token-value")

    response = described_class.call(server_context: { chat_session: coworker_chat, agent_actor: coworker }, cluster_id: cluster.id,
      name: "web-1", namespace: "default")

    expect(response.content.first[:text]).to include(Syrus::Host::ToolPayloadRedactor::REDACTED)
    expect(response.content.first[:text]).not_to include("very-secret-token-value")
    expect(audits).to include(hash_including(agent_actor_id: coworker.id, agent_actor_type: coworker.class.name, outcome: "success"))
  end

  it "audits the coworker identity when a cluster is outside the grant scope" do
    owner = Factories.user(admin: true)
    granted_cluster = Factories.kubernetes_cluster(agentic_access_enabled: true)
    coworker = cluster_coworker(owner, "gilfoyle-log-errors")
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    coworker.permission_rules.update!(capability: "k8s.read", approval_policy: "confirm", scope: granted_cluster.id, actor: coworker.owner_user)
    coworker_chat = Coworkers::CreateSideChat.call(coworker:, user: owner, repository: nil)

    response = described_class.call(server_context: { chat_session: coworker_chat, agent_actor: coworker }, cluster_id: cluster.id,
      name: "web-1", namespace: "default")

    expect_tool_error(response, K8sCluster::AgenticAccess::ClusterNotFound)
    expect(audits).to include(hash_including(
      cluster_id: cluster.id,
      agent_actor_id: coworker.id, agent_actor_type: coworker.class.name,
      error: a_string_starting_with("K8sCluster::AgenticAccess::ClusterNotFound:")
    ))
  end

  it "publishes the maximum supported log tail" do
    tail_lines = described_class.input_schema_value.to_h.dig(:properties, :tail_lines)

    expect(tail_lines[:maximum]).to eq(K8sCluster::Pods::MAX_LOG_TAIL_LINES)
  end

  it "returns an error response when the pod cannot be reached" do
    stub_core_discovery(cluster.api_server_url)
    stub_request(:get, "#{log_url}?limitBytes=65536&tailLines=200").to_return(status: 502)

    response = call(cluster_id: cluster.id)

    expect_tool_error(response, K8sCluster::ResourceService::Unavailable)
  end

  it "refuses when the cluster has agentic access disabled" do
    disabled = Factories.kubernetes_cluster(agentic_access_enabled: false)

    response = call(cluster_id: disabled.id)

    expect_tool_error(response, K8sCluster::AgenticAccess::AccessDisabled)
  end
end
