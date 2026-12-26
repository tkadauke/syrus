require "rails_helper"

RSpec.describe InstanceLock do
  it "creates one row per name and yields inside its row lock" do
    yielded = described_class.with_lock("grader_fanout_admission") { :inside }
    described_class.with_lock("grader_fanout_admission") { :again }

    expect(yielded).to eq(:inside)
    expect(described_class.where(name: "grader_fanout_admission").count).to eq(1)
  end

  it "keeps separate names on separate rows" do
    described_class.with_lock("a") { nil }
    described_class.with_lock("b") { nil }

    expect(described_class.pluck(:name)).to contain_exactly("a", "b")
  end
end
