require "rails_helper"
require "active_storage/service/s3_service"

RSpec.describe PluginInstaller do
  it "rechecks the reviewed revision after locking a change" do
    actor = Factories.user(admin: true)
    change = PluginChange.create!(action: "remove", plugin_name: "weather", staged_by: actor, status: "pending")
    reviewed_at = change.updated_at
    PluginChange.find(change.id).touch(time: reviewed_at + 1.second)

    expect { described_class.new(actor:).confirm!(change, expected_updated_at: reviewed_at) }
      .to raise_error(PluginInstaller::StaleChange)
    expect(change.reload.status).to eq("pending")
  end

  it "stages an archive and publishes the signed selection through S3 on confirmation" do
    client = Aws::S3::Client.new(stub_responses: true, region: "us-east-1")
    service = ActiveStorage::Service::S3Service.new(bucket: "test-plugins", client:)
    service.name = "test_s3"
    allow(ActiveStorage::Blob).to receive(:service).and_return(service)
    allow(ActiveStorage::Blob.services).to receive(:fetch).and_call_original
    allow(ActiveStorage::Blob.services).to receive(:fetch).with("test_s3").and_return(service)
    validation = Syrus::PluginPackage::Validator::Result.new(valid: true, errors: [],
      manifest: { "name" => "weather", "version" => "1.0.0" })
    allow_any_instance_of(Syrus::PluginPackage::Validator).to receive(:call).and_return(validation)
    installer = described_class.new(actor: Factories.user(admin: true))
    hide_const("ActiveStorage::Service::DiskService")

    change = installer.stage_archive!(StringIO.new("package"))
    expect(installer.confirm!(change).status).to eq("confirmed")

    puts_to_s3 = client.api_requests.filter_map { |request| request[:params] if request[:operation_name] == :put_object }
    expect(puts_to_s3.map { |params| params[:key] }).to eq([
      PluginArtifacts.key(Digest::SHA256.hexdigest("package")),
      "plugins/desired/manifest.json.sig", "plugins/desired/manifest.json"
    ])
    manifest = puts_to_s3.last.fetch(:body).string
    expect(JSON.parse(manifest).fetch("plugins").sole).to include("name" => "weather")
    expect(puts_to_s3.second.fetch(:body).string).to eq(Base64.strict_encode64(PluginDesiredState::SigningKey.current.sign(manifest)))
  end

  it "preserves verified trust when an existing archive is staged again" do
    admin = Factories.user(admin: true)
    release = PluginRelease.create!(name: "weather", version: "1.2.3", content_digest: Digest::SHA256.hexdigest("package"),
      source: "upload", trust_label: "verified", size_bytes: 7, uploaded_by: admin, signature: "signature",
      publisher_key_fingerprint: "a" * 64)
    release.archive.attach(io: StringIO.new("package"), filename: "weather.archive", content_type: "application/octet-stream")
    manifest = { "name" => "weather", "version" => "1.2.3", "routes" => [ "/weather" ] }
    validation = Syrus::PluginPackage::Validator::Result.new(valid: true, errors: [], manifest:)
    verification = Syrus::PluginPackage::Verifier::Result.new(valid: true, trust_label: "verified", fingerprint: "a" * 64, errors: [])
    allow_any_instance_of(Syrus::PluginPackage::Validator).to receive(:call).and_return(validation)
    allow_any_instance_of(Syrus::PluginPackage::Verifier).to receive(:call).and_return(verification)
    original_blob = release.archive.blob

    described_class.new(actor: admin).stage_archive!(StringIO.new("package"), signature: "signature")

    expect(release.reload.trust_label).to eq("verified")
    expect(release.archive.blob).to eq(original_blob)
  end

  it "stages a stored previous release with its recorded capability manifest" do
    admin = Factories.user(admin: true)
    release = PluginRelease.create!(name: "weather", version: "1.0.0", content_digest: "a" * 64,
      source: "bundled", trust_label: "official", size_bytes: 0)
    PluginChange.create!(plugin_name: "weather", action: "install", plugin_release: release,
      capability_manifest: { "routes" => [ "/weather" ] }, status: "confirmed", staged_by: admin,
      confirmed_by: admin, confirmed_at: Time.current)
    PluginChange.create!(plugin_name: "weather", action: "update", plugin_release: release,
      capability_manifest: {}, status: "superseded", staged_by: admin)

    change = described_class.new(actor: admin).stage_release!("weather", version: "1.0.0")

    expect(change).to have_attributes(plugin_release: release, capability_manifest: { "routes" => [ "/weather" ] })
  end

  def signed_package(prefix)
    allow(SsrfGuard).to receive(:safe_host?).and_return(true)
    registry = PluginRegistry.ensure_environment!("https://partners.example.test")
    key = Ed25519::SigningKey.generate
    public_key = key.verify_key.to_bytes
    fingerprint = Digest::SHA256.hexdigest(public_key)
    digest = Digest::SHA256.hexdigest("package")
    signature = JSON.generate(
      algorithm: "ed25519", digest: digest, public_key: Base64.strict_encode64(public_key),
      fingerprint: fingerprint, signature: Base64.strict_encode64(key.sign(digest))
    )
    trust_store = Syrus::PluginPackage::TrustStore.new(
      "publishers" => [ { "prefix" => prefix, "label" => "verified", "fingerprint" => fingerprint } ]
    )
    PluginRegistryPackageFetcher::Package.new(archive: StringIO.new("package"), signature: signature,
      name: "weather", version: "2.0.0", registry:, trust_store:)
  end

  it "fetches an unstored registry release through package validation and staging" do
    admin = Factories.user(admin: true)
    fetcher = PluginRegistryPackageFetcher.new
    package = signed_package("weather")
    registry = package.registry
    fingerprint = JSON.parse(package.signature).fetch("fingerprint")
    allow(fetcher).to receive(:fetch).with(name: "weather", version: "2.0.0").and_return(package)
    manifest = { "name" => "weather", "version" => "2.0.0", "routes" => [ "/weather" ] }
    validation = Syrus::PluginPackage::Validator::Result.new(valid: true, errors: [], manifest:)
    allow_any_instance_of(Syrus::PluginPackage::Validator).to receive(:call).and_return(validation)

    change = described_class.new(actor: admin, registry_fetcher: fetcher).stage_release!("weather", version: "2.0.0")

    expect(change.plugin_release).to have_attributes(name: "weather", version: "2.0.0", source: "registry",
      trust_label: "verified", publisher_key_fingerprint: fingerprint, plugin_registry: registry)
    expect(change.plugin_release.archive.download).to eq("package")
    expect(registry).to be_read_only
    expect(change.capability_manifest).to eq("routes" => [ "/weather" ])
  end

  it "rejects a registry package whose validated identity differs from the index" do
    admin = Factories.user(admin: true)
    fetcher = PluginRegistryPackageFetcher.new
    # A valid signature for the manifest isolates the index identity check.
    package = signed_package("other")
    allow(fetcher).to receive(:fetch).and_return(package)
    validation = Syrus::PluginPackage::Validator::Result.new(valid: true, errors: [],
      manifest: { "name" => "other", "version" => "2.0.0" })
    allow_any_instance_of(Syrus::PluginPackage::Validator).to receive(:call).and_return(validation)

    expect { described_class.new(actor: admin, registry_fetcher: fetcher).stage_release!("weather", version: "2.0.0") }
      .to raise_error(described_class::Error)
    expect(PluginRelease).not_to exist(name: "other")
  end

  it "applies canonical preference and explicit selection to stored registry collisions" do
    admin = Factories.user(admin: true)
    allow(SsrfGuard).to receive(:safe_host?).and_return(true)
    canonical = PluginRegistry.ensure_canonical!
    partner = PluginRegistry.create!(name: "partner", url: "https://partner.example.test")
    canonical_release = PluginRelease.create!(name: "acme_weather", version: "1.0.0", content_digest: "a" * 64,
      source: "registry", trust_label: "official", size_bytes: 1, plugin_registry: canonical)
    partner_release = PluginRelease.create!(name: "acme_weather", version: "1.0.0", content_digest: "b" * 64,
      source: "registry", trust_label: "verified", size_bytes: 1, plugin_registry: partner)
    allow(Syrus::PluginPackage::TrustStore).to receive(:for_release)
      .and_return(Syrus::PluginPackage::TrustStore.new({}))

    preferred = described_class.new(actor: admin).stage_release!("acme_weather", version: "1.0.0")
    explicit = described_class.new(actor: admin).stage_release!("acme_weather", version: "1.0.0", registry: "partner")

    expect(preferred.plugin_release).to eq(canonical_release)
    expect(explicit.plugin_release).to eq(partner_release)
  end

  it "requires explicit selection for stored non-canonical registry collisions" do
    admin = Factories.user(admin: true)
    allow(SsrfGuard).to receive(:safe_host?).and_return(true)
    %w[first second].each_with_index do |name, index|
      registry = PluginRegistry.create!(name:, url: "https://#{name}.example.test")
      PluginRelease.create!(name: "acme_weather", version: "1.0.0", content_digest: index.to_s * 64,
        source: "registry", trust_label: "verified", size_bytes: 1, plugin_registry: registry)
    end

    expect { described_class.new(actor: admin).stage_release!("acme_weather", version: "1.0.0") }
      .to raise_error(described_class::AmbiguousRelease) { |error|
        expect(error.registries).to match_array(%w[first second])
      }
  end

  # Without a version, staging picks the newest stored release. Naming a
  # registry narrows the candidates and must not change that.
  it "stages the newest stored release of a named registry when no version is given" do
    admin = Factories.user(admin: true)
    allow(SsrfGuard).to receive(:safe_host?).and_return(true)
    partner = PluginRegistry.create!(name: "partner", url: "https://partner.example.test")
    %w[1.0.0 2.0.0 1.5.0].each_with_index do |version, index|
      PluginRelease.create!(name: "acme_weather", version:, content_digest: index.to_s * 64,
        source: "registry", trust_label: "verified", size_bytes: 1, plugin_registry: partner)
    end
    allow(Syrus::PluginPackage::TrustStore).to receive(:for_release)
      .and_return(Syrus::PluginPackage::TrustStore.new({}))

    named = described_class.new(actor: admin).stage_release!("acme_weather", registry: "partner")
    unnamed = described_class.new(actor: admin).stage_release!("acme_weather")

    expect(named.plugin_release.version).to eq("2.0.0")
    expect(unnamed.plugin_release.version).to eq("2.0.0")
  end
end
