require "rails_helper"

RSpec.describe ContainerExecution::Backend, "through the execution broker" do
  around do |example|
    previous = ENV.to_h
    ContainerExecution::Configuration::DOCKER_CLIENT_ENV_KEYS.each { |key| ENV.delete(key) }
    Dir.mktmpdir("broker-mode") do |dir|
      @workspace = File.join(dir, "workflows", "1")
      FileUtils.mkdir_p(@workspace)
      @root = dir
      example.run
    end
  ensure
    ENV.replace(previous)
    ContainerExecution::Broker.reset!
  end

  before do
    ENV["SYRUS_CONTAINER_EXECUTION_IMAGE"] = "ghcr.io/tkadauke/worker:test"
    ENV["SYRUS_CONTAINER_EXECUTION_BROKER"] = "unix:/run/syrus-exec/broker.sock"
    ENV["SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN"] = "t" * 32
    ENV.delete("SYRUS_PERSISTENT_MCP_SOCKET")
    ENV.delete("SYRUS_CONTAINER_EXECUTION_READ_ONLY_PATHS")
    # No Docker at all: the worker reaches containers only through the broker.
    ENV["SYRUS_CONTAINER_EXECUTION_DOCKER"] = "/nonexistent/docker"
  end

  def broker_info(roots: [ @root ], networks: [])
    allow(ContainerExecution::Broker).to receive(:info)
      .and_return(ContainerExecution::Broker::Info.new(roots: roots, networks: networks))
  end

  def request(**overrides)
    Execution::Request.new(**{
      env: { "CI" => "true" }, command: [ "bin/rspec" ], chdir: @workspace,
      mounts: ProcessRunner.mounts(@workspace, read_write: @workspace), network: "grader",
      resource_limits: nil, timeout: 5, stdin_data: "input", unsetenv_others: true, pgroup: true,
      stop_requested: -> { false }, on_output_chunk: nil, on_output_line: nil, kill_grace_seconds: 5,
      silent_timeout: nil, activity_probe: nil, kind: "grader", run: nil, workflow: nil, job: nil,
      chat_session: nil, agent: nil, display_command: nil, on_spawned_process: nil,
      workload_policy: nil, local_runner: nil
    }.merge(overrides))
  end

  it "is available when the broker can mount everything the request needs" do
    broker_info

    expect(described_class.available_for?(request)).to be(true)
  end

  it "is unavailable when the broker does not answer" do
    allow(ContainerExecution::Broker).to receive(:info).and_return(nil)

    expect(described_class.available_for?(request)).to be(false)
  end

  it "is unavailable when a mount lies outside the broker's roots" do
    broker_info(roots: [ "/elsewhere" ])

    expect(described_class.available_for?(request)).to be(false)
  end

  it "is unavailable for a tool directory outside the broker's roots" do
    broker_info
    ENV["SYRUS_CONTAINER_EXECUTION_READ_ONLY_PATHS"] = "/opt/tools"

    expect(described_class.available_for?(request)).to be(false)
  end

  it "is unavailable for a pinned runtime image the broker's daemon cannot see" do
    broker_info
    policy = Data.define(:chat_agent?, :runtime_image).new(false, RuntimeImage.new)
    expect(described_class.available_for?(request(workload_policy: policy.with(runtime_image: nil)))).to be(true)

    expect(described_class.available_for?(request(workload_policy: policy))).to be(false)
  end

  it "runs the client with the spec on stdin and only the broker settings in its environment" do
    broker_info
    captured = nil
    allow_any_instance_of(Execution::Local).to receive(:run) do |_backend, request|
      captured = request.to_h
      :result
    end

    result = described_class.new(container_name: -> { "syrus-exec-test" }).run(request)

    expect(result).to eq(:result)
    expect(captured[:command]).to eq([ RbConfig.ruby, ContainerExecution::Broker::CLIENT_PATH ])
    expect(captured[:env]).to eq(
      "SYRUS_CONTAINER_EXECUTION_BROKER" => "unix:/run/syrus-exec/broker.sock",
      "SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN" => "t" * 32
    )
    expect(captured[:network]).to eq("prepare")
    expect(captured[:resource_limits]).to be_nil
    spec = JSON.parse(captured[:stdin_data])
    expect(spec).to include("name" => "syrus-exec-test", "image" => "ghcr.io/tkadauke/worker:test",
      "command" => [ "bin/rspec" ], "env" => { "CI" => "true" }, "stdin" => "input", "user" => "1000:1000")
    expect(spec.fetch("mounts")).to eq([ { "source" => @workspace, "target" => @workspace, "read_only" => false } ])
  end

  it "reads the broker token from a file" do
    ENV.delete("SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN")
    token_file = File.join(@root, "token")
    File.write(token_file, "#{"f" * 32}\n")
    ENV["SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN_FILE"] = token_file

    expect(ContainerExecution::Configuration.broker_token).to eq("f" * 32)
    expect(ContainerExecution::Broker.client_command_with_arguments).to eq(
      [ RbConfig.ruby, ContainerExecution::Broker::CLIENT_PATH, "--broker", "unix:/run/syrus-exec/broker.sock",
        "--token-file", token_file ]
    )
  end

  it "caches the broker's answer, and a failure only briefly" do
    now = 0
    clock = -> { now }
    answer = nil
    allow(ContainerExecution::Broker).to receive(:fetch_info) { answer }
    expect(ContainerExecution::Broker.info(clock:)).to be_nil
    answer = ContainerExecution::Broker::Info.new(roots: [ @root ], networks: [])
    now = ContainerExecution::Broker::FAILURE_TTL - 1
    expect(ContainerExecution::Broker.info(clock:)).to be_nil
    now += 2
    expect(ContainerExecution::Broker.info(clock:)).to eq(answer)
    cached = answer
    answer = nil
    now += ContainerExecution::Broker::INFO_TTL - 1
    expect(ContainerExecution::Broker.info(clock:)).to eq(cached)
    now += 2
    expect(ContainerExecution::Broker.info(clock:)).to be_nil
  end
end
