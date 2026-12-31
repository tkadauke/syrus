require "rails_helper"
require_relative "../support/codex_process"

RSpec.describe CodexCredentialProbe do
  include CodexProcess

  let(:user) do
    Factories.user(
      github_token: "ghp_secret",
      codex_api_key: "sk-codex-secret",
      codex_auth_mode: "api_key"
    )
  end

  it "is registered as the handler for Codex credentials" do
    expect(CredentialProbe.probe_handler_for("codex_api_key")).to eq(described_class)
    expect(CredentialProbe.probe_handler_for("codex_auth_json")).to eq(described_class)
  end

  # Regression: the probe pinned the same retired default as every Run, so a
  # credential test failed for a model reason, not a credential one.
  it "names no model in the probe config unless the operator configured one" do
    original = ENV.delete("SYRUS_CODEX_MODEL")
    config = nil
    stub_codex_process do |request|
      config = File.read(File.join(request.env.fetch("CODEX_HOME"), "config.toml"))
    end

    expect(CredentialProbe.call(user: user, credential: "codex_api_key").ok).to be true
    expect(config).to include("cli_auth_credentials_store")
    expect(config).not_to match(/^model = /)

    ENV["SYRUS_CODEX_MODEL"] = "gpt-6.2-sol"
    expect(CredentialProbe.call(user: user, credential: "codex_api_key").ok).to be true
    expect(config).to include(%(model = "gpt-6.2-sol"))
  ensure
    ENV["SYRUS_CODEX_MODEL"] = original
  end

  it "rejects Codex API key tests when Codex is in ChatGPT auth mode" do
    user.update!(codex_auth_mode: "chatgpt_login", codex_auth_json: Factories.codex_auth_json)

    result = CredentialProbe.call(user: user, credential: "codex_api_key")

    expect(result.ok).to be false
    expect(result.message).to eq("Codex is set to ChatGPT auth.json mode.")
  end

  it "runs a Codex CLI probe with the stored API key" do
    captured = nil
    stub_codex_process { |request| captured = request }

    result = CredentialProbe.call(user: user, credential: "codex_api_key")

    expect(result.ok).to be true
    expect(result.message).to eq("Codex credentials are valid.")
    expect(captured.env).to include("CODEX_API_KEY" => "sk-codex-secret")
    expect(captured.command).to include("codex", "exec", "--json")
  end

  describe "codex_auth_json credential" do
    let_it_be(:auth_json) { Factories.codex_auth_json(access_token: "access-test") }
    let(:user) do
      Factories.user(codex_auth_mode: "chatgpt_login", codex_auth_json: auth_json)
    end

    it "rejects codex_auth_json tests when Codex is in API key mode" do
      user.update!(codex_auth_mode: "api_key", codex_api_key: "sk-test", codex_auth_json: auth_json)

      result = CredentialProbe.call(user: user, credential: "codex_auth_json")

      expect(result.ok).to be false
      expect(result.message).to eq("Codex is set to API key mode.")
    end

    it "reports missing auth.json when not configured" do
      user.update!(codex_auth_json: nil)

      result = CredentialProbe.call(user: user, credential: "codex_auth_json")

      expect(result.ok).to be false
      expect(result.message).to eq("Codex ChatGPT auth.json is not configured.")
    end

    it "redacts Codex API keys and auth token values through the plugin secret extractor" do
      user.update!(codex_api_key: "sk-secret", codex_auth_json: Factories.codex_auth_json(access_token: "access-secret"))
      stub_codex_process(output: "bad sk-secret access-secret", exit_status: 1)

      result = CredentialProbe.call(user: user, credential: "codex_auth_json")

      expect(result.message).to include(CredentialProbe::REDACTED)
      expect(result.message).not_to include("sk-secret")
      expect(result.message).not_to include("access-secret")
    end
  end
end
