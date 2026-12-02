require "rails_helper"
require "tmpdir"

RSpec.describe BuildCache::XcodeCompilerCas::Provider do
  let(:identity) do
    BuildCache::XcodeCompilerCas::Identity.new(
      tenant_key: "tenant", repository_key: "repo",
      toolchain: {
        xcode_version: "26.1", xcode_build: "17B55", swift_driver: "6.2.1",
        swift_frontend: "6.2.1", clang: "17", clang_cache: "1", cas_plugin: "17B55",
        sdk: "macosx26.1", sdk_build: "25B1", architecture: "arm64", deployment_target: "15.0"
      }
    )
  end

  it "injects only host-local native Xcode cache settings when opted in" do
    Dir.mktmpdir do |dir|
      result = described_class.new(root: File.join(dir, "cache", "xcode")).resolve(enabled: true, identity: identity)

      expect(result).to be_available
      expect(result.path.to_s).to end_with(identity.relative_path)
      expect(result.environment).to include(
        "COMPILATION_CACHE_ENABLE_CACHING" => "YES",
        "COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS" => "YES",
        "COMPILATION_CACHE_CAS_PATH" => result.path.to_s
      )
      expect(result.environment.keys).not_to include(*described_class::FORBIDDEN_REMOTE_KEYS)
    end
  end

  it "is opt-in and fails open when setup is unsafe" do
    expect(described_class.new(root: "/tmp").resolve(enabled: true, identity: identity)).not_to be_available
    expect(described_class.new(root: "/tmp/cache/xcode").resolve(enabled: false, identity: identity)).not_to be_available
  end
end
