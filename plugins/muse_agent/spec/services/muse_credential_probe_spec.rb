require "rails_helper"
require_relative "../support/muse_spec_support"

RSpec.describe MuseCredentialProbe do
  include MuseSpecSupport

  before do
    muse_plugin.update!(enabled: true)
  end

  let_it_be(:user) { Factories.user(muse_api_key: "muse-secret") }

  it "is registered as the Muse credential probe" do
    expect(CredentialProbe.probe_handler_for("muse_api_key")).to eq(described_class)
  end

  it "reports a missing Muse key without spawning a process" do
    user.update!(muse_api_key: nil)
    stub_muse_processes { raise "Missing credentials must prevent Muse execution" }

    result = CredentialProbe.call(user: user, credential: "muse_api_key")

    expect(result.ok).to be false
    expect(result.message).to eq("Muse API key is not configured.")
  end

  it "runs Muse with the stored key on stdin, not argv" do
    captured = nil
    stub_muse_processes do |kwargs|
      captured = kwargs
      process_result
    end

    result = CredentialProbe.call(user: user, credential: "muse_api_key")

    expect(result.ok).to be true
    expect(result.message).to eq("Muse API key is valid.")
    expect(captured[:command].first(2)).to eq(%w[muse exec])
    expect(captured[:command]).to include("--json", "--api-key-stdin", "Reply with OK.")
    expect(flag_value(captured[:command], "--provider")).to eq("meta")
    expect(captured[:stdin_data]).to eq("muse-secret")
    expect(captured[:command].join(" ")).not_to include("muse-secret")
    expect(captured[:timeout]).to eq(CredentialProbe::TIMEOUT_SECONDS)
  end

  it "keeps the launcher pinned so the scrubbed env cannot re-enable its update check" do
    captured = nil
    stub_muse_processes do |kwargs|
      captured = kwargs
      process_result
    end

    CredentialProbe.call(user: user, credential: "muse_api_key")

    expect(captured[:env]).to include("MUSE_NO_AUTO_UPDATE" => "1")
  end

  it "redacts failed CLI output through the plugin secret extractor" do
    stub_muse_processes do |kwargs|
      kwargs[:on_output_chunk].call("authentication failed for muse-secret\n")
      process_result(exit_status: 1)
    end

    result = CredentialProbe.call(user: user, credential: "muse_api_key")

    expect(result.ok).to be false
    expect(result.message).to include("authentication failed for [redacted]")
    expect(result.message).not_to include("muse-secret")
  end
end
