require "rails_helper"
require "rubygems/package"

RSpec.describe RuntimeImages::WorkerCache::CliEngine do
  subject(:engine) { described_class.new(binary: "docker") }

  def capture(success: true, timed_out: false, stdout: "", stderr: "")
    result = ProcessRunner::Result.new(exit_status: success ? 0 : 1, timed_out:, stopped: false, silent_timed_out: false,
      operator_killed: false, aliveness_failed: false, duration_s: 0, spawned_process_id: nil)
    ProcessRunner::CaptureResult.new(result:, stdout:, stderr:, stdout_truncated: false, stderr_truncated: false)
  end

  let(:commands) { [] }

  def stub_runner(response, &on_execute)
    allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **options|
      runner = original.call(**options)
      if options[:command].first == "docker"
        allow(runner).to receive(:capture) do
          commands << options
          on_execute&.call(options)
          response
        end
      end
      runner
    end
  end

  it "reads proven digests from RepoDigests" do
    stub_runner(capture(stdout: '["host/repo@sha256:abc"]'))
    expect(engine.digests("host/repo@sha256:abc")).to eq(["sha256:abc"])
  end

  it "reports no digests for an absent image or unparsable output" do
    stub_runner(capture(success: false))
    expect(engine.digests("x")).to eq([])
    stub_runner(capture(stdout: "nope"))
    expect(engine.digests("x")).to eq([])
  end

  it "reads image labels, and reports none for an absent image or null labels" do
    stub_runner(capture(stdout: '{"a":"1"}'))
    expect(engine.labels("x")).to eq("a" => "1")
    stub_runner(capture(stdout: "null"))
    expect(engine.labels("x")).to eq({})
    stub_runner(capture(success: false))
    expect(engine.labels("x")).to eq({})
  end

  it "raises EngineTimeout when a pull times out" do
    stub_runner(capture(success: false, timed_out: true))
    expect { engine.pull("host/r@sha256:a", timeout: 1) }.to raise_error(RuntimeImages::WorkerCache::EngineTimeout)
  end

  it "raises EngineError with the engine's last line when a pull fails" do
    stub_runner(capture(success: false, stderr: "x\nunauthorized\n"))
    expect { engine.pull("host/r@sha256:a", timeout: 1) }.to raise_error(RuntimeImages::WorkerCache::EngineError, /unauthorized/)
  end

  it "scopes the pull token to a throwaway docker config" do
    stub_runner(capture)
    engine.pull("reg.example/r@sha256:a", timeout: 5, auth: { token: "tok" })
    expect(commands.last[:env]).to include("DOCKER_CONFIG")
    expect(commands.last[:network]).to eq("prepare")
  end

  it "exports through `docker save` and parses the OCI archive" do
    stub_runner(capture) do |options|
      command = options.fetch(:command)
      path = command.fetch(command.index("--output") + 1)
      digest = Digest::SHA256.hexdigest("{}")
      index = { "manifests" => [ { "digest" => "sha256:#{digest}", "platform" => { "os" => "linux", "architecture" => "amd64" } } ] }
      File.open(path, "wb") do |file|
        Gem::Package::TarWriter.new(file) do |tar|
          { "index.json" => index.to_json, "blobs/sha256/#{digest}" => "{}" }.each do |name, bytes|
            tar.add_file_simple(name, 0o644, bytes.bytesize) { |entry| entry.write(bytes) }
          end
        end
      end
    end

    expect(engine.export_oci("local:tag", platform: "linux/amd64")).to eq(manifest: "{}", blobs: {})
    expect(commands.last[:command]).to include("save", "--output", "local:tag")
  end

  it "raises EngineError when the engine cannot save the image" do
    stub_runner(capture(success: false, stderr: "no such image\n"))
    expect { engine.export_oci("local:tag", platform: "linux/amd64") }
      .to raise_error(RuntimeImages::WorkerCache::EngineError)
  end
end
