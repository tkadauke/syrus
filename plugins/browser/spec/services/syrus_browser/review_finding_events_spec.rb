require "rails_helper"
require_relative "../../support/browser_review_events"

RSpec.describe ReviewFindingEvents do
  include_context "browser review events"

  let(:run) { Factories.job_with_run(step_attrs: { kind: "visual_review", iteration: 2 }).runs.sole }

  it "broadcasts a job-scoped workflow event for a recorded review finding" do
    described_class.record(
      workflow: run.workflow,
      step: run.step,
      run: run,
      review_kind: "visual",
      iteration: 2,
      verdict: "skipped",
      critique: "No affected preview project has a preview configured.",
      skipped: true,
      skip_reason: "no_affected_preview_project"
    )

    expect_visual_finding(
      verdict: "skipped", critique: "No affected preview project has a preview configured.",
      skipped: true, skip_reason: "no_affected_preview_project"
    )
  end
end
