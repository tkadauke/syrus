require "rails_helper"
require_relative "../../support/sccache_helpers"

RSpec.describe BuildCache::StatsCapture do
  include SccacheHelpers

  let(:env) { { "PATH" => ENV["PATH"] } }
  let(:chdir) { @cache_dir }

  describe ".capture" do
    it "returns nil when the sccache binary is not on PATH" do
      env["PATH"] = @cache_dir.to_s

      expect(described_class.capture(env: env, chdir: chdir)).to be_nil
    end

    it "returns the parsed stats hash on a clean JSON success" do
      install_sccache(stdout: '{"compile_requests": 12}')

      expect(described_class.capture(env: env, chdir: chdir)).to eq({ "compile_requests" => 12 })
    end

    it "returns nil when sccache exits non-zero" do
      install_sccache(stdout: '{"compile_requests": 12}', status: 1)

      expect(described_class.capture(env: env, chdir: chdir)).to be_nil
    end

    it "returns nil and logs a warning on unparseable output" do
      install_sccache(stdout: "not json")
      allow(Rails.logger).to receive(:warn).and_call_original

      expect(described_class.capture(env: env, chdir: chdir)).to be_nil
      expect(Rails.logger).to have_received(:warn).with(/BuildCache::StatsCapture.*JSON/)
    end

    it "returns nil and logs a warning when the call times out" do
      simulate_probe_timeout
      allow(Rails.logger).to receive(:warn).and_call_original

      expect(described_class.capture(env: env, chdir: chdir)).to be_nil
      expect(Rails.logger).to have_received(:warn).with(/BuildCache::StatsCapture/)
      expect(@probe).to have_attributes(timeout: described_class::TIMEOUT_SECONDS, kind: "runtime_probe")
    end
  end
end
