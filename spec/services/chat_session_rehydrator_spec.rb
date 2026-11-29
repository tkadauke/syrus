require "rails_helper"

RSpec.describe ChatSessionRehydrator do
  describe ".for" do
    before do
      PluginRecord.find_or_create_by!(name: "muse_agent").update!(enabled: true, default_enabled: false, disableable: true)
    end

    it "returns the Claude rehydrator class for 'claude'" do
      expect(described_class.for("claude")).to eq(ChatSessionRehydrator::Claude)
    end

    it "returns the Codex rehydrator class for 'codex'" do
      expect(described_class.for("codex")).to eq(ChatSessionRehydrator::Codex)
    end

    it "returns the Muse rehydrator class for 'muse'" do
      expect(described_class.for("muse")).to eq(ChatSessionRehydrator::Muse)
    end

    it "returns the Antigravity rehydrator class for 'agy'" do
      expect(described_class.for("agy")).to eq(ChatSessionRehydrator::Agy)
    end

    it "returns nil for an unknown provider" do
      expect(described_class.for("oracle")).to be_nil
    end

    it "accepts symbol-coercible values" do
      expect(described_class.for("claude")).to eq(ChatSessionRehydrator::Claude)
    end

    it "uses providers registered at runtime" do
      rehydrator = Class.new

      # The registry is process-global; tear the registration down so
      # "oracle" stays unknown for every example that runs after this one.
      teardown = described_class.register("oracle", rehydrator)

      begin
        expect(described_class.for("oracle")).to eq(rehydrator)
      ensure
        teardown.call
      end
    end
  end
end
