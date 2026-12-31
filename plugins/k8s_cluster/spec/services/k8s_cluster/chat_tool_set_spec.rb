require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::ChatToolSet do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:chat_session) { cluster_chat }

  it "is unavailable when the plugin is disabled" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: false)
    Factories.kubernetes_cluster(agentic_access_enabled: true)

    expect(described_class.available_for?(chat_session, tier: :essential)).to be(false)
  end

  it "is available when clusters exist so agents can inspect safe access metadata" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    Factories.kubernetes_cluster(agentic_access_enabled: false)

    expect(described_class.available_for?(chat_session, tier: :essential)).to be(true)
  end

  it "is available without a saved cluster when credential-backed kubectl can run" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    PluginRecord.find_by!(name: "credential_store").update!(enabled: true)

    expect(described_class.available_for?(chat_session, tier: :essential)).to be(true)
    expect(described_class.tool_definitions(tier: :essential).map { |tool| tool.fetch(:name) }).to include("k8s_cluster_kubectl")
  end

  it "is unavailable when no cluster has been configured and credential_store is disabled" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    PluginRecord.find_by!(name: "credential_store").update!(enabled: false)

    expect(described_class.available_for?(chat_session, tier: :essential)).to be(false)
  end

  it "is available once at least one cluster exists" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    Factories.kubernetes_cluster(agentic_access_enabled: true)

    expect(described_class.available_for?(chat_session, tier: :essential)).to be(true)
    expect(described_class.available_for?(chat_session, tier: :deferred)).to be(true)
  end

  it "is unavailable for tiers outside essential/deferred" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    Factories.kubernetes_cluster(agentic_access_enabled: true)

    expect(described_class.available_for?(chat_session, tier: :evaluator)).to be(false)
  end

  it "exposes the cluster browse tools" do
    tools = described_class.tool_definitions(tier: :essential)

    expect(tools.pluck(:name)).to match_array(described_class::TOOL_CLASSES.map(&:tool_name))
    expect(tools.pluck(:name)).to include(
      "k8s_cluster_list_clusters",
      "k8s_cluster_namespaces",
      "k8s_cluster_nodes",
      "k8s_cluster_pods",
      "k8s_cluster_pod_logs",
      "k8s_cluster_deployments",
      "k8s_cluster_statefulsets",
      "k8s_cluster_daemonsets",
      "k8s_cluster_jobs",
      "k8s_cluster_services",
      "k8s_cluster_ingresses",
      "k8s_cluster_configmaps",
      "k8s_cluster_secrets",
      "k8s_cluster_events",
      "k8s_cluster_pvcs",
      "k8s_cluster_cronjobs",
      "k8s_cluster_overview",
      "k8s_cluster_restart_rollout",
      "k8s_cluster_scale_deployment",
      "k8s_cluster_delete_pod",
      "k8s_cluster_set_node_cordon",
      "k8s_cluster_kubectl"
    )
    expect(tools.find { |tool| tool.fetch(:name) == "k8s_cluster_pods" }.fetch(:description)).to include("k8s_cluster_list_clusters")
    expect(tools.find { |tool| tool.fetch(:name) == "k8s_cluster_pod_logs" }.dig(:input_schema, :required)).to match_array(%w[cluster_id name namespace])
    expect(tools).to all(include(:capability_descriptor))
    expect(tools.find { |tool| tool.fetch(:name) == "k8s_cluster_secrets" }.fetch(:capability_descriptor).capability)
      .to eq("k8s.secret_access@v1")
  end

  it "advertises only the read-only cluster tools through k8s.read" do
    coworker_tools = described_class.tool_definitions(tier: :essential).select { |tool| tool[:coworker_safe] }

    expected_reads = described_class.tool_definitions(tier: :essential).select do |tool|
      tool.fetch(:capability_descriptor).capability == "k8s.observe@v1"
    end
    expect(coworker_tools.pluck(:name)).to match_array(expected_reads.pluck(:name))
    expect(coworker_tools).to all(include(capability: "k8s.read", capability_descriptor: have_attributes(capability: "k8s.observe@v1")))
    expect(described_class.coworker_grants.find { |grant| grant[:tools].include?("k8s_cluster_pods") }).to include(default_policy: "confirm", maximum_policy: "auto")
  end

  it "shares privileged Kubernetes tools with coworkers and leaves authorization to canonical checks" do
    privileged = %w[
      k8s_cluster_secrets k8s_cluster_kubectl k8s_cluster_delete_pod
      k8s_cluster_restart_rollout k8s_cluster_scale_deployment k8s_cluster_set_node_cordon
    ]

    definitions = described_class.tool_definitions(tier: :essential).index_by { |tool| tool.fetch(:name) }
    registered_grant_tools = chat_tool_sets.flat_map do |provider|
      provider.respond_to?(:coworker_grants) ? provider.coworker_grants.flat_map { |grant| grant.fetch(:tools) } : []
    end
    privileged.each do |tool_name|
      expect(definitions.fetch(tool_name)).not_to include(:coworker_excluded, :parity_exception)
      expect(Mcp::ChatToolParity.plugin_definition_in_context?(definitions.fetch(tool_name), :coworker, provider: described_class)).to be(true)
      expect(definitions.fetch(tool_name)).to include(:capability_descriptor)
      expect(registered_grant_tools).not_to include(tool_name)
    end
  end

  it "advertises every Kubernetes tool to a coworker without treating legacy grants as authority" do
    owner = Factories.user(admin: true)
    cluster = Factories.kubernetes_cluster(agentic_access_enabled: true)
    coworker = cluster_coworker(owner, "gilfoyle-k8s")
    chat = Coworkers::CreateSideChat.call(coworker:, user: owner, repository: nil)
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!

    requestable = Mcp::Sidecar.mcp_tools_for(described_class, tier: :essential, chat_session: chat, policy: :coworker)
    expect(requestable.map { |tool| McpToolRegistry.tool_name_for(tool) })
      .to match_array(described_class::TOOL_CLASSES.map(&:tool_name))

    grant = coworker.grants.create!(capability: "k8s.read", approval_policy: "confirm", scope: cluster.id)
    tools = Mcp::Sidecar.mcp_tools_for(described_class, tier: :essential, chat_session: chat, policy: :coworker)
    names = tools.map { |tool| McpToolRegistry.tool_name_for(tool) }
    expect(names).to match_array(described_class::TOOL_CLASSES.map(&:tool_name))

    namespaces = tools.find { |tool| McpToolRegistry.tool_name_for(tool) == "k8s_cluster_namespaces" }
    expect(JSON.parse(namespaces.call(cluster_id: cluster.id, server_context: { chat_session: chat, agent_actor: coworker }).content.first[:text]))
      .to include("error" => "not_authorized")
    expect(chat.pending_actions).to be_empty

    grant.update!(approval_policy: "auto")
    expect(JSON.parse(namespaces.call(cluster_id: cluster.id, server_context: { chat_session: chat, agent_actor: coworker }).content.first[:text]))
      .to include("error" => "not_authorized")
  end

  it "dispatches to the matching tool class, passing string-keyed params through" do
    disabled = Factories.kubernetes_cluster(agentic_access_enabled: false)

    response = described_class.new.handle("k8s_cluster_namespaces", { "cluster_id" => disabled.id }, { chat_session: chat_session })

    expect_tool_error(response, K8sCluster::AgenticAccess::AccessDisabled)
  end

  it "reports unknown tool names without dispatching" do
    response = described_class.new.handle("nonexistent_tool", {}, {})

    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("nonexistent_tool")
    expect(audits).to be_empty
  end
end
