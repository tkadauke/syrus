require "rails_helper"

RSpec.describe Ios::Simulator::Parsers do
  def fixture(name) = File.read(File.expand_path("../fixtures/simulator/#{name}", __dir__))

  describe ".simctl_devices" do
    subject(:devices) { described_class.simctl_devices(fixture("simctl_list_devices.json")) }

    it "flattens devices across runtimes and normalises the runtime name" do
      expect(devices.map(&:name)).to contain_exactly("iPhone 15", "iPhone 15 Pro", "iPhone 14")
      expect(devices.find { |d| d.name == "iPhone 14" }.runtime).to eq("iOS 16.4")
    end

    it "reads booted state and both availability shapes" do
      expect(devices.find { |d| d.name == "iPhone 15" }).to be_booted
      expect(devices.find { |d| d.name == "iPhone 15 Pro" }.available).to be(false)
      expect(devices.find { |d| d.name == "iPhone 14" }.available).to be(true)
    end

    it "rejects output that is not simctl JSON" do
      expect { described_class.simctl_devices("not json") }.to raise_error(Ios::Simulator::InvalidOutput)
      expect { described_class.simctl_devices("{}") }.to raise_error(Ios::Simulator::InvalidOutput)
    end
  end

  describe ".idb_ui_elements" do
    it "parses a describe-all array, tolerating unknown keys" do
      elements = described_class.idb_ui_elements(fixture("idb_describe_all.json"))

      expect(elements.map(&:label)).to eq(%w[Settings Search General])
      search = elements[1]
      expect(search.identifier).to eq("search")
      expect(search.value).to eq("wifi")
      expect(search.frame).to eq(x: 16.0, y: 120.0, width: 361.0, height: 44.0)
      expect(elements[2].enabled).to be(false)
      expect(elements[2].frame).to eq(x: 16.0, y: 200.0, width: 361.0, height: 52.0)
    end

    it "parses one JSON object per line, AXFrame strings and children" do
      elements = described_class.idb_ui_elements(fixture("idb_describe_all_lines.txt"))

      expect(elements.map(&:label)).to eq(%w[Home Back])
      expect(elements[1].frame).to eq(x: 5.5, y: 6.0, width: 7.0, height: 8.0)
      expect(elements[1].children.map(&:label)).to eq([ "Chevron" ])
      expect(elements[1].children.first.frame).to be_nil
    end

    it "returns no elements for empty output and raises on garbage" do
      expect(described_class.idb_ui_elements("  \n")).to eq([])
      expect { described_class.idb_ui_elements("Traceback (most recent call last)") }.to raise_error(Ios::Simulator::InvalidOutput)
    end
  end

  it "extracts the pid from simctl launch output" do
    expect(described_class.launch_pid("com.example.app: 12345\n")).to eq(12_345)
    expect(described_class.launch_pid("")).to be_nil
  end
end
