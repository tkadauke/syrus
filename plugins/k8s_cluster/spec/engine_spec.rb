require "rails_helper"

RSpec.describe K8sCluster::Engine do
  it "is registered disabled by default for the standard bundled-plugin test setup" do
    manifest = Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "k8s_cluster" }

    expect(manifest).to be_present
    expect(manifest.default_enabled?).to be(false)
    expect(manifest.enabled?).to be(false)
    expect(manifest.depends_on).to include("credential_store")
    expect(manifest.credential_types.map { |entry| entry.fetch("name") }).to include("k8s_cluster.kubeconfig")
    expect(manifest.metadata[:frontend]).to include(
      routes: include("k8s_cluster/KubernetesClusters" => "app/frontend/routes/KubernetesClusters.tsx"),
      i18n: include("app/frontend/i18n/locales/*/k8s_cluster.json")
    )
  end

  it "registers the sidebar page provider even before the plugin is enabled" do
    expect(surface_implementations(:sidebar_pages)).not_to include(K8sCluster::SidebarPages)

    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)

    expect(surface_implementations(:sidebar_pages)).to include(K8sCluster::SidebarPages)
  end

  it "registers the agentic-access workflow and chat MCP tool set providers once the plugin is enabled" do
    expect(workflow_tool_sets).not_to include(K8sCluster::WorkflowToolSet)
    expect(chat_tool_sets).not_to include(K8sCluster::ChatToolSet)

    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)

    expect(workflow_tool_sets).to include(K8sCluster::WorkflowToolSet)
    expect(chat_tool_sets).to include(K8sCluster::ChatToolSet)
    expect(permission_providers).to include(K8sCluster::PermissionProvider)
  end

  describe ".enabled?" do
    it "is false when the plugin record is not enabled" do
      expect(K8sCluster.enabled?).to be(false)
    end

    it "is true once the plugin record is enabled" do
      PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)

      expect(K8sCluster.enabled?).to be(true)
    end
  end
end
