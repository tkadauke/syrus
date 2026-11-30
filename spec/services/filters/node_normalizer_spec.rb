require "rails_helper"

RSpec.describe Filters::NodeNormalizer do
  describe ".normalize" do
    it "normalizes symbol keys through the shared filter AST" do
      expect(described_class.normalize(field: :state, op: :is, value: "running")).to eq(
        "field" => "state",
        "op" => "is",
        "value" => "running"
      )
    end

    it "returns nil for invalid filter nodes" do
      expect(described_class.normalize(unrecognized: "node")).to be_nil
    end
  end

  describe ".top_level_nodes" do
    it "returns the children of a top-level conjunction" do
      first = { field: "state", op: "is", value: "running" }
      second = { field: "priority", op: "is", value: "high" }

      expect(described_class.top_level_nodes(and: [ first, second ])).to eq(
        [ first.deep_stringify_keys, second.deep_stringify_keys ]
      )
    end

    it "ignores non-hash input" do
      expect(described_class.top_level_nodes(nil)).to eq([])
    end
  end

  describe ".fingerprint" do
    it "is stable across nested hash key types and insertion order" do
      first = { value: { "unit" => "days", n: 3 }, field: "updated_at", op: "less_than_ago" }
      second = { "op" => "less_than_ago", "field" => "updated_at", "value" => { "n" => 3, unit: "days" } }

      expect(described_class.fingerprint(first)).to eq(described_class.fingerprint(second))
    end
  end
end
