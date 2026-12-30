require "rails_helper"
require_relative "../../../../../support/kube_tool_examples"

RSpec.describe "API: /api/v1/app/admin/kubernetes_clusters/:id/<resource>", type: :request do
  include KubeToolExamples

  let!(:admin) { Factories.user(admin: true) }
  let(:member) { Factories.user(admin: false) }
  let(:cluster) { Factories.kubernetes_cluster }

  def parse_body = JSON.parse(response.body)

  def enable_plugin!
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
  end

  def token_kubeconfig(token: "abc123", server: "https://k8s.example.com:6443")
    <<~YAML
      apiVersion: v1
      kind: Config
      current-context: default
      clusters:
      - name: prod
        cluster:
          server: #{server}
      contexts:
      - name: default
        context:
          cluster: prod
          user: deploy
      users:
      - name: deploy
        user:
          token: #{token}
    YAML
  end

  it "is disabled by default (plugin disabled)" do
    sign_in_as(admin)

    get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/namespaces"

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("plugin_disabled")
  end

  it "rejects non-admins" do
    enable_plugin!
    sign_in_as(member)

    get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/namespaces"

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  describe "as an admin with the plugin enabled" do
    before do
      enable_plugin!
      sign_in_as(admin)
    end

    it "404s for an unknown cluster id" do
      get "/api/v1/app/admin/kubernetes_clusters/999999/namespaces"

      expect(response).to have_http_status(:not_found)
    end

    it "lists namespaces" do
      stub_core_discovery(cluster.api_server_url)
      stub_resource_list("api/v1/namespaces", "default")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/namespaces"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("namespaces", 0, "name")).to eq("default")
    end

    it "lists namespaces for a credential-store-backed cluster through the admin tool policy" do
      K8sCluster::ClusterCredential.upsert!(cluster:, kubeconfig: token_kubeconfig(token: "broker-token"), user: admin)
      cluster.save!
      credential = K8sCluster::ClusterCredential.credential_for(cluster)
      stub_core_discovery(cluster.api_server_url)
      stub_resource_list("api/v1/namespaces", "default")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/namespaces"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("namespaces", 0, "name")).to eq("default")
      expect(credential.access_events.find_by!(tool_name: K8sCluster::ClusterCredential::ADMIN_TOOL_NAME)).to have_attributes(
        credential: credential,
        user: admin,
        surface: "admin",
        tool_name: K8sCluster::ClusterCredential::ADMIN_TOOL_NAME,
        result: "allowed"
      )
    end

    it "describes a namespace when name is given" do
      stub_core_discovery(cluster.api_server_url)
      stub_kube_get("#{cluster.api_server_url}/api/v1/namespaces/default", { metadata: { name: "default" } })

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/namespaces", params: { name: "default" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("namespace", "metadata", "name")).to eq("default")
    end

    it "reports a bad gateway when the cluster is unavailable" do
      stub_core_discovery(cluster.api_server_url)
      stub_kube_error("#{cluster.api_server_url}/api/v1/namespaces", 503)

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/namespaces"

      expect(response).to have_http_status(:bad_gateway)
      expect(parse_body.dig("error", "code")).to eq("connection_unavailable")
    end

    it "lists pods scoped to a namespace" do
      stub_core_discovery(cluster.api_server_url)
      stub_resource_list("api/v1/namespaces/default/pods", "web-1")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/pods", params: { namespace: "default" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("pods", 0, "name")).to eq("web-1")
    end

    it "requires a namespace to describe a specific pod" do
      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/pods", params: { name: "web-1" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("namespace_required")
    end

    it "describes a pod when both name and namespace are given" do
      stub_core_discovery(cluster.api_server_url)
      stub_kube_get("#{cluster.api_server_url}/api/v1/namespaces/default/pods/web-1", { metadata: { name: "web-1" } })

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/pods", params: { name: "web-1", namespace: "default" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("pod", "metadata", "name")).to eq("web-1")
    end

    it "strips Kubernetes bookkeeping from described resources" do
      stub_core_discovery(cluster.api_server_url)
      stub_kube_get("#{cluster.api_server_url}/api/v1/namespaces/default/pods/web-1", { "metadata" => {
        "name" => "web-1",
        "managedFields" => [ { "manager" => "kubectl" } ],
        "annotations" => { "kubectl.kubernetes.io/last-applied-configuration" => "secret-ish", "app.example/note" => "keep" }
      } })

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/pods", params: { name: "web-1", namespace: "default" }

      metadata = parse_body.dig("pod", "metadata")
      expect(metadata).not_to have_key("managedFields")
      expect(metadata["annotations"]).to eq("app.example/note" => "keep")
    end

    it "rejects invalid resource identifiers before contacting Kubernetes" do
      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/pods",
        params: { name: "x", namespace: "default/secrets/mysecret?" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("invalid_argument")
    end

    it "returns pod logs" do
      stub_core_discovery(cluster.api_server_url)
      stub_kube_text("#{cluster.api_server_url}/api/v1/namespaces/default/pods/web-1/log?limitBytes=65536&tailLines=200", "log output\n")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/pods/web-1/logs", params: { namespace: "default" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["log"]).to eq("log output\n")
    end

    it "requires a namespace for pod logs" do
      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/pods/web-1/logs"

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("namespace_required")
    end

    it "lists deployments" do
      stub_apps_discovery(cluster.api_server_url)
      stub_resource_list("apis/apps/v1/deployments", "web")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/deployments"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("deployments", 0, "name")).to eq("web")
    end

    it "lists services" do
      stub_core_discovery(cluster.api_server_url)
      stub_resource_list("api/v1/services", "web")
      stub_kube_get("#{cluster.api_server_url}/api/v1/endpoints", { items: [] })

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/services"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("services", 0, "name")).to eq("web")
    end

    it "lists configmaps" do
      stub_core_discovery(cluster.api_server_url)
      stub_resource_list("api/v1/configmaps", "app-settings")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/configmaps"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("config_maps", 0, "name")).to eq("app-settings")
    end

    it "requires a namespace to describe a specific configmap" do
      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/configmaps", params: { name: "app-settings" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("namespace_required")
    end

    it "lists secrets" do
      stub_core_discovery(cluster.api_server_url)
      stub_resource_list("api/v1/secrets", "db-credentials")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/secrets"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("secrets", 0, "name")).to eq("db-credentials")
    end

    it "requires a namespace to describe a specific secret" do
      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/secrets", params: { name: "db-credentials" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("namespace_required")
    end

    it "lists ingresses" do
      stub_networking_discovery(cluster.api_server_url)
      stub_resource_list("apis/networking.k8s.io/v1/ingresses", "web")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/ingresses"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("ingresses", 0, "name")).to eq("web")
    end

    it "requires a namespace to describe a specific ingress" do
      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/ingresses", params: { name: "web" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("namespace_required")
    end

    it "describes an ingress when both name and namespace are given" do
      stub_networking_discovery(cluster.api_server_url)
      stub_kube_get("#{cluster.api_server_url}/apis/networking.k8s.io/v1/namespaces/default/ingresses/web", { metadata: { name: "web" } })

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/ingresses", params: { name: "web", namespace: "default" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("ingress", "metadata", "name")).to eq("web")
    end

    it "lists endpoints" do
      stub_core_discovery(cluster.api_server_url)
      stub_resource_list("api/v1/endpoints", "web")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/endpoints"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("endpoints", 0, "name")).to eq("web")
    end

    it "lists events" do
      stub_core_discovery(cluster.api_server_url)
      stub_resource_list("api/v1/events", "event-1", reason: "Scheduled")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/events"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("events", 0, "reason")).to eq("Scheduled")
    end

    it "lists PVCs" do
      stub_core_discovery(cluster.api_server_url)
      stub_resource_list("api/v1/persistentvolumeclaims", "data")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/pvcs"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("persistent_volume_claims", 0, "name")).to eq("data")
    end

    it "lists nodes" do
      stub_core_discovery(cluster.api_server_url)
      stub_resource_list("api/v1/nodes", "node-1")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/nodes"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("nodes", 0, "name")).to eq("node-1")
    end

    it "lists cronjobs" do
      stub_batch_discovery(cluster.api_server_url)
      stub_resource_list("apis/batch/v1/cronjobs", "nightly")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/cronjobs"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("cron_jobs", 0, "name")).to eq("nightly")
    end

    it "lists statefulsets" do
      stub_apps_discovery(cluster.api_server_url)
      stub_resource_list("apis/apps/v1/statefulsets", "db")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/statefulsets"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("stateful_sets", 0, "name")).to eq("db")
    end

    it "requires a namespace to describe a specific statefulset" do
      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/statefulsets", params: { name: "db" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("namespace_required")
    end


    it "describes a statefulset when both name and namespace are given" do
      stub_apps_discovery(cluster.api_server_url)
      stub_kube_get("#{cluster.api_server_url}/apis/apps/v1/namespaces/default/statefulsets/db", { metadata: { name: "db" } })

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/statefulsets", params: { name: "db", namespace: "default" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("stateful_set", "metadata", "name")).to eq("db")
    end

    it "lists daemonsets" do
      stub_apps_discovery(cluster.api_server_url)
      stub_resource_list("apis/apps/v1/daemonsets", "monitoring")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/daemonsets"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("daemon_sets", 0, "name")).to eq("monitoring")
    end

    it "requires a namespace to describe a specific daemonset" do
      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/daemonsets", params: { name: "monitoring" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("namespace_required")
    end


    it "describes a daemonset when both name and namespace are given" do
      stub_apps_discovery(cluster.api_server_url)
      stub_kube_get("#{cluster.api_server_url}/apis/apps/v1/namespaces/default/daemonsets/monitoring", { metadata: { name: "monitoring" } })

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/daemonsets", params: { name: "monitoring", namespace: "default" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("daemon_set", "metadata", "name")).to eq("monitoring")
    end

    it "lists jobs" do
      stub_batch_discovery(cluster.api_server_url)
      stub_resource_list("apis/batch/v1/jobs", "migrate")

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/jobs"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("jobs", 0, "name")).to eq("migrate")
    end

    it "requires a namespace to describe a specific job" do
      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/jobs", params: { name: "migrate" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("namespace_required")
    end

    it "describes a job when both name and namespace are given" do
      stub_batch_discovery(cluster.api_server_url)
      stub_kube_get("#{cluster.api_server_url}/apis/batch/v1/namespaces/default/jobs/migrate", { metadata: { name: "migrate" } })

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/jobs", params: { name: "migrate", namespace: "default" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("job", "metadata", "name")).to eq("migrate")
    end

    it "returns the cluster overview" do
      base = "#{cluster.api_server_url}/apis/metrics.k8s.io/v1beta1"
      stub_kube_error("#{base}/nodes", 404)
      stub_kube_error("#{base}/pods", 404)

      get "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/overview"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("nodes", "reason")).to eq("metrics_unavailable")
    end
  end
end
