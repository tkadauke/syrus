require "rails_helper"
require_relative "../../../support/browser_review_events"

RSpec.describe Mcp::Tools::SubmitVisualReviewTool do
  include_context "browser review events"

  let(:run) { Factories.job_with_run(step_attrs: { kind: "visual_review" }).runs.sole }

  it "records visual review findings and broadcasts a review-finding event" do
    response = described_class.call(
      critique: "The UI looks correct.",
      verdict: "approved",
      server_context: { run: run }
    )

    expect(response).not_to be_error
    expect_visual_finding(verdict: "approved", critique: "The UI looks correct.", skipped: false)
    expect(run.workflow.reload.artifact("visual_review_iterations")).to eq([
      {
        "iteration" => run.step.iteration,
        "step_id" => run.step_id,
        "run_id" => run.id,
        "critique" => "The UI looks correct.",
        "verdict" => "approved",
        "artifacts" => [],
        "blocked_evidence_reason" => "the review approved without capturing any screenshot"
      }
    ])
  end
end
