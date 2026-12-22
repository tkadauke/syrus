require "rails_helper"

RSpec.describe LandingFailureCode do
  describe ".from_problem" do
    it "is nil without a problem so callers can say so explicitly" do
      expect(described_class.from_problem(nil)).to be_nil
    end

    it "maps retryable problems to a transient deferral" do
      expect(described_class.from_problem(Problem[:github_api_transient]).code).to eq(described_class::TRANSIENT_BLOCKER)
    end

    it "maps non-retryable problems outside the alias list to an attributable failure" do
      %w[grader_failure git_auth_denied].each do |code|
        problem = Problem.resolve(code)
        next unless problem

        expect(described_class.from_problem(problem).code).to eq(described_class::ATTRIBUTABLE_FAILURE)
      end
    end

    it "keeps the landing-specific codes" do
      expect(described_class.from_problem(Problem[:merge_train_rebuild_required]).code)
        .to eq(described_class::MERGE_TRAIN_REBUILD_REQUIRED)
      expect(described_class.from_problem(Problem[:rebase_cap_reached]).code).to eq(described_class::REBASE_CAP_REACHED)
      expect(described_class.from_problem(Problem[:disk_full]).code).to eq(described_class::INFRASTRUCTURE_BLOCKER)
    end
  end

  it "no longer derives a failure kind from reason text" do
    expect(described_class).not_to respond_to(:legacy_from_reason)
  end
end
