require "rails_helper"

RSpec.describe Apns::Configuration do
  let(:key) { OpenSSL::PKey::EC.generate("prime256v1") }

  describe ".from_env" do
    it "loads credentials from a key file when inline key contents are absent" do
      Tempfile.create([ "apns-auth-key", ".p8" ]) do |file|
        file.write(key.to_pem)
        file.flush

        configuration = described_class.from_env(
          "SYRUS_APNS_TEAM_ID" => " TEAM123456 ",
          "SYRUS_APNS_KEY_ID" => " KEY1234567 ",
          "SYRUS_APNS_AUTH_KEY_PATH" => file.path,
          "SYRUS_APNS_TOPIC" => " dev.syrus.app "
        )

        expect(configuration).to be_configured
        expect(configuration.team_id).to eq("TEAM123456")
        expect(configuration.key_id).to eq("KEY1234567")
        expect(configuration.default_topic).to eq("dev.syrus.app")
        expect(configuration.private_key.to_pem).to eq(key.to_pem)
      end
    end

    it "prefers inline key contents over the configured key file" do
      file_key = OpenSSL::PKey::EC.generate("prime256v1")

      Tempfile.create([ "apns-auth-key", ".p8" ]) do |file|
        file.write(file_key.to_pem)
        file.flush

        configuration = described_class.from_env(
          "SYRUS_APNS_AUTH_KEY" => key.to_pem.gsub("\n", "\\n"),
          "SYRUS_APNS_AUTH_KEY_PATH" => file.path
        )

        expect(configuration.private_key.to_pem).to eq(key.to_pem)
      end
    end

    it "ignores a missing key file" do
      configuration = described_class.from_env(
        "SYRUS_APNS_TEAM_ID" => "TEAM123456",
        "SYRUS_APNS_KEY_ID" => "KEY1234567",
        "SYRUS_APNS_AUTH_KEY_PATH" => "/path/that/does/not/exist"
      )

      expect(configuration).not_to be_configured
      expect(configuration.private_key_pem).to be_nil
    end
  end

  describe "#configured?" do
    it "requires every credential component" do
      attributes = { team_id: "TEAM123456", key_id: "KEY1234567", private_key_pem: key.to_pem }

      expect(described_class.new(**attributes)).to be_configured
      attributes.each_key do |attribute|
        expect(described_class.new(**attributes.merge(attribute => "  "))).not_to be_configured
      end
    end
  end

  describe "#host_for" do
    subject(:configuration) { described_class.new(team_id: nil, key_id: nil, private_key_pem: nil) }

    it "selects the sandbox host explicitly" do
      expect(configuration.host_for("sandbox")).to eq("https://api.sandbox.push.apple.com")
    end

    it "defaults unknown and missing environments to production" do
      expect(configuration.host_for("unknown")).to eq("https://api.push.apple.com")
      expect(configuration.host_for(nil)).to eq("https://api.push.apple.com")
    end
  end
end
