require "rails_helper"
require "rake"

RSpec.describe PluginDesiredState::Publisher do
  class RecordingPluginManifestStorage
    attr_reader :writes

    def initialize
      @objects = {}
      @writes = []
    end

    def upload(key, io, **)
      @writes << key
      @objects[key] = io.read
    end

    def download(key) = @objects.fetch(key)
  end

  let(:service) { RecordingPluginManifestStorage.new }
  let(:body) { "archive" }
  let(:digest) { Digest::SHA256.hexdigest(body) }
  let(:version) { "2.0.0" }
  let!(:release) do
    PluginRelease.create!(name: "weather", version:, content_digest: digest,
      source: "upload", trust_label: "unsigned_local", size_bytes: body.bytesize)
  end

  before do
    allow(described_class).to receive(:publish!)
    PluginArtifacts.store!(release, StringIO.new(body))
    PluginInstallation.create!(plugin_name: "weather", plugin_release: release, roles: %w[web worker], fleet_quarantined: true)
    allow(described_class).to receive(:publish!).and_call_original
  end

  it "increments the revision and publishes a signed manifest last" do
    hide_const("ActiveStorage::Service::DiskService")
    first = JSON.parse(described_class.publish!(service:))
    second = JSON.parse(described_class.publish!(service:))

    expect(second.fetch("revision")).to eq(first.fetch("revision") + 1)
    expect(second.fetch("plugins").sole).to include(
      "name" => "weather", "version" => "2.0.0", "digest" => digest, "size" => body.bytesize,
      "roles" => %w[web worker], "fleet_quarantined" => true
    )
    expect(service.writes.last(2)).to eq([
      PluginDesiredState::Publisher::SIGNATURE_KEY,
      PluginDesiredState::Publisher::MANIFEST_KEY
    ])
  end

  context "with non-ASCII manifest data" do
    let(:version) { "2.0.0-bêta" }

    it "recognizes identical signed manifest bytes returned as binary by storage" do
      manifest = described_class.publish!(service:)
      revision = JSON.parse(manifest).fetch("revision")
      service.upload(described_class::MANIFEST_KEY, StringIO.new(manifest.b))

      expect(described_class.new(service:).publication_status(revision)).to eq("published")
      expect(described_class.publish!(service:, if_needed: true)).to eq(manifest)
    end
  end

  it "recovers revision zero once and repairs a missing signature on disk" do
    tasks = Rake.with_application { load Rails.root.join("lib/tasks/plugin_manifest.rake") }
    task = tasks["plugin_desired_state:publish"]
    Dir.mktmpdir do |root|
      disk = ActiveStorage::Service::DiskService.new(root:)
      allow(ActiveStorage::Blob).to receive(:service).and_return(disk)
      expect(PluginDesiredState.current.revision).to eq(0)
      expect { task.execute }.to output(/revision 1/).to_stdout
      manifest = disk.download(described_class::MANIFEST_KEY)
      expect(JSON.parse(manifest).fetch("plugins").sole.fetch("name")).to eq("weather")
      expect { task.execute }.to output(/revision 1/).to_stdout
      disk.delete(described_class::SIGNATURE_KEY)
      expect { task.execute }.to output(/revision 2/).to_stdout
      expect(disk.exist?(described_class::SIGNATURE_KEY)).to be(true)
      expect(Dir.glob("#{root}/**/*.tmp-*")).to be_empty
    end
  end

  it "lets a newer publication supersede a queued retry" do
    allow(ActiveStorage::Blob).to receive(:service).and_return(service)
    allow(service).to receive(:upload).and_raise(IOError)
    expect { release.update!(trust_label: "verified") }.to have_enqueued_job(PublishPluginDesiredStateJob)
    expect(PluginDesiredState.current.revision).to eq(0)

    allow(service).to receive(:upload).and_call_original
    PluginInstallation.find_by!(plugin_name: "weather").update!(roles: %w[worker])
    PublishPluginDesiredStateJob.perform_now
    expect(PluginDesiredState.current.revision).to eq(1)
    expect(JSON.parse(service.download(described_class::MANIFEST_KEY)).fetch("plugins").sole.fetch("roles")).to eq(%w[worker])
  end

  it "excludes bundled and disabled releases while retaining enabled external ones" do
    bundled = PluginRelease.create!(name: "core_thing", version: "1.0.0", content_digest: "c" * 64,
      source: "bundled", trust_label: "official", size_bytes: 0)
    PluginInstallation.create!(plugin_name: "core_thing", plugin_release: bundled)

    names = JSON.parse(described_class.publish!(service:)).fetch("plugins").map { |plugin| plugin.fetch("name") }

    expect(names).to eq(%w[weather])
  end

  it "produces a signature that verifies and rejects tampering" do
    manifest = described_class.publish!(service:)
    signature = Base64.strict_decode64(service.download(described_class::SIGNATURE_KEY))
    verify_key = Ed25519::VerifyKey.new(Base64.strict_decode64(PluginDesiredState::SigningKey.current.public_key))

    expect { verify_key.verify(signature, manifest) }.not_to raise_error
    expect { verify_key.verify(signature, "#{manifest} ") }.to raise_error(Ed25519::VerifyError)
  end
end
