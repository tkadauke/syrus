require "rails_helper"
require_relative "../support/kube_tool_examples"

RSpec.describe "Kubernetes CLI commands", type: :request do
  include KubeToolExamples

  let!(:admin) { Factories.user(admin: true) }
  let(:member) { Factories.user(admin: false) }
  let!(:cluster) { Factories.kubernetes_cluster(label: "Production") }

  before { PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true) }

  def execute(path, flags: {}, args: [])
    post "/api/v1/app/cli_commands/execute", params: { plugin: "k8s_cluster", path: path, args: args, flags: flags }, as: :json
  end

  it "rejects every command for a non-admin through the same policy as the admin controllers" do
    sign_in_as(member)

    manifest = Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "k8s_cluster" }
    expect(manifest.cli_commands).not_to be_empty
    manifest.cli_commands.each do |command|
      logs = command.path == %w[k8s logs]
      execute(command.path, flags: logs ? { namespace: "default" } : {}, args: logs ? [ "web-1" ] : [])
      expect(response).to have_http_status(:forbidden), "#{command.path.join(' ')}: #{response.body}"
    end
  end

  it "returns the established table and text output shapes" do
    sign_in_as(admin)
    base = cluster.api_server_url
    kubeconfig = K8sCluster::ClusterCredential.build_kubeconfig(api_server_url: base, credentials: { "token" => "cli-token" })
    K8sCluster::ClusterCredential.upsert!(cluster:, kubeconfig:, user: admin)
    cluster.save!
    credential = K8sCluster::ClusterCredential.credential_for(cluster)
    stub_core_discovery(base)
    stub_apps_discovery(base)
    stub_resource_list("api/v1/namespaces", "default", status: { phase: "Active" })
    stub_resource_list("api/v1/pods", "web-1", status: { phase: "Running" })
    stub_resource_list("apis/apps/v1/deployments", "web", spec: { replicas: 1 })
    stub_resource_list("api/v1/services", "web", spec: { type: "ClusterIP" })
    stub_resource_list("api/v1/endpoints", "web")
    stub_resource_list("api/v1/nodes", "node-1")
    stub_resource_list("api/v1/persistentvolumeclaims", "data", status: { phase: "Bound" })
    stub_resource_list("api/v1/events", "event-1", reason: "Started", involvedObject: { kind: "Pod", name: "web-1" })
    stub_kube_text("#{base}/api/v1/namespaces/default/pods/web-1/log?limitBytes=65536&tailLines=200", "hello\n")
    stub_kube_error("#{base}/apis/metrics.k8s.io/v1beta1/nodes", 404)
    stub_kube_error("#{base}/apis/metrics.k8s.io/v1beta1/pods", 404)

    expectations = {
      "clusters" => [ "ID", "LABEL", "API SERVER", "AGENTIC", "WRITES" ],
      "namespaces" => [ "NAME", "STATUS" ], "pods" => [ "NAME", "NAMESPACE", "STATUS", "READY", "RESTARTS", "NODE" ],
      "deployments" => [ "NAME", "NAMESPACE", "REPLICAS", "READY", "AVAILABLE", "UPDATED" ],
      "services" => [ "NAME", "NAMESPACE", "TYPE", "CLUSTER-IP", "PORTS" ], "nodes" => [ "NAME", "READY", "ROLES", "VERSION", "INTERNAL-IP" ],
      "pvcs" => [ "NAME", "NAMESPACE", "STATUS", "CAPACITY", "STORAGE CLASS" ], "events" => [ "NAMESPACE", "TYPE", "REASON", "OBJECT", "MESSAGE" ]
    }
    expectations.each do |command, columns|
      execute([ "k8s", command ])
      expect(response).to have_http_status(:ok), "#{command}: #{response.body}"
      expect(response.parsed_body.dig("result", "columns")).to eq(columns), command
      expect(response.parsed_body.dig("result", "rows")).not_to be_empty, command
    end

    execute(%w[k8s logs], flags: { namespace: "default", tail: 200 }, args: [ "web-1" ])
    expect(response.parsed_body.dig("result", "kind")).to eq("raw_text")
    expect(response.parsed_body.dig("result", "text")).to eq("hello\n")
    execute(%w[k8s overview])
    expect(response.parsed_body.dig("result", "text")).to match(/\ANodes: unavailable \(.*404.*\)\nPods: unavailable \(.*404.*\)\z/)
    leases = credential.access_events.where(action: "lease")
    expect(leases).not_to be_empty
    expect(leases).to all(have_attributes(user: admin, surface: "admin", tool_name: K8sCluster::ClusterCredential::ADMIN_TOOL_NAME, result: "allowed"))
  end
end
