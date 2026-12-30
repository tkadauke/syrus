require "rails_helper"
require_relative "../../support/sccache_helpers"

RSpec.describe BuildCache::DaemonRestarter do
  include SccacheHelpers

  let(:env) { { "SCCACHE_SERVER_PORT" => "20042", "PATH" => ENV.fetch("PATH") } }

  describe ".restart!" do
    it "returns true when --stop-server exits successfully" do
      install_sccache

      expect(described_class.restart!(env: env)).to eq(true)
    end

    it "returns false when --stop-server exits non-zero" do
      install_sccache(status: 1)

      expect(described_class.restart!(env: env)).to eq(false)
    end

    it "returns false when the sccache binary is not on PATH" do
      env["PATH"] = @cache_dir.to_s

      expect(described_class.restart!(env: env)).to eq(false)
    end

    it "returns false and logs a warning when the call times out" do
      simulate_probe_timeout
      allow(Rails.logger).to receive(:warn).and_call_original

      expect(described_class.restart!(env: env)).to eq(false)
      expect(Rails.logger).to have_received(:warn).with(/BuildCache::DaemonRestarter/)
      expect(@probe).to have_attributes(timeout: described_class::TIMEOUT_SECONDS, kind: "runtime_probe")
    end
  end
end
