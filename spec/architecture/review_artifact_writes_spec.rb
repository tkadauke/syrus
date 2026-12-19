require "rails_helper"

RSpec.describe "review artifact writes" do
  it "routes every review read-modify-write site through the locked helper" do
    writer_paths = %w[
      app/services/review_evidence/verdict_submission.rb
      app/services/steps/adversarial_review.rb
      app/services/steps/review_panel_collect.rb
      app/services/step_dispatcher.rb
      app/services/workflow_outcome_overrides/resumers/review.rb
    ]

    writer_paths.each do |path|
      source = Rails.root.join(path).read
      expect(source).to include("ReviewEvidence::ArtifactUpdate.call!")

      review_write_lines = source.lines.grep(/set_artifact!.*(?:artifact_key|review_.*_iterations)/)
      expect(review_write_lines).to be_empty, "#{path} writes a review artifact directly: #{review_write_lines.join}"
    end
  end
end
