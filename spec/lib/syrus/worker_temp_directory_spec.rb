require "rails_helper"
require "syrus/worker_temp_directory"

RSpec.describe Syrus::WorkerTempDirectory do
  around do |example|
    Dir.mktmpdir { |dir| @dir = dir; example.run }
  end

  let(:data_root) { File.join(@dir, "data") }

  # Regression: workers left TMPDIR unset, so an agent's toolchain build
  # filled the node's root filesystem through /tmp and the node evicted it.
  it "points a worker's TMPDIR at its own directory on the data root" do
    env = { "SYRUS_ROLE" => "worker", "SYRUS_DATA_ROOT" => data_root, "HOSTNAME" => "worker-a" }

    described_class.apply!(env: env)

    expect(env["TMPDIR"]).to eq(File.join(data_root, "tmp", "worker-a"))
    expect(File).to be_directory(env["TMPDIR"])
  end

  it "removes directories left by pods that are gone and keeps recent ones" do
    stale = File.join(data_root, "tmp", "worker-gone")
    live = File.join(data_root, "tmp", "worker-b")
    FileUtils.mkdir_p([ stale, live ])
    old = Time.now - (described_class::STALE_AFTER + 60)
    File.utime(old, old, stale)

    described_class.apply!(env: { "SYRUS_ROLE" => "worker", "SYRUS_DATA_ROOT" => data_root, "HOSTNAME" => "worker-a" })

    expect(File).not_to exist(stale)
    expect(File).to be_directory(live)
  end

  it "keeps an explicit TMPDIR" do
    env = { "SYRUS_ROLE" => "worker", "SYRUS_DATA_ROOT" => data_root, "TMPDIR" => "/custom/tmp" }

    described_class.apply!(env: env)

    expect(env["TMPDIR"]).to eq("/custom/tmp")
    expect(File).not_to exist(File.join(data_root, "tmp"))
  end

  it "leaves web and sidecar processes alone" do
    %w[web sidecar].each do |role|
      env = { "SYRUS_ROLE" => role, "SYRUS_DATA_ROOT" => data_root }

      described_class.apply!(env: env)

      expect(env).not_to have_key("TMPDIR")
    end
  end

  it "keeps the default when the data root cannot hold the directory" do
    File.write(data_root, "not a directory")
    env = { "SYRUS_ROLE" => "worker", "SYRUS_DATA_ROOT" => data_root, "HOSTNAME" => "worker-a" }

    expect { described_class.apply!(env: env) }.to output(/Keeping the default temp directory/).to_stderr
    expect(env).not_to have_key("TMPDIR")
  end
end
