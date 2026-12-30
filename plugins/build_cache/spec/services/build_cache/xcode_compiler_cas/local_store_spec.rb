require "rails_helper"
require "tmpdir"

RSpec.describe BuildCache::XcodeCompilerCas::LocalStore do
  it "bounds retention and size without deleting an active namespace" do
    Dir.mktmpdir do |dir|
      root = Pathname(dir).join("cache", "xcode")
      stale = root.join("trust-a", "toolchain-a", "generation-a")
      active = root.join("trust-a", "toolchain-b", "generation-b")
      [ stale, active ].each { |path| path.mkpath; path.join("data").write("x" * 20) }
      active.join(".syrus-active-1").write("")
      old = 30.days.ago.to_time
      File.utime(old, old, stale)
      File.utime(old, old, active)

      result = described_class.new(root: root, retention_days: 7, max_bytes: 1).prune!

      expect(result).to include("removed_namespaces" => 1, "bytes_freed" => 20)
      expect(stale).not_to exist
      expect(active).to exist
    end
  end

  it "requires a reason and emits an audit payload for clears" do
    Dir.mktmpdir do |dir|
      root = Pathname(dir).join("cache", "xcode")
      root.join("trust-a", "toolchain-a", "generation-a").mkpath
      payload = nil
      store = described_class.new(root: root, retention_days: 7, max_bytes: 100)

      expect { store.clear!(reason: "", audit: ->(value) { payload = value }) }.to raise_error(ArgumentError)
      expect(payload).to be_nil
      store.clear!(reason: "toolchain corruption", audit: ->(value) { payload = value })
      expect(payload).to include("reason" => "toolchain corruption", "removed_namespaces" => 1)
    end
  end
end
