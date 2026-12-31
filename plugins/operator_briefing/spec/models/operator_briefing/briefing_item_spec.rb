require "rails_helper"

RSpec.describe OperatorBriefing::BriefingItem, type: :model do
  let_it_be(:job) { Factories.job_with_run }
  let_it_be(:workflow) { job.workflows.first }

  it "stores a decision-surface item with structured evidence and an optional source" do
    item = described_class.create!(
      briefing_id: 123,
      severity: "decision_required",
      source: workflow,
      narrative: "Operator should decide whether to ship the schema change.",
      evidence: [ { "file" => "db/schema.rb" } ]
    )

    expect(item).to be_persisted
    expect(item.source).to eq(workflow)
    expect(item.evidence).to eq([ { "file" => "db/schema.rb" } ])
  end

  it "validates the briefing severity and narrative" do
    item = described_class.new(severity: "urgent", narrative: "")

    expect(item).not_to be_valid
    expect(item.errors.of_kind?(:severity, :inclusion)).to be(true)
    expect(item.errors.of_kind?(:narrative, :blank)).to be(true)
  end

  it "accepts the design severity vocabulary" do
    expect(described_class::SEVERITIES).to include("informational", "fyi", "decision_required", "attention_debt")
    described_class::SEVERITIES.each do |severity|
      expect(described_class.new(severity: severity, narrative: "Status")).to be_valid
    end
  end
end
