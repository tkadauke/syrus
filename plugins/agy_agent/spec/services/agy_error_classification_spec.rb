require "rails_helper"

RSpec.describe AgyErrorClassification do
  it "classifies integer and string codes at top level" do
    expect(described_class.kind({ "code" => 401 })).to eq(:auth)
    expect(described_class.kind({ "status" => " unauthenticated " })).to eq(:auth)
    expect(described_class.kind({ "code" => "429" })).to eq(:rate_limit)
    expect(described_class.kind({ "status" => "RESOURCE_EXHAUSTED" })).to eq(:exhausted)
  end

  it "reads status_code and nested error fields" do
    expect(described_class.kind({ "status_code" => 429 })).to eq(:rate_limit)
    expect(described_class.kind({ "error" => { "status" => "RESOURCE_EXHAUSTED" } })).to eq(:exhausted)
  end

  it "prefers auth over exhausted over rate limit when codes conflict" do
    expect(described_class.kind({ "code" => 429, "status" => "UNAUTHENTICATED" })).to eq(:auth)
    expect(described_class.kind({ "code" => 429, "status" => "RESOURCE_EXHAUSTED" })).to eq(:exhausted)
  end

  it "ignores message prose and non-hash input" do
    expect(described_class.kind({ "message" => "401 rate limit 429 quota" })).to be_nil
    expect(described_class.kind(nil)).to be_nil
    expect(described_class.kind("401")).to be_nil
    expect(described_class.codes_for(nil)).to eq([])
  end
end
