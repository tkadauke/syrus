require "rails_helper"

RSpec.describe ExecutionPlacementProfile do
  describe ".find" do
    it "builds a normalized profile for a registered name" do
      profile = described_class.find(:linux)

      expect(profile).to have_attributes(
        name: "linux",
        label: "Linux",
        capabilities: { "os" => [ "linux" ] }
      )
      expect(profile).to be_linux
    end

    it "returns nil for an unknown profile" do
      expect(described_class.find("unregistered_profile")).to be_nil
    end
  end

  describe ".fetch" do
    it "returns registered non-Linux profiles" do
      profile = described_class.fetch("macos_desktop")

      expect(profile).to have_attributes(
        name: "macos_desktop",
        label: "macOS desktop",
        capabilities: { "os" => [ "macos" ] }
      )
      expect(profile).not_to be_linux
    end

    it "raises an argument error for an unknown profile" do
      expect { described_class.fetch(:unregistered_profile) }
        .to raise_error(ArgumentError)
    end
  end
end
