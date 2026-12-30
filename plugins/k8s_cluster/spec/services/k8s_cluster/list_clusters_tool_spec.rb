require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::ListClustersTool do
  include KubeToolExamples

  let(:chat_session) { cluster_chat }

  it "returns only safe cluster metadata, including agentic and write flags" do
    enabled = Factories.kubernetes_cluster(
      label: "Production",
      api_server_url: "https://prod-k8s.internal:6443",
      token: "prod-secret",
      agentic_access_enabled: true,
      allow_writes: false
    )
    disabled = Factories.kubernetes_cluster(
      label: "Staging",
      api_server_url: "https://staging-k8s.internal:6443",
      token: "staging-secret",
      agentic_access_enabled: false,
      allow_writes: true
    )

    response = described_class.call(server_context: { chat_session: chat_session })

    expect(response.error?).to be(false)
    payload = JSON.parse(response.content.first[:text])
    expect(payload.fetch("clusters")).to contain_exactly(
      {
        "id" => enabled.id,
        "label" => "Production",
        "agentic_access_enabled" => true,
        "allow_writes" => false,
        "created_at" => enabled.created_at.iso8601,
        "updated_at" => enabled.updated_at.iso8601
      }
    )

    serialized = response.content.first[:text]
    expect(serialized).not_to include("prod-secret")
    expect(serialized).not_to include("staging-secret")
    expect(serialized).not_to include("prod-k8s.internal")
  end

  it "audits the coworker identity and grant scope when listing fails" do
    owner = Factories.user(admin: true)
    cluster = Factories.kubernetes_cluster(agentic_access_enabled: true)
    coworker = cluster_coworker(owner, "gilfoyle-list-errors")
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    coworker.permission_rules.update!(capability: "k8s.read", approval_policy: "confirm", scope: cluster.id, actor: coworker.owner_user)
    coworker_chat = Coworkers::CreateSideChat.call(coworker:, user: owner, repository: nil)
    fail_cluster_read = lambda do |event|
      raise ActiveRecord::StatementInvalid if event.payload[:sql].match?(/FROM ["`]?kubernetes_clusters["`]?/i)
    end
    audits = capture_cluster_audits

    response = ActiveSupport::Notifications.subscribed(fail_cluster_read, "sql.active_record") do
      described_class.call(server_context: { chat_session: coworker_chat, agent_actor: coworker })
    end

    expect(response.error?).to be(true)
    expect(audits).to include(hash_including(
      cluster_id: cluster.id,
      agent_actor_id: coworker.id, agent_actor_type: coworker.class.name,
      error: a_string_starting_with("ActiveRecord::StatementInvalid:")
    ))
  end
end
