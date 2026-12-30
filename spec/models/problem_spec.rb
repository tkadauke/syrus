require "rails_helper"

RSpec.describe Problem do
  it "carries a code and its evidence" do
    problem = described_class[:branch_diverged, evidence: { expected_sha: "abc", observed_sha: "def" }]

    expect(problem.code).to eq("branch_diverged")
    expect(problem.evidence).to eq(expected_sha: "abc", observed_sha: "def")
  end

  it "answers the registry's metadata for its code" do
    problem = described_class[:merge_train_rebuild_required]

    expect(problem.scope).to eq(:unit)
    expect(problem.retryable?).to be(false)
    expect(problem.default_remediation).to eq(:rebuild_unit)
  end

  it "builds from another plane's name for the same event" do
    problem = described_class.resolve("remote_branch_advanced_rebase_conflict", evidence: { branch: "syrus/1" })

    expect(problem.code).to eq("branch_diverged")
    expect(problem.evidence).to eq(branch: "syrus/1")
  end

  it "returns nil rather than raising for an unmapped name" do
    expect(described_class.resolve("not_a_real_failure")).to be_nil
  end

  it "raises for an unknown code constructed directly" do
    expect { described_class[:not_a_real_failure] }.to raise_error(ArgumentError)
  end

  it "compares by code and evidence" do
    expect(described_class[:timeout, evidence: { after: 30 }]).to eq(described_class[:timeout, evidence: { after: 30 }])
    expect(described_class[:timeout, evidence: { after: 30 }]).not_to eq(described_class[:timeout])
  end

  it "is frozen once built" do
    expect(described_class[:timeout]).to be_frozen
  end

  describe "provenance" do
    it "defaults to structured, the declaration of a code at its source" do
      expect(described_class[:timeout].provenance).to eq("structured")
      expect(described_class[:timeout]).to be_structured
      expect(described_class.resolve(:timeout).provenance).to eq("structured")
    end

    it "records text_fallback and inferred" do
      expect(described_class[:timeout, provenance: :text_fallback]).to be_text_fallback
      expect(described_class.resolve(:timeout, provenance: "inferred")).to be_inferred
    end

    it "refuses a provenance outside the registry rather than defaulting" do
      expect { described_class[:timeout, provenance: :guessed] }.to raise_error(ArgumentError)
      described_class::PROVENANCES.each do |name|
        expect(described_class[:timeout, provenance: name].provenance).to eq(name)
      end
    end

    it "does not take part in equality: the same failure is the same Problem however it was found" do
      expect(described_class[:timeout]).to eq(described_class[:timeout, provenance: :text_fallback])
    end

    it "names unknown values nil" do
      expect(described_class.provenance_name("text_fallback")).to eq("text_fallback")
      expect(described_class.provenance_name(nil)).to be_nil
      expect(described_class.provenance_name("other")).to be_nil
    end
  end
end
