require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::AgenticAudit do
  include KubeToolExamples

  describe ".log!" do
    it "logs a structured success entry without the raw result payload" do
      audits = capture_cluster_audits

      described_class.log!(cluster_id: 7, tool_name: "k8s_cluster_pods", params: { cluster_id: 7 }, result: { available: true, pods: [ { name: "web-1" } ] })

      expect(audits).to include(hash_including(
        event: "k8s_cluster_agentic_call", cluster_id: 7, tool: "k8s_cluster_pods", outcome: "success"
      ))
      expect(audits.to_json).not_to include("web-1")
    end

    it "logs the curated before/after summary for a write tool result without the full payload" do
      audits = capture_cluster_audits

      result = {
        available: true,
        deployment: "web",
        namespace: "default",
        before: { replicas: 2 },
        after: { replicas: 4 }
      }
      described_class.log!(cluster_id: 7, tool_name: "k8s_cluster_scale_deployment", params: { cluster_id: 7 }, result: result)

      expect(audits).to include(hash_including(before: { replicas: 2 }, after: { replicas: 4 }))
      expect(audits.to_json).not_to include("web")
    end

    it "logs a structured error entry" do
      audits = capture_cluster_audits

      described_class.log!(cluster_id: 7, tool_name: "k8s_cluster_pods", params: { cluster_id: 7 }, error: K8sCluster::AgenticAccess::AccessDisabled.new("nope"))

      expect(audits).to include(hash_including(outcome: "error", error: "K8sCluster::AgenticAccess::AccessDisabled: nope"))
    end

    it "includes the coworker identity and owner on coworker calls" do
      owner = Factories.user
      coworker = cluster_coworker(owner, "gilfoyle-audit")
      context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user: owner, agent_actor: coworker)
      audits = capture_cluster_audits

      described_class.log!(cluster_id: 7, tool_name: "k8s_cluster_pods", params: {}, context: context, result: {})

      expect(audits).to include(hash_including(
        agent_actor_type: coworker.class.name, agent_actor_id: coworker.id, owner_user_id: owner.id
      ))
    end

    it "never raises out of a logging failure" do
      allow(Rails.logger).to receive(:info).and_raise(StandardError, "boom")
      allow(Rails.logger).to receive(:error)

      expect { described_class.log!(cluster_id: 7, tool_name: "t", params: {}, result: {}) }.not_to raise_error
    end
  end
end
