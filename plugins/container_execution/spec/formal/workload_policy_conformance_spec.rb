require "rails_helper"

# Conformance for ContainerExecutionModel.WorkloadPolicy. The fixture covers
# both policies and every combination of optional caller read-only/artifact
# mounts, configured grader tool paths, and the MCP socket. It calls the real
# availability checks, RunSpec construction, and DockerCli rendering. The Go
# broker's equivalent construction remains covered by its native contract test.
RSpec.describe "container execution workload policy model conformance" do
  cases = FormalConformance.cases("container_execution_workload_policy")

  def request(example)
    workspace = "/model/workspace"
    home = "/model/home"
    read_only = example.fetch("read_only") ? [ ProcessRunner::Mount.new(host_path: "/model/ro", mount_path: "/ro") ] : []
    artifacts = example.fetch("artifacts") ? ProcessRunner::Mount.new(host_path: "/model/artifacts", mount_path: "/artifacts") : nil
    read_write = example.fetch("policy") == "chat" ? [ workspace, home ] : [ workspace ]
    mounts = ProcessRunner::Mounts.new(workdir: workspace, read_write:, read_only:, artifacts:)
    chat_policy = Execution::ChatWorkloadPolicy.new
    chat = ChatSession.new(chat_provider: "codex")

    Execution::BackendTestKit.request(
      kind: example.fetch("policy") == "chat" ? "agent" : "grader",
      chdir: workspace,
      mounts:,
      env: example.fetch("policy") == "chat" ? { "HOME" => home } : {},
      workload_policy: example.fetch("policy") == "chat" ? chat_policy : nil,
      chat_session: example.fetch("policy") == "chat" ? chat : nil
    )
  end

  def mount_role(mount)
    case mount.fetch("target")
    when "/model/workspace", "/workspace" then "workspace"
    when "/home/coworker" then "provider_home"
    when "/ro" then "read_only"
    when "/artifacts" then "artifacts"
    when "/model/tool" then "tool"
    when ContainerExecution::Backend::MCP_SOCKET_CONTAINER_PATH then "mcp"
    else raise "unclassified mount: #{mount.inspect}"
    end
  end

  def ruby_answer(example)
    allow(ContainerExecution::Configuration).to receive_messages(
      mcp_socket_path: example.fetch("mcp") ? "/model/mcp.sock" : nil,
      read_only_tool_paths: example.fetch("tool") ? [ "/model/tool" ] : [],
      chat_agent_network: "dedicated",
      chat_agent_user: "1000:1000",
      chat_agent_dns: "192.0.2.1",
      seccomp_profile: "builtin"
    )
    allow(ContainerExecution::Configuration).to receive(:chat_agent_proxy_url).and_return("http://proxy.test:3128")

    req = request(example)
    policy = ContainerExecution::WorkloadPolicy::Base.resolve(req)
    accepted = policy.available?
    return { "accepted" => false, "mounts" => [], "network" => example.fetch("policy") == "grader" ? "none" : "dedicated",
             "drops_all_capabilities" => true } unless accepted

    spec = ContainerExecution::RunSpec.build(req, policy, "example/image:1", name: "syrus-exec-model")
    command = ContainerExecution::DockerCli.run_command(spec)
    drops_all = command.each_cons(2).include?([ "--cap-drop", "ALL" ]) &&
      command.each_cons(2).include?([ "--security-opt", "no-new-privileges" ])
    {
      "accepted" => true,
      "mounts" => spec.fetch("mounts").map { |mount| mount_role(mount) },
      "network" => spec.fetch("network") == "none" ? "none" : "dedicated",
      "drops_all_capabilities" => drops_all
    }
  end

  it "covers every policy and optional-mount combination" do
    flags = [ true, false ]
    combinations = %w[chat grader].product(flags, flags, flags, flags)
    expect(cases.map { |c| c.values_at("policy", "read_only", "artifacts", "mcp", "tool") }).to match_array(combinations)
  end

  it "matches the real workload policy and launch construction" do
    disagreements = cases.filter_map do |example|
      expected = example.slice("accepted", "mounts", "network", "drops_all_capabilities")
      actual = ruby_answer(example)
      "#{example.inspect}\nexpected: #{expected.inspect}\nactual:   #{actual.inspect}" unless actual == expected
    end

    expect(disagreements).to be_empty, disagreements.join("\n\n")
  end
end
