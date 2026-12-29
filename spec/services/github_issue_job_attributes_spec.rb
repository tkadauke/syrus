require "rails_helper"

RSpec.describe GithubIssueJobAttributes do
  let(:label_class) { Data.define(:name) }
  let(:issue_class) { Data.define(:labels) }

  def issue_with(*label_names)
    issue_class.new(label_names.map { |name| label_class.new(name) })
  end

  describe ".for_creation" do
    it "derives every creation attribute from issue labels" do
      issue = issue_with(
        Workflows::SKIP_PREPARE_LABEL,
        Workflows::INVESTIGATION_LABEL,
        "syrus-track-hotfix"
      )

      expect(described_class.for_creation(issue)).to eq(
        skip_prepare: true,
        prepare_skip_reason_override: "issue_label",
        delivery_track: "hotfix",
        investigation: true
      )
    end

    it "returns inactive values when no controlling labels are present" do
      expect(described_class.for_creation(issue_with("syrus"))).to eq(
        skip_prepare: false,
        prepare_skip_reason_override: nil,
        delivery_track: nil,
        investigation: false
      )
    end
  end

  describe ".for_sync" do
    it "only returns attributes that may change after ingestion" do
      issue = issue_with(
        Workflows::SKIP_PREPARE_LABEL,
        Workflows::INVESTIGATION_LABEL,
        "syrus-track-hotfix"
      )

      expect(described_class.for_sync(issue)).to eq(
        skip_prepare: true,
        delivery_track: "hotfix"
      )
    end
  end
end
