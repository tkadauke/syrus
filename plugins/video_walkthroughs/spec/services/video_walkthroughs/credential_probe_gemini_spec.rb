require "rails_helper"
require_relative "../../support/walkthrough_helpers"

RSpec.describe VideoWalkthroughs::CredentialProbe do
  include WalkthroughHelpers

  describe ".key" do
    it "refuses a blank key without calling Google" do
      result = VideoWalkthroughs::CredentialProbe.key(key: "  ")

      expect(result.ok).to be false
      expect(result.message).to eq("Paste a key to test it.")
      expect(WebMock).not_to have_requested(:any, %r{https://generativelanguage\.googleapis\.com/})
    end

    it "is ok when a video-capable flash model is available" do
      stub_models_for("AIza-unsaved", "gemini-3.5-flash", "gemini-embedding-001")

      result = VideoWalkthroughs::CredentialProbe.key(key: "AIza-unsaved")

      expect(result.ok).to be true
      expect(result.message).to include("gemini-3.5-flash")
      expect(result.details).to include(model: "gemini-3.5-flash", models_available: 2)
    end

    it "is not ok when the key works but no video-capable model is available" do
      stub_models_for("AIza-restricted", "gemini-embedding-001", "text-bison")

      result = VideoWalkthroughs::CredentialProbe.key(key: "AIza-restricted")

      expect(result.ok).to be false
      expect(result.message).to include("no video-capable Gemini flash model")
      expect(result.details).to include(models_available: 2)
      expect(result.details).not_to have_key(:model)
    end

    it "reports a rejected key on AuthError" do
      stub_request(:get, %r{https://generativelanguage\.googleapis\.com/v1beta/models}).to_return(status: 403)

      result = VideoWalkthroughs::CredentialProbe.key(key: "AIza-bad")

      expect(result.ok).to be false
      expect(result.message).to include("Google rejected this key")
    end

    it "reports throttling on RateLimited" do
      stub_request(:get, %r{https://generativelanguage\.googleapis\.com/v1beta/models}).to_return(status: 429)

      result = VideoWalkthroughs::CredentialProbe.key(key: "AIza-busy")

      expect(result.ok).to be false
      expect(result.message).to include("throttled")
    end

    it "reports an unreachable Google on network errors" do
      stub_request(:get, %r{https://generativelanguage\.googleapis\.com/v1beta/models}).to_raise(SocketError)

      result = VideoWalkthroughs::CredentialProbe.key(key: "AIza-offline")

      expect(result.ok).to be false
      expect(result.message).to include("Could not reach Google")
    end
  end

  # Core dispatches to this probe only because the enabled plugin registered
  # it, so these examples exercise the registration as much as the probe.
  describe "through CredentialProbe.call, once the plugin has registered it" do
    before { PluginRecord.find_or_create_by!(name: "video_walkthroughs").update!(enabled: true, disableable: true) }

    it "probes the stored key through the same path" do
      stub_models_for("AIza-stored", "gemini-3.5-flash")
      user = Factories.user(gemini_api_key: "AIza-stored")

      result = Syrus::Host::CredentialProbe.call(user: user, credential: "gemini_api_key")

      expect(result.ok).to be true
      expect(result.credential).to eq("gemini_api_key")
      expect(result.details).to include(model: "gemini-3.5-flash")
    end

    it "reports a missing key without calling Google" do
      user = Factories.user(gemini_api_key: nil)

      result = Syrus::Host::CredentialProbe.call(user: user, credential: "gemini_api_key")

      expect(result.ok).to be false
      expect(result.message).to eq("Gemini API key is not configured.")
      expect(WebMock).not_to have_requested(:any, %r{https://generativelanguage\.googleapis\.com/})
    end
  end
end
