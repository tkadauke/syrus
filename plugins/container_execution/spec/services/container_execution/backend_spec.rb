require "rails_helper"
require "socket"
require "tmpdir"
require "execution/backend_test_kit"

RSpec.describe ContainerExecution::Backend do
  around do |example|
    @previous_env = ENV.to_h
    # A developer's own Docker settings would otherwise reach the client env.
    ContainerExecution::Configuration::DOCKER_CLIENT_ENV_KEYS.each { |key| ENV.delete(key) }
    Dir.mktmpdir("container-execution") do |dir|
      @workspace = dir
      @host_workspace = File.join(dir, "host")
      @container_workspace = File.join(dir, "container")
      FileUtils.mkdir_p([ @host_workspace, @container_workspace ])
      example.run
    end
  ensure
    ENV.replace(@previous_env) if @previous_env
    @docker_socket&.close
  end

  it "is only available for grader requests with configured Docker and host-visible mounts" do
    ENV.delete("SYRUS_CONTAINER_EXECUTION_IMAGE")
    expect(described_class.available_for?(request(kind: "grader"))).to be(false)

    configure_container_execution

    expect(described_class.available_for?(request(kind: "agent"))).to be(false)
    expect(described_class.available_for?(request(kind: "grader"))).to be(true)
  end

  it "declines grader requests when Docker cannot be launched" do
    ENV["SYRUS_CONTAINER_EXECUTION_IMAGE"] = "syrus-worker:test"
    ENV["SYRUS_CONTAINER_EXECUTION_DOCKER"] = File.join(@workspace, "missing-docker")
    configure_host_paths
    configure_docker_socket

    expect(described_class.available_for?(request(kind: "grader"))).to be(false)
  end

  it "declines grader requests when Docker transport is not reachable from the worker" do
    ENV["SYRUS_CONTAINER_EXECUTION_IMAGE"] = "syrus-worker:test"
    ENV["SYRUS_CONTAINER_EXECUTION_DOCKER_SOCKET"] = File.join(@workspace, "missing-docker.sock")
    configure_docker_command
    configure_host_paths

    expect(described_class.available_for?(request(kind: "grader"))).to be(false)
  end

  it "declines grader requests when a requested mount has no host path mapping" do
    configure_container_execution(host_paths: "#{@container_workspace}/elsewhere=#{@host_workspace}/elsewhere")

    expect(described_class.available_for?(request(kind: "grader"))).to be(false)
  end

  it "is available without a global image when an opted-in repository declares a devcontainer" do
    configure_container_execution
    ENV.delete("SYRUS_CONTAINER_EXECUTION_IMAGE")
    ENV["SYRUS_CONTAINER_EXECUTION_DEVCONTAINER"] = "true"
    job = Factories.job
    stub_repository_content(job.repository, files: { ".devcontainer.json" => '{"image":"ruby:3.4"}' })

    expect(described_class.available_for?(request(kind: "grader", job: job))).to be(true)
  end

  it "translates mounts, network policy, resource limits, env, workdir, and the MCP socket into docker run args" do
    configure_container_execution
    backend = described_class.new(container_name: -> { "syrus-exec-test" })
    nested = File.join(@container_workspace, "app")
    FileUtils.mkdir_p(nested)
    activity_probe = -> { "active" }
    captured = nil

    stub_docker do |kwargs|
      captured = kwargs
      success_result
    end

    result = backend.run(request(
      chdir: nested,
      mounts: ProcessRunner.mounts(
        @container_workspace,
        read_write: ProcessRunner::Mount.new(host_path: @container_workspace, mount_path: "/workspace"),
        read_only: [ ProcessRunner::Mount.new(host_path: "/opt/cache", mount_path: "/cache") ],
        artifacts: ProcessRunner::Mount.new(
          host_path: File.join(@container_workspace, "artifacts"),
          mount_path: "/artifacts"
        )
      ),
      env: { "CI" => "true" },
      activity_probe: activity_probe,
      resource_limits: Execution::ResourceLimits.new(memory_max: "268435456", cpu_max: "50000 100000", io_weight: 200),
      command: [ "bash", "-c", "bin/rspec" ]
    ))

    expect(result).to be_success
    expect(captured[:backend]).to be_a(Execution::Local)
    expect(captured[:network]).to eq("grader")
    expect(captured[:activity_probe]).to be(activity_probe)
    command = captured.fetch(:command)
    expect(command.first(2)).to eq([ fake_docker_path, "run" ])
    expect(command.last(4)).to eq([ "syrus-worker:test", "bash", "-c", "bin/rspec" ])
    options = docker_options(command[2...-4])
    %w[--rm --init].each { |flag| expect(options.fetch(flag)).to eq(["true"]) }
    {
      "--name" => "syrus-exec-test", "--network" => "none", "--user" => "1000:1000",
      "--memory" => "268435456", "--cpu-quota" => "50000", "--cpu-period" => "100000",
      "--blkio-weight" => "200", "--workdir" => "/workspace/app"
    }.each do |flag, value|
      expect(options.fetch(flag)).to eq([ value ]), "wrong Docker option #{flag}"
    end
    expect(options.fetch("--label")).to include("io.syrus.execution=true")
    expect(options.fetch("--cap-drop")).to contain_exactly("ALL")
    expect(options.keys).not_to include("--privileged", "--cap-add", "--device", "--volume", "--volumes-from", "--env-file")
    expect(options.fetch("--security-opt")).to contain_exactly("no-new-privileges", "seccomp=builtin")
    expect(options.fetch("--env")).to contain_exactly("CI", "SYRUS_PERSISTENT_MCP_SOCKET")
    expect(options.fetch("--mount")).to contain_exactly(
      "type=bind,src=#{@host_workspace},dst=/workspace",
      "type=bind,src=#{@workspace}/cache,dst=/cache,readonly",
      "type=bind,src=#{File.join(@host_workspace, "artifacts")},dst=/artifacts",
      "type=bind,src=#{@host_workspace}/mcp.sock,dst=/run/syrus/mcp.sock,readonly"
    )
  end

  it "removes the container by name when the Docker client is killed before it exits" do
    configure_container_execution
    killed = success_result.with(exit_status: nil, timed_out: true)
    commands = []
    stub_docker do |options|
      commands << options.fetch(:command)
      killed
    end

    result = described_class.new(container_name: -> { "syrus-exec-killed" }).run(request)

    expect(result).to be(killed)
    expect(commands.last).to eq([ fake_docker_path, "rm", "--force", "syrus-exec-killed" ])
  end

  it "removes the container when launching raises" do
    configure_container_execution
    commands = []
    stub_docker do |options|
      commands << options.fetch(:command)
      raise Interrupt if options.fetch(:command).include?("run")
    end

    expect { described_class.new(container_name: -> { "syrus-exec-raised" }).run(request) }.to raise_error(Interrupt)
    expect(commands.last).to eq([ fake_docker_path, "rm", "--force", "syrus-exec-raised" ])
  end

  it "leaves removal to --rm when the container exits on its own" do
    configure_container_execution
    commands = []
    failed = success_result.with(exit_status: 1)
    stub_docker do |options|
      commands << options.fetch(:command)
      failed
    end

    described_class.new.run(request)

    expect(commands).to include(a_collection_including("run", "--rm"))
    expect(commands).not_to include(a_collection_including("rm"))
  end

  it "gives the Docker client the worker's daemon address without forwarding it into the container" do
    configure_container_execution
    ENV["DOCKER_HOST"] = "tcp://127.0.0.1:2375"
    captured = nil
    stub_docker { |kwargs| captured = kwargs; success_result }

    described_class.new.run(request(env: { "CI" => "true" }))

    expect(captured[:env]).to include("DOCKER_HOST" => "tcp://127.0.0.1:2375")
    expect(captured[:command].join(" ")).not_to include("DOCKER_HOST")
  end

  it "mounts configured tool directories read-only at the same path for graders" do
    configure_container_execution(host_paths: [
      "#{@container_workspace}=#{@host_workspace}",
      "/syrus-home/.local/share/mise=/var/lib/syrus-home/.local/share/mise"
    ].join(","))
    ENV["SYRUS_CONTAINER_EXECUTION_READ_ONLY_PATHS"] = "/syrus-home/.local/share/mise"
    captured = nil
    stub_docker { |kwargs| captured = kwargs; success_result }

    expect(described_class.available_for?(request)).to be(true)
    described_class.new.run(request)

    expect(captured[:command]).to include("--mount",
      "type=bind,src=/var/lib/syrus-home/.local/share/mise,dst=/syrus-home/.local/share/mise,readonly")
  end

  it "declines graders when a configured tool directory has no host path" do
    configure_container_execution
    ENV["SYRUS_CONTAINER_EXECUTION_READ_ONLY_PATHS"] = "/opt/unmapped-tools"

    expect(described_class.available_for?(request)).to be(false)
  end

  %w[codex claude muse agy].each do |provider|
    it "confines #{provider} coworker turns to the checkout, provider home, tmpfs, and MCP socket" do
      configure_container_execution(host_paths: "#{@container_workspace}=#{@host_workspace}")
      agent_home = File.join(@container_workspace, "agent-home-#{provider}")
      FileUtils.mkdir_p(agent_home)
      policy = Execution::ChatWorkloadPolicy.new
      captured = nil
      stub_docker { |kwargs| captured = kwargs; success_result }

      configure_coworker_egress(provider)
      chat = ChatSession.new(chat_provider: provider)
      coworker_request = request(
        kind: "agent", network: "agent", chat_session: chat,
        workload_policy: policy,
        mounts: ProcessRunner.agent_mounts(@container_workspace, agent_home),
        env: {
          "HOME" => agent_home, "PROVIDER" => provider,
          "SERVICE_TOKEN" => "broker-only-secret",
          "SYRUS_CLI_INVOCATION_CONTEXT" => "broker-lease-secret",
          "HTTPS_PROXY" => "http://unsafe-host-proxy:8080",
          "https_proxy" => "http://unsafe-host-proxy:8080",
          "no_proxy" => "169.254.169.254"
        }
      )

      expect(described_class.available_for?(coworker_request)).to be(true)
      described_class.new.run(coworker_request)
      command = captured.fetch(:command)
      mounts = command.each_index.filter_map { |index| command[index + 1] if command[index] == "--mount" }

      # The container's env travels in the client's environment; the policy's
      # values replace the request's (proxy, HOME) and secrets never appear.
      expect(captured.fetch(:env)).to include("PROVIDER" => provider, "HOME" => "/home/coworker",
        "HTTPS_PROXY" => "http://egress-proxy:3128", "https_proxy" => "http://egress-proxy:3128",
        "NO_PROXY" => "", "no_proxy" => "", "TMPDIR" => "/tmp", "SYRUS_WORKSPACE" => "/workspace",
        "SYRUS_MCP_SOCKET" => "/run/syrus/mcp.sock", "SYRUS_PERSISTENT_MCP_SOCKET" => "/run/syrus/mcp.sock")
      expect(captured.to_json).not_to include("broker-only-secret", "broker-lease-secret", "SERVICE_TOKEN",
        "SYRUS_CLI_INVOCATION_CONTEXT", "unsafe-host-proxy", "169.254.169.254")

      expect(command).to include("--read-only", "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
        "--security-opt", "seccomp=builtin", "--pids-limit", "256", "--memory", (4 * 1024**3).to_s, "--cpus", "2")
      expect(command).to include("--network", "syrus-coworker-egress", "--dns", "192.0.2.53",
        "--label", "io.syrus.egress-profile=#{provider}")
      expect(command).to include("--env", "HTTPS_PROXY", "--env", "https_proxy", "--env", "NO_PROXY", "--env", "no_proxy")
      expect(command).to include("--tmpfs", "/tmp:rw,nosuid,nodev,noexec,size=256m")
      expect(mounts).to contain_exactly(
        "type=bind,src=#{@host_workspace},dst=/workspace",
        "type=bind,src=#{File.join(@host_workspace, "agent-home-#{provider}")},dst=/home/coworker",
        "type=bind,src=#{@host_workspace}/mcp.sock,dst=/run/syrus/mcp.sock,readonly"
      )
      expect(command).to include("--workdir", "/workspace", "--env", "HOME", "--env", "TMPDIR",
        "--env", "SYRUS_WORKSPACE", "--env", "SYRUS_MCP_SOCKET", "--env", "SYRUS_PERSISTENT_MCP_SOCKET")
      expect(mounts.join(" ")).not_to match(%r{/(?:workflows|agent_homes)/(?![^ ]*agent-home-#{provider})})
    end
  end

  it "attributes a pinned runtime image digest to the process that runs it" do
    configure_container_execution(host_paths: "#{@container_workspace}=#{@host_workspace}")
    configure_coworker_egress("claude")
    agent_home = File.join(@container_workspace, "agent-home")
    FileUtils.mkdir_p(agent_home)
    digest = "sha256:#{'a' * 64}"
    policy = Execution::ChatWorkloadPolicy.new(runtime_image_digest: digest)
    ENV["SYRUS_CONTAINER_EXECUTION_IMAGE"] = "registry.example/coworker@#{digest}"
    attributions = {}
    stub_docker do |kwargs|
      attributions[kwargs.fetch(:kind)] = kwargs.fetch(:resource_attribution)
      success_result
    end
    chat = ChatSession.new(chat_provider: "claude")
    mounts = ProcessRunner.agent_mounts(@container_workspace, agent_home)

    described_class.new.run(request(kind: "agent", network: "agent", chat_session: chat,
      workload_policy: policy, mounts:, env: { "HOME" => agent_home }))
    described_class.new.run(request)

    # The inner runner's registration is the revocation admission check;
    # without the digest a revoked image would launch and evade termination.
    expect(attributions.fetch("agent")).to include("runtime_image_digest" => digest)
    expect(attributions.fetch("grader")).not_to have_key("runtime_image_digest")
  end

  it "adds only the fixed bounded executable scratch mount when the administrator selects that profile" do
    configure_container_execution(host_paths: "#{@container_workspace}=#{@host_workspace}")
    configure_coworker_egress("codex")
    ENV["SYRUS_CONTAINER_EXECUTION_CHAT_AGENT_MOUNT_PROFILE"] = "executable_scratch"
    ENV["SYRUS_CONTAINER_EXECUTION_CHAT_AGENT_SCRATCH"] = "768m"
    agent_home = File.join(@container_workspace, "agent-home")
    FileUtils.mkdir_p(agent_home)
    policy = Execution::ChatWorkloadPolicy.new
    chat = ChatSession.new(chat_provider: "codex")
    command = nil
    stub_docker { |kwargs| command = kwargs.fetch(:command); success_result }

    described_class.new.run(request(kind: "agent", chat_session: chat, workload_policy: policy,
      mounts: ProcessRunner.agent_mounts(@container_workspace, agent_home), env: { "HOME" => agent_home }))

    expect(command).to include("--tmpfs", "/scratch:rw,nosuid,nodev,exec,size=768m")
    expect(command.each_index.filter_map { |index| command[index + 1] if command[index] == "--mount" })
      .not_to include(a_string_including("/scratch"))
  end

  it "fails closed for an unknown administrator mount profile" do
    configure_container_execution(host_paths: "#{@container_workspace}=#{@host_workspace}")
    configure_coworker_egress("codex")
    ENV["SYRUS_CONTAINER_EXECUTION_CHAT_AGENT_MOUNT_PROFILE"] = "coworker-supplied"
    agent_home = File.join(@container_workspace, "agent-home")
    FileUtils.mkdir_p(agent_home)
    policy = Execution::ChatWorkloadPolicy.new
    chat = ChatSession.new(chat_provider: "codex")

    expect(described_class.available_for?(request(kind: "agent", chat_session: chat, workload_policy: policy,
      mounts: ProcessRunner.agent_mounts(@container_workspace, agent_home), env: { "HOME" => agent_home }))).to be(false)
  end

  it "fails closed when the provider egress profile is not configured" do
    configure_container_execution(host_paths: "#{@container_workspace}=#{@host_workspace}")
    agent_home = File.join(@container_workspace, "agent-home")
    FileUtils.mkdir_p(agent_home)
    policy = Execution::ChatWorkloadPolicy.new
    chat = ChatSession.new(chat_provider: "codex")
    coworker_request = request(kind: "agent", chat_session: chat, workload_policy: policy,
      mounts: ProcessRunner.agent_mounts(@container_workspace, agent_home), env: { "HOME" => agent_home })

    expect(described_class.available_for?(coworker_request)).to be(false)
  end

  it "rejects coworker requests whose writable mounts are not the checkout and declared provider home" do
    configure_container_execution(host_paths: "#{@container_workspace}=#{@host_workspace}")
    agent_home = File.join(@container_workspace, "agent-home")
    other_workspace = File.join(@container_workspace, "other-workspace")
    FileUtils.mkdir_p([ agent_home, other_workspace ])
    policy = Execution::ChatWorkloadPolicy.new
    unsafe_mounts = ProcessRunner.mounts(
      @container_workspace,
      read_write: [ @container_workspace, other_workspace ]
    )

    unsafe_request = request(
      kind: "agent", workload_policy: policy, mounts: unsafe_mounts,
      env: { "HOME" => agent_home }
    )

    expect(described_class.available_for?(unsafe_request)).to be(false)
  end

  it "rejects every caller-supplied read-only and artifact mount" do
    configure_container_execution(host_paths: "#{@container_workspace}=#{@host_workspace}")
    configure_coworker_egress("codex")
    agent_home = File.join(@container_workspace, "agent-home")
    FileUtils.mkdir_p(agent_home)
    policy = Execution::ChatWorkloadPolicy.new
    chat = ChatSession.new(chat_provider: "codex")
    base = { kind: "agent", chat_session: chat, workload_policy: policy, env: { "HOME" => agent_home } }

    read_only = ProcessRunner.mounts(@container_workspace,
      read_write: [ @container_workspace, agent_home ], read_only: agent_home)
    artifacts = ProcessRunner.mounts(@container_workspace,
      read_write: [ @container_workspace, agent_home ], artifacts: agent_home)

    expect(described_class.available_for?(request(**base, mounts: read_only))).to be(false)
    expect(described_class.available_for?(request(**base, mounts: artifacts))).to be(false)
  end

  it "rejects socket, device, data-root, and cross-coworker mount fixtures" do
    configure_container_execution(host_paths: "#{@container_workspace}=#{@host_workspace}")
    configure_coworker_egress("codex")
    agent_home = File.join(@container_workspace, "agent-home")
    FileUtils.mkdir_p(agent_home)
    policy = Execution::ChatWorkloadPolicy.new
    chat = ChatSession.new(chat_provider: "codex")

    [
      File.join(@container_workspace, "docker.sock"),
      File.join(@container_workspace, "dev-kvm"),
      File.join(@container_workspace, "syrus-data"),
      File.join(@container_workspace, "other-coworker")
    ].each do |hostile_path|
      FileUtils.touch(hostile_path)
      mounts = ProcessRunner.mounts(@container_workspace,
        read_write: [ @container_workspace, agent_home, hostile_path ])
      hostile = request(kind: "agent", chat_session: chat, workload_policy: policy,
        mounts: mounts, env: { "HOME" => agent_home })

      expect(described_class.available_for?(hostile)).to be(false), "expected #{hostile_path} to be rejected"
    end
  end

  it "keeps privilege, process, disk, and network ceilings outside image control" do
    configure_container_execution(host_paths: "#{@container_workspace}=#{@host_workspace}")
    configure_coworker_egress("codex")
    agent_home = File.join(@container_workspace, "agent-home")
    FileUtils.mkdir_p(agent_home)
    policy = Execution::ChatWorkloadPolicy.new
    chat = ChatSession.new(chat_provider: "codex")
    command = nil
    stub_docker do |kwargs|
      command = kwargs.fetch(:command)
      success_result
    end

    described_class.new.run(request(kind: "agent", chat_session: chat, workload_policy: policy,
      mounts: ProcessRunner.agent_mounts(@container_workspace, agent_home), env: { "HOME" => agent_home }))

    expect(command).to include("--read-only", "--user", "1000:1000", "--cap-drop", "ALL",
      "--security-opt", "no-new-privileges", "--pids-limit", "256", "--memory", (4 * 1024**3).to_s, "--cpus", "2",
      "--tmpfs", "/tmp:rw,nosuid,nodev,noexec,size=256m")
    expect(command).not_to include("--privileged", "--device", "/var/run/docker.sock")
    expect(command).to include("--network", "syrus-coworker-egress", "--dns", "192.0.2.53")
  end

  it "rejects a working directory outside the authorized coworker workspace" do
    configure_container_execution(host_paths: "#{@container_workspace}=#{@host_workspace}")
    configure_coworker_egress("codex")
    agent_home = File.join(@container_workspace, "agent-home")
    FileUtils.mkdir_p(agent_home)
    policy = Execution::ChatWorkloadPolicy.new
    chat = ChatSession.new(chat_provider: "codex")

    expect(described_class.available_for?(request(kind: "agent", chat_session: chat, workload_policy: policy,
      chdir: @workspace, mounts: ProcessRunner.agent_mounts(@container_workspace, agent_home),
      env: { "HOME" => agent_home }))).to be(false)
  end

  # Preserve repeated flags and embedded '=' in bind mounts and environment values.
  def docker_options(arguments)
    aliases = { "--net" => "--network", "-u" => "--user", "-m" => "--memory", "-w" => "--workdir",
                "-l" => "--label", "-e" => "--env", "-v" => "--volume" }
    options = {}
    arguments.each_with_index do |token, index|
      next unless token.start_with?("-")

      flag, value = token.split("=", 2)
      if aliases.key?(token.first(2)) && token.length > 2
        flag = token.first(2)
        value = token[2..].delete_prefix("=")
      end
      flag = aliases.fetch(flag, flag)
      value ||= %w[--rm --init --privileged].include?(flag) ? "true" : arguments[index + 1]
      (options[flag] ||= []) << value
    end
    options
  end

  # Observe launches at the Docker boundary, including cleanup via capture.
  def stub_docker(&execute)
    allow(ProcessRunner).to receive(:new).and_wrap_original do |build, **options|
      runner = build.call(**options)
      if options.fetch(:command).first == fake_docker_path
        allow(runner).to receive(:run) { execute.call(options) }
        allow(runner).to receive(:capture) { execute.call(options) }
      end
      runner
    end
  end

  def configure_container_execution(host_paths: nil)
    ENV["SYRUS_CONTAINER_EXECUTION_IMAGE"] = "syrus-worker:test"
    configure_docker_command
    configure_docker_socket
    configure_host_paths(host_paths)
    ENV["SYRUS_PERSISTENT_MCP_SOCKET"] = "#{@container_workspace}/mcp.sock"
  end

  def configure_coworker_egress(provider)
    ENV["SYRUS_CONTAINER_EXECUTION_COWORKER_NETWORK"] = "syrus-coworker-egress"
    ENV["SYRUS_CONTAINER_EXECUTION_COWORKER_DNS"] = "192.0.2.53"
    ENV["SYRUS_CONTAINER_EXECUTION_#{provider.upcase}_PROXY"] = "http://egress-proxy:3128"
  end

  def configure_docker_command
    File.write(fake_docker_path, "#!/bin/sh\n")
    FileUtils.chmod(0o755, fake_docker_path)
    ENV["SYRUS_CONTAINER_EXECUTION_DOCKER"] = fake_docker_path
  end

  def configure_docker_socket
    socket_path = File.join(@workspace, "docker.sock")
    @docker_socket&.close
    @docker_socket = UNIXServer.new(socket_path)
    ENV["SYRUS_CONTAINER_EXECUTION_DOCKER_SOCKET"] = socket_path
  end

  def configure_host_paths(host_paths = nil)
    ENV["SYRUS_CONTAINER_EXECUTION_HOST_PATHS"] = host_paths || [
      "#{@container_workspace}=#{@host_workspace}",
      "/opt/cache=#{@workspace}/cache"
    ].join(",")
  end

  def fake_docker_path
    File.join(@workspace, "docker")
  end

  def request(overrides = {})
    defaults = {
      env: {},
      command: [ "true" ],
      chdir: @container_workspace,
      mounts: ProcessRunner.mounts(@container_workspace),
      network: "grader",
      resource_limits: nil,
      timeout: 5,
      stdin_data: nil,
      unsetenv_others: true,
      pgroup: true,
      stop_requested: -> { false },
      on_output_chunk: nil,
      on_output_line: nil,
      kill_grace_seconds: ProcessRunner::TERM_GRACE_SECONDS,
      silent_timeout: nil,
      activity_probe: nil,
      kind: "grader",
      run: nil,
      workflow: nil,
      job: nil,
      chat_session: nil,
      agent: nil,
      display_command: nil,
      on_spawned_process: nil,
      workload_policy: nil,
      local_runner: nil
    }
    Execution::Request.new(**defaults.merge(overrides))
  end

  def success_result
    ProcessRunner::Result.new(
      exit_status: 0,
      timed_out: false,
      stopped: false,
      silent_timed_out: false,
      operator_killed: false,
      aliveness_failed: false,
      duration_s: 0.1,
      spawned_process_id: nil
    )
  end
end

class ContainerBackendContractAdapter
  def initialize(example)
    @example = example
    ENV["SYRUS_CONTAINER_EXECUTION_IMAGE"] = "syrus-worker:test"
    ENV["SYRUS_CONTAINER_EXECUTION_HOST_PATHS"] = "/host=/host"
    ENV["SYRUS_PERSISTENT_MCP_SOCKET"] = "/host/mcp.sock"
  end

  def verify_mount_semantics!
    command, = capture(probe_request)
    mounts = values_after(command, "--mount")
    mounts.include?("type=bind,src=/host/work,dst=/work") &&
      mounts.include?("type=bind,src=/host/cache,dst=/cache,readonly") &&
      mounts.include?("type=bind,src=/host/artifacts,dst=/artifacts")
  end

  def verify_network_profile!
    command, = capture(probe_request)
    value_after(command, "--network") == "none"
  end

  def verify_resource_limits!
    command, = capture(probe_request(resource_limits: Execution::BackendTestKit.limits))
    value_after(command, "--memory") == "268435456" &&
      value_after(command, "--cpu-quota") == "50000" &&
      value_after(command, "--cpu-period") == "100000" &&
      value_after(command, "--blkio-weight") == "200"
  end

  def mcp_round_trip(payload)
    Dir.mktmpdir("container-backend-mcp") do |dir|
      socket_path = File.join(dir, "mcp.sock")
      ENV["SYRUS_PERSISTENT_MCP_SOCKET"] = socket_path
      ENV["SYRUS_CONTAINER_EXECUTION_HOST_PATHS"] = "/host=/host,#{dir}=#{dir}"
      server = UNIXServer.new(socket_path)
      thread = Thread.new do
        client = server.accept
        client.gets == "#{payload}\n" && client.puts(Execution::BackendTestKit::PROBE_REPLY)
        client.close
      end
      command, _result, env = capture(probe_request)
      socket_mount = values_after(command, "--mount").find { |value| value.include?("dst=/run/syrus/mcp.sock") }
      raise "MCP socket was not mounted read-only" unless socket_mount&.end_with?(",readonly")
      raise "MCP endpoint was not advertised" unless values_after(command, "--env").include?("SYRUS_PERSISTENT_MCP_SOCKET") &&
        env["SYRUS_PERSISTENT_MCP_SOCKET"] == "/run/syrus/mcp.sock"

      source = socket_mount.split(",").find { |field| field.start_with?("src=") }.delete_prefix("src=")
      client = UNIXSocket.new(source)
      client.puts(payload)
      reply = client.gets&.strip
      client.close
      thread.value
      reply
    ensure
      server&.close
      thread&.kill if thread&.alive?
      ENV["SYRUS_PERSISTENT_MCP_SOCKET"] = "/host/mcp.sock"
      ENV["SYRUS_CONTAINER_EXECUTION_HOST_PATHS"] = "/host=/host"
    end
  end

  def run(request)
    _, result = capture(request)
    result
  end

  def fallback(request)
    raise "container backend unexpectedly accepted a non-grader request" if ContainerExecution::Backend.available_for?(request.with(kind: "agent"))

    local = Object.new
    local.define_singleton_method(:run) { |_value| Execution::BackendTestKit.success_result }
    Execution::Router.new(local: local).run(request.with(kind: "agent"))
  end

  private

  def capture(request)
    command = nil
    env = nil
    @example.allow_any_instance_of(Execution::Local).to @example.receive(:run) do |_backend, launch|
      command = launch.command
      env = launch.env
      Execution::BackendTestKit.success_result
    end
    result = ContainerExecution::Backend.new.run(request)
    [ command, result, env ]
  end

  def probe_request(**overrides)
    mounts = ProcessRunner::Mounts.new(
      workdir: "/host/work",
      read_write: ProcessRunner::Mount.new(host_path: "/host/work", mount_path: "/work"),
      read_only: ProcessRunner::Mount.new(host_path: "/host/cache", mount_path: "/cache"),
      artifacts: ProcessRunner::Mount.new(host_path: "/host/artifacts", mount_path: "/artifacts")
    )
    Execution::BackendTestKit.request(**{ chdir: "/host/work", mounts: mounts }.merge(overrides))
  end

  def values_after(command, flag)
    command.each_index.filter_map { |index| command[index + 1] if command[index] == flag }
  end

  def value_after(command, flag) = command[command.index(flag) + 1]
end

Execution::BackendTestKit.define_examples(
  RSpec,
  adapter: ->(example) { ContainerBackendContractAdapter.new(example) }
)
