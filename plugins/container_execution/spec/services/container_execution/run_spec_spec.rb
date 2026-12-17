require "rails_helper"

RSpec.describe ContainerExecution::RunSpec do
  around do |example|
    previous = ENV.to_h
    example.run
  ensure
    ENV.replace(previous)
  end

  def request(**overrides)
    Execution::Request.new(**{
      env: { "CI" => "true" }, command: [ "bin/rspec", :fast ], chdir: "/syrus-home/workflows/1/app",
      mounts: ProcessRunner.mounts("/syrus-home/workflows/1", read_write: "/syrus-home/workflows/1"),
      network: "grader", resource_limits: nil, timeout: 5, stdin_data: "input", unsetenv_others: true,
      pgroup: true, stop_requested: -> { false }, on_output_chunk: nil, on_output_line: nil,
      kill_grace_seconds: 5, silent_timeout: nil, activity_probe: nil, kind: "grader", run: nil,
      workflow: nil, job: nil, chat_session: nil, agent: nil, display_command: nil,
      on_spawned_process: nil, workload_policy: nil, local_runner: nil
    }.merge(overrides))
  end

  def build(request)
    described_class.build(request, ContainerExecution::WorkloadPolicy::Base.resolve(request), "ghcr.io/tkadauke/w:1", name: "syrus-exec-a")
  end

  it "describes a grader run in the broker's wire format" do
    ENV.delete("SYRUS_PERSISTENT_MCP_SOCKET")
    ENV["SYRUS_CONTAINER_EXECUTION_READ_ONLY_PATHS"] = "/syrus-home/.local/share/mise"

    expect(build(request)).to eq(
      "name" => "syrus-exec-a", "image" => "ghcr.io/tkadauke/w:1", "command" => [ "bin/rspec", "fast" ],
      "workdir" => "/syrus-home/workflows/1/app", "env" => { "CI" => "true" }, "user" => "1000:1000",
      "mounts" => [
        { "source" => "/syrus-home/workflows/1", "target" => "/syrus-home/workflows/1", "read_only" => false },
        { "source" => "/syrus-home/.local/share/mise", "target" => "/syrus-home/.local/share/mise", "read_only" => true }
      ],
      "tmpfs" => [], "network" => "none", "dns" => [], "labels" => {}, "read_only_root" => false,
      "seccomp" => "builtin",
      "limits" => { "memory_bytes" => 0, "nano_cpus" => 0, "cpu_quota" => 0, "cpu_period" => 0,
                    "blkio_weight" => 0, "pids_limit" => 0 },
      "stdin" => "input"
    )
  end

  it "takes limits from the request over the policy's defaults" do
    limits = Execution::ResourceLimits.new(memory_max: "268435456", cpu_max: "50000 100000", io_weight: 200)

    expect(build(request(resource_limits: limits)).fetch("limits")).to include(
      "memory_bytes" => 268_435_456, "cpu_quota" => 50_000, "cpu_period" => 100_000, "blkio_weight" => 200
    )
  end

  it "reads Docker's size syntax" do
    expect(described_class.bytes("4g")).to eq(4 * 1024**3)
    expect(described_class.bytes("256m")).to eq(256 * 1024**2)
    expect(described_class.bytes("1024")).to eq(1024)
    expect(described_class.bytes("max")).to be_nil
  end

  it "names containers so the broker's policy accepts them" do
    expect(described_class.container_name).to match(/\Asyrus-exec-[a-z0-9][a-z0-9-]{0,62}\z/)
  end
end
