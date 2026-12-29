require "rails_helper"

RSpec.describe DataInvariants::RuntimeBudget do
  let(:target) { DataInvariants::Target.new(name: "Reports", adapter: "syrus") }
  let(:budget) { described_class.new(target) }
  let(:row) { { "id" => "private" } }

  it "rejects unrecognized, noninteger or unbounded settings" do
    [ { unknown: 42 }, { pages: 0 }, { rows: -1 }, { check_ms: "100" }, [] ].each do |limits|
      target.runtime_limits = limits
      expect(target).not_to be_valid
    end
    target.runtime_limits = { jitter_seconds: 0 }
    expect(target).to be_valid
  end

  %w[query_rows query_bytes].each do |limit|
    it "resets #{limit} for each query, including multiple passes" do
      target.runtime_limits = { limit => limit.end_with?("rows") ? 1 : row.to_json.bytesize }
      2.times { budget.query(500) { budget.row!(row) } }
      expect { budget.query(500) { 2.times { budget.row!(row) } } }.to raise_error(described_class::Exhausted)
      expect(budget.usage.to_json).not_to include("private")
    end
  end

  %w[rows bytes statements].each do |limit|
    it "shares #{limit} across queries" do
      target.runtime_limits = { limit => limit == "bytes" ? row.to_json.bytesize : 1 }
      budget.query(500) { budget.row!(row) }
      expect { budget.query(500) { budget.row!(row) } }.to raise_error(described_class::Exhausted)
    end
  end

  it "shortens a statement to the remaining check time and rejects a late empty response" do
    target.runtime_limits = { check_ms: 1000 }
    time = 0.0
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { time }
    budget.connect!
    time = 0.75
    expect do
      budget.query(500) do |duration|
        expect(duration).to eq(250)
        time = 1.01
      end
    end.to raise_error(described_class::Exhausted)
  end
end
