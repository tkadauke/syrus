require "rails_helper"
require "support/synthetic_runtime_image_provider"

RSpec.describe RuntimeImages::Verifications::SupplyChainScanner do
  let(:image) { RuntimeImage.new(digest: "sha256:#{"a" * 64}") }
  let(:built_images) { RuntimeImages::BuiltImages.new }
  let(:runner) { double("runner") }
  let(:scanner) { described_class.new(built_images: built_images, runner: runner) }

  it "generates an SBOM and a package-and-layer report with reproducible scanner identity" do
    allow(built_images).to receive(:acquire_for_verification).with(image).and_yield("registry/image@sha256:digest")
    commands = []
    allow(runner).to receive(:call) do |argv|
      commands << argv
      payload = if argv.include?("version")
        { "Version" => "0.76.2", "VulnerabilityDB" => { "UpdatedAt" => "2026-11-26T12:00:00Z" } }
      elsif argv.include?("cyclonedx")
        { "bomFormat" => "CycloneDX" }
      else
        { "Results" => [] }
      end
      [ JSON.generate(payload), 0 ]
    end

    scan = scanner.call(image)

    expect(scan).to have_attributes(scanner_name: "trivy", scanner_version: "0.76.2",
                                    database_version: "2026-11-26T12:00:00Z")
    expect(commands).to include(a_collection_including("--scanners", "vuln", "--list-all-pkgs", "registry/image@sha256:digest"))
  end

  it "fails closed when the database identity is absent" do
    allow(built_images).to receive(:acquire_for_verification).with(image).and_yield("image")
    allow(runner).to receive(:call).and_return([ JSON.generate("Version" => "0.76.2"), 0 ])

    expect { scanner.call(image) }.to raise_error(described_class::DatabaseUnavailable) do |error|
      expect(error).to be_a(RuntimeImages::ProviderError)
    end
    expect { scanner.current_database_version }.to raise_error(described_class::DatabaseUnavailable)
  end

  # Regression: the scheduled sweep can run on a worker whose local Trivy
  # cache has never performed an image scan.
  it "downloads the vulnerability database before reading its current revision" do
    database_downloaded = false
    commands = []
    allow(runner).to receive(:call) do |argv|
      commands << argv
      if argv.include?("--download-db-only")
        database_downloaded = true
        [ "", 0 ]
      else
        identity = { "Version" => "0.76.2" }
        identity["VulnerabilityDB"] = { "UpdatedAt" => "2026-12-03T00:00:00Z" } if database_downloaded
        [ JSON.generate(identity), 0 ]
      end
    end

    expect(scanner.current_database_version).to eq("2026-12-03T00:00:00Z")
    expect(commands).to include(
      a_collection_including("trivy", "image", "--quiet", "--download-db-only"),
      a_collection_including("trivy", "version", "--format", "json")
    )
  end

  it "fails closed when the vulnerability database download fails" do
    allow(runner).to receive(:call).and_return([ { "VulnerabilityDB" => { "UpdatedAt" => "available" } }.to_json, 0 ])
    allow(runner).to receive(:call).with(a_collection_including("--download-db-only")).and_return([ "", 1 ])

    expect { scanner.current_database_version }.to raise_error(RuntimeImages::ProviderError)
  end

  it "scans an unverified image through the digest-validating acquisition boundary" do
    provider = SyntheticRuntimeImageProvider.new(key: "scanner-boundary")
    RuntimeImages::Providers.register(provider)
    namespace = RuntimeImageNamespace.create!(name: "scanner/boundary", owner_kind: "repository", owner_ref: "1", provider_key: provider.key)
    service = RuntimeImages::Service.new(provider: provider)
    candidate = service.publish(namespace: namespace, source_kind: "dockerfile", source_ref: "revision", platform: "linux/amd64",
                                payload: "image", verification_state: "unverified")
    engine = Class.new(RuntimeImages::WorkerCache::Engine) do
      def pull(reference, timeout:, auth: nil)
        raise "scanner pull received credentials from a provider without a pull grant" unless auth.nil?

        @reference = reference
      end

      def digests(reference) = reference == @reference ? [ reference.split("@").last ] : []
      def size_bytes(_reference) = 10
    end.new
    cache = RuntimeImages::WorkerCache.new(engine: engine, service: service, hostname: "scanner-worker")
    images = RuntimeImages::BuiltImages.new(service: service, engine: engine, cache: cache, provider_key: provider.key)
    real_scanner = described_class.new(built_images: images, runner: runner)
    allow(runner).to receive(:call) do |argv|
      payload = if argv.include?("version")
        { "Version" => "0.76.2", "VulnerabilityDB" => { "UpdatedAt" => "2026-11-26T12:00:00Z" } }
      elsif argv.include?("cyclonedx")
        { "bomFormat" => "CycloneDX" }
      else
        { "Results" => [] }
      end
      [ JSON.generate(payload), 0 ]
    end

    expect { images.acquire(candidate) }.to raise_error(RuntimeImages::NotPullable)
    expect(real_scanner.call(candidate).report).to eq("Results" => [])
    expect(engine.digests(candidate.locator)).to contain_exactly(candidate.digest)
  ensure
    RuntimeImages::Providers.unregister("scanner-boundary")
  end
end
