require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::WorkflowToolSet do
  include KubeToolExamples

  let!(:audits) { capture_cluster_audits }
  let(:repository) { Factories.repository(user: chat_session.user) }
  let(:context) { McpToolContext.new(surface: :run, user: chat_session.user, role: AgentRole::WORKFLOW_IMPLEMENT, repository: repository) }
  let(:chat_session) { cluster_chat }

  it "is unavailable when the plugin is disabled" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: false)
    Factories.kubernetes_cluster(agentic_access_enabled: true)

    expect(described_class.available_for?(repository)).to be(false)
    expect(described_class.available_for_context?(context)).to be(false)
  end

  it "is available when clusters exist so agents can inspect safe access metadata" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    Factories.kubernetes_cluster(agentic_access_enabled: false)

    expect(described_class.available_for_context?(context)).to be(true)
  end

  it "is available without a saved cluster when credential-backed kubectl can run" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    PluginRecord.find_by!(name: "credential_store").update!(enabled: true)

    expect(described_class.available_for_context?(context)).to be(true)
    expect(described_class.tool_definitions(context: context).pluck(:name)).to include("k8s_cluster_kubectl")
  end

  it "is unavailable when no cluster has been configured and credential_store is disabled" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    PluginRecord.find_by!(name: "credential_store").update!(enabled: false)

    expect(described_class.available_for_context?(context)).to be(false)
  end

  it "is available to implement agents once at least one cluster exists" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    Factories.kubernetes_cluster(agentic_access_enabled: true)

    expect(described_class.available_for_context?(context)).to be(true)
    names = described_class.tool_definitions(context: context).pluck(:name)
    expect(names).to match_array(K8sCluster::ChatToolSet.tool_definitions(tier: :essential).pluck(:name))
  end

  it "does not expose tools to non-implement workflow roles" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    Factories.kubernetes_cluster(agentic_access_enabled: true)
    review_context = McpToolContext.new(surface: :run, user: chat_session.user, role: AgentRole::WORKFLOW_ADVERSARIAL_REVIEWER, repository: repository)

    expect(described_class.available_for_context?(review_context)).to be(false)
    expect(described_class.tool_definitions(context: review_context)).to eq([])
  end

  it "rejects access to a disabled cluster through the workflow tool" do
    disabled = Factories.kubernetes_cluster(agentic_access_enabled: false)

    response = described_class.new.handle("k8s_cluster_namespaces", { "cluster_id" => disabled.id }, { chat_session: chat_session })

    expect_tool_error(response, K8sCluster::AgenticAccess::AccessDisabled)
  end
end
