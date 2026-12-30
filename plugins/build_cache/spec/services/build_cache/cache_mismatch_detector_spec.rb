require "rails_helper"
require_relative "../../support/sccache_helpers"

RSpec.describe BuildCache::CacheMismatchDetector do
  include SccacheHelpers

  let(:job) { Factories.job }
  let(:workflow) { job.workflows.first }
  let(:step) { workflow.steps.first }

  before do
    install_sccache
  end

  let(:warnings) { WorkflowWarning.where(workflow: workflow, kind: "sccache_config_mismatch") }

  describe ".check!" do
    it "files a warning when SCCACHE_BUCKET is configured but the cache reports local disk" do
      expect {
        described_class.check!(
          workflow: workflow, step: step,
          env: { "PATH" => ENV.fetch("PATH"), "SCCACHE_BUCKET" => "syrus-build-cache", "SCCACHE_SERVER_PORT" => "20042" },
          stats: { "cache_location" => "Local disk: \"/home/rails/.cache/sccache\"" }
        )
      }.to change(warnings, :count).by(1)

      warning = warnings.sole
      expect(warning.kind).to eq("sccache_config_mismatch")
      expect(warning.title).to match(/local-disk cache/i)
    end

    it "attempts a daemon self-heal restart and records the outcome as evidence" do
      described_class.check!(
        workflow: workflow, step: step,
        env: { "PATH" => ENV.fetch("PATH"), "SCCACHE_BUCKET" => "syrus-build-cache", "SCCACHE_SERVER_PORT" => "20042" },
        stats: { "cache_location" => "Local disk: \"/home/rails/.cache/sccache\"" }
      )

      warning = warnings.sole
      expect(warning.evidence["self_heal_restarted_daemon"]).to eq(true)
      expect(stop_log).to exist
      expect(stop_log.readlines(chomp: true)).to include("20042 syrus-build-cache")
      expect(warning.evidence["sccache_server_port"]).to eq("20042")
      expect(warning.suggested_prompt).to match(/already sent that daemon a --stop-server/)
    end

    it "notes an unsuccessful self-heal attempt in the suggested prompt" do
      install_sccache(status: 1)

      described_class.check!(
        workflow: workflow, step: step,
        env: { "PATH" => ENV.fetch("PATH"), "SCCACHE_BUCKET" => "syrus-build-cache" },
        stats: { "cache_location" => "Local disk: \"/home/rails/.cache/sccache\"" }
      )

      warning = warnings.sole
      expect(warning.evidence["self_heal_restarted_daemon"]).to eq(false)
      expect(warning.suggested_prompt).to match(/did not report.*success/)
    end

    it "does not warn about local disk when SCCACHE_BUCKET was not forwarded" do
      expect {
        described_class.check!(
          workflow: workflow, step: step,
          env: { "PATH" => ENV.fetch("PATH") },
          stats: { "cache_location" => "Local disk: \"/home/rails/.cache/sccache\"" }
        )
      }.not_to change(warnings, :count)
      expect(stop_log).not_to exist
    end

    it "does not warn when the cache location is the shared backend" do
      expect {
        described_class.check!(
          workflow: workflow, step: step,
          env: { "PATH" => ENV.fetch("PATH"), "SCCACHE_BUCKET" => "syrus-build-cache" },
          stats: { "cache_location" => "S3, bucket: syrus-build-cache" }
        )
      }.not_to change(warnings, :count)
      expect(stop_log).not_to exist
    end

    it "files a warning when SCCACHE_BASEDIRS was forwarded but stats report an empty basedirs list" do
      expect {
        described_class.check!(
          workflow: workflow, step: step,
          env: { "PATH" => ENV.fetch("PATH"), "SCCACHE_BASEDIRS" => "/syrus-home/.syrus/workflows/1" },
          stats: { "basedirs" => [] }
        )
      }.to change(warnings, :count).by(1)

      warning = warnings.sole
      expect(warning.kind).to eq("sccache_config_mismatch")
      expect(warning.title).to match(/basedirs/i)
      expect(warning.evidence["self_heal_restarted_daemon"]).to eq(true)
    end

    it "does not warn about basedirs when SCCACHE_BASEDIRS was not forwarded" do
      expect {
        described_class.check!(workflow: workflow, step: step, env: { "PATH" => ENV.fetch("PATH") }, stats: { "basedirs" => [] })
      }.not_to change(warnings, :count)
      expect(stop_log).not_to exist
    end

    it "does not warn when basedirs were actually applied" do
      expect {
        described_class.check!(
          workflow: workflow, step: step,
          env: { "PATH" => ENV.fetch("PATH"), "SCCACHE_BASEDIRS" => "/syrus-home/.syrus/workflows/1" },
          stats: { "basedirs" => [ "/syrus-home/.syrus/workflows/1" ] }
        )
      }.not_to change(warnings, :count)
      expect(stop_log).not_to exist
    end

    it "never raises, even on malformed stats" do
      expect {
        described_class.check!(
          workflow: workflow, step: step,
          env: { "PATH" => ENV.fetch("PATH"), "SCCACHE_BUCKET" => "x", "SCCACHE_BASEDIRS" => "/y" },
          stats: "not a hash"
        )
      }.not_to raise_error
    end

    it "never raises when the self-heal restart itself blows up" do
      # The restarter absorbs subprocess errors itself. Inject an unexpected
      # exception here to exercise the detector’s independent safety net.
      allow(BuildCache::DaemonRestarter).to receive(:restart!).and_raise(StandardError, "boom")

      expect {
        described_class.check!(
          workflow: workflow, step: step,
          env: { "PATH" => ENV.fetch("PATH"), "SCCACHE_BUCKET" => "syrus-build-cache" },
          stats: { "cache_location" => "Local disk: \"/home/rails/.cache/sccache\"" }
        )
      }.not_to raise_error
    end
  end
end
