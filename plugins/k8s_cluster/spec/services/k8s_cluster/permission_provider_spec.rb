require "rails_helper"
require_relative "../../support/kube_tool_examples"

RSpec.describe K8sCluster::PermissionProvider do
  include KubeToolExamples

  it "separates observation, secrets, workloads, node administration, and raw authority" do
    capabilities = described_class.permission_capability_descriptors.group_by(&:capability)

    operations = described_class.permission_capability_descriptors.map(&:operation)
    expect(operations).to eq(operations.uniq)
    expect(capabilities.keys).to include(
      "k8s.observe@v1", "k8s.secret_access@v1", "k8s.workload_operations@v1",
      "k8s.node_administration@v1", "k8s.raw@v1"
    )
    expect(capabilities.fetch("k8s.workload_operations@v1")).to all(have_attributes(effects: include(:external_write)))
    expect(capabilities.fetch("k8s.observe@v1").map(&:operation)).to include("k8s.pod/read@v1")
    expect(capabilities.fetch("k8s.workload_operations@v1").map(&:operation)).to include(
      "k8s.deployment/restart@v1", "k8s.deployment/scale@v1", "k8s.pod/delete@v1"
    )
  end

  it "uses job and session ceilings only for observation and secret metadata" do
    observe = described_class.capability_descriptor("k8s.pod/read@v1")
    secrets = described_class.capability_descriptor("k8s.secret/read@v1")
    workload = described_class.capability_descriptor("k8s.deployment/restart@v1")
    node = described_class.capability_descriptor("k8s.node/cordon@v1")
    raw = described_class.capability_descriptor("k8s.raw/execute@v1")

    # Reads may be granted standing authority: their only non-read effect is
    # the credential the read travels on.
    expect(observe).to have_attributes(maximum_autonomy: :permanent, authority_durations: %i[invocation chat_session job permanent])
    # Secret material is the deliberate exception. It reads too, but what it
    # returns is the credential itself, so it stays short-lived.
    # Every operation may be allowed forever; only raw kubectl is held to a
    # named resource for anything beyond a single call.
    expect([ secrets, workload, node ]).to all(have_attributes(maximum_autonomy: :permanent))
    expect(raw.breadth_ceilings).to eq(family: :invocation, tool: :invocation, resource: :permanent)
    expect(described_class.permission_capability_descriptors).to all(satisfy { |descriptor| descriptor.defaults.values.uniq == [ :ask ] })
  end

  it "compares cluster, namespace, kind, and object scopes hierarchically" do
    schema = described_class.permission_resource_scopes.fetch(:pod)
    context = {}
    global = schema.normalize({}, context:).value
    cluster = schema.normalize({ cluster_id: 7 }, context:).value
    namespace = schema.normalize({ cluster_id: 7, namespace: "web" }, context:).value
    object = schema.normalize({ cluster_id: 7, namespace: "web", name: "web-123" }, context:).value

    expect(schema.compare(global, cluster, context:).value).to eq(:broader)
    expect(schema.compare(cluster, namespace, context:).value).to eq(:broader)
    expect(schema.compare(object, namespace, context:).value).to eq(:narrower)
    expect(schema.compare(object, { cluster_id: 8 }, context:).value).to eq(:disjoint)
    expect(object).to include("kind" => "pod", "name" => "web-123")
  end

  it "rejects scopes that omit required hierarchy parents" do
    pod = described_class.permission_resource_scopes.fetch(:pod)
    node = described_class.permission_resource_scopes.fetch(:node)

    expect(pod.normalize({ cluster_id: 7, name: "web" }, context: {})).to have_attributes(
      status: :invalid, errors: be_present
    )
    expect(node.normalize({ cluster_id: 7, namespace: "web" }, context: {})).to have_attributes(
      status: :invalid, errors: be_present
    )
    expect(node.normalize({ cluster_id: 7, name: "worker-1" }, context: {})).to have_attributes(status: :ok)
  end

  it "scopes raw kubectl authority by credential or cluster and redacts sensitive invocation data" do
    descriptor = described_class.capability_descriptor("k8s.raw/execute@v1")
    schema = descriptor.resource_scope

    expect(schema.normalize({ credential: "production", namespace: "web" }, context: {}).value)
      .to include("cluster_id" => "production", "namespace" => "web", "kind" => "raw")
    expect(descriptor.redact(credential: "production", args: %w[get pods], namespace: "web"))
      .to eq("credential" => "[REDACTED CREDENTIAL]", "namespace" => "web", "args" => "[REDACTED KUBECTL ARGUMENTS]")
  end

  it "resolves raw kubectl scopes through visible kubeconfig credentials" do
    schema = described_class.permission_resource_scopes.fetch(:raw)
    user = Factories.user(admin: true)
    mcp_context = McpToolContext.new(surface: :admin, role: nil, user:)
    credential = kube_credential(user:, name: "production", payload: K8sCluster::ClusterCredential.build_kubeconfig(
      api_server_url: "https://k8s.example.com:6443", credentials: { "token" => "broker-token" }
    ))

    expect(schema.lookup("production", context: { mcp_context: })).to have_attributes(status: :ok, value: credential)
  end

  it "normalizes exact invocation fingerprints without retaining unrelated arguments" do
    descriptor = described_class.capability_descriptor("k8s.deployment/scale@v1")
    first = Permissions::InvocationFingerprint.call(
      descriptor:, arguments: { cluster_id: "7", namespace: "web", name: "api", replicas: 3, ignored: "value" }
    )
    second = Permissions::InvocationFingerprint.call(
      descriptor:, arguments: { name: "api", namespace: "web", replicas: 3, cluster_id: "7" }
    )

    expect(first).to eq(second)
  end

  it "includes secret-output authority in raw kubectl invocation fingerprints" do
    descriptor = described_class.capability_descriptor("k8s.raw/execute@v1")
    denied = Permissions::InvocationFingerprint.call(
      descriptor:, arguments: { credential: "production", args: %w[get secrets -o yaml], allow_secret_output: false }
    )
    allowed = Permissions::InvocationFingerprint.call(
      descriptor:, arguments: { credential: "production", args: %w[get secrets -o yaml], allow_secret_output: true }
    )

    expect(denied).not_to eq(allowed)
  end
end
