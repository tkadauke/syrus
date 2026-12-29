require "rails_helper"

RSpec.describe AgenticStepKind do
  it "accepts only registered agentic step kinds" do
    row = described_class.new(version: described_class::VERSION, kind: "implement")
    expect(row).to be_valid

    %w[prepare unknown_step].each do |kind|
      row.kind = kind
      expect(row).not_to be_valid
      expect(row.errors.of_kind?(:kind, :inclusion)).to be(true)
    end
  end
end
