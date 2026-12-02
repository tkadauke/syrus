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


  it "generates partitions identical to the Ruby identity" do
    script = described_class.partition_script
    values = identity.toolchain
    env = {
      "syrus_xcode_tenant" => identity.tenant_key,
      "syrus_xcode_repository" => identity.repository_key,
      "syrus_xcode_version" => values.fetch("xcode_version"),
      "syrus_xcode_build" => values.fetch("xcode_build"),
      "syrus_xcode_swift_driver" => values.fetch("swift_driver"),
      "syrus_xcode_swift_frontend" => values.fetch("swift_frontend"),
      "syrus_xcode_clang" => values.fetch("clang"),
      "syrus_xcode_clang_cache" => values.fetch("clang_cache"),
      "syrus_xcode_cas_plugin" => values.fetch("cas_plugin"),
      "syrus_xcode_sdk" => values.fetch("sdk"),
      "syrus_xcode_sdk_build" => values.fetch("sdk_build"),
      "syrus_xcode_arch" => values.fetch("architecture"),
      "syrus_xcode_deployment_target" => values.fetch("deployment_target")
    }
    output, status = Open3.capture2(env, "bash", "-c", "#{script}\nprintf '%s %s' \"$syrus_xcode_trust\" \"$syrus_xcode_toolchain\"")

    expect(status).to be_success
    expect(output).to eq("#{identity.trust_partition} #{identity.toolchain_partition}")
  end
end
