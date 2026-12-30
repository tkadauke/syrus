require "rails_helper"

RSpec.describe BuildCache::XcodeCompilerCas::Identity do
  let(:toolchain) do
    {
      xcode_version: "26.1", xcode_build: "17B55", swift_driver: "6.2.1",
      swift_frontend: "6.2.1", clang: "17.0.0", clang_cache: "1.0",
      cas_plugin: "17B55", sdk: "iphonesimulator26.1", sdk_build: "23B77",
      architecture: "arm64", deployment_target: "18.0"
    }
  end

  it "partitions by tenant, repository, and every exact toolchain field" do
    base = described_class.new(tenant_key: "tenant-a", repository_key: "repo-a", toolchain: toolchain)

    expect(described_class.new(tenant_key: "tenant-b", repository_key: "repo-a", toolchain: toolchain).trust_partition).not_to eq(base.trust_partition)
    expect(described_class.new(tenant_key: "tenant-a", repository_key: "repo-b", toolchain: toolchain).trust_partition).not_to eq(base.trust_partition)
    toolchain.each_key do |key|
      changed = toolchain.merge(key => "different")
      expect(described_class.new(tenant_key: "tenant-a", repository_key: "repo-a", toolchain: changed).toolchain_partition).not_to eq(base.toolchain_partition)
    end
  end

  it "refuses an incomplete identity instead of sharing an ambiguous cache" do
    toolchain.each_key do |field|
      expect {
        described_class.new(tenant_key: "tenant", repository_key: "repo", toolchain: toolchain.except(field))
      }.to raise_error(ArgumentError), "accepted an identity missing #{field}"
    end
  end
end
