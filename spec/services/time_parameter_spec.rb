require "rails_helper"

RSpec.describe TimeParameter do
  describe ".parse" do
    it "returns time-like values unchanged" do
      value = Time.current

      expect(described_class.parse(value)).to equal(value)
    end

    it "parses ISO 8601 strings" do
      expect(described_class.parse("2026-12-07T12:34:56Z")).to eq(Time.utc(2026, 12, 7, 12, 34, 56))
    end

    it "returns nil for blank or malformed values" do
      expect(described_class.parse(" ")).to be_nil
      expect(described_class.parse("not-a-time")).to be_nil
    end
  end
end
