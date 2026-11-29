require "rails_helper"

RSpec.describe Recovery::Matrix do
  subject(:matrix) { described_class.generate.fetch("matrix") }

  it "matches the checked-in golden matrix" do
    expect(described_class::FIXTURE_PATH.read).to eq(described_class.dump),
      "recovery policy answers changed; review the diff from bin/recovery-matrix --update"
  end

  it "covers every registered step kind and canonical failure code" do
    expect(matrix.keys).to eq(Step::Kind.values.sort)
    expect(matrix.values).to all(satisfy { |rows| rows.keys == Problem::Kind.values.sort })
  end

  it "keeps current restart-workflow disagreement visible" do
    answers = matrix.fetch("implement").fetch("workspace_lost")

    expect(answers.fetch("recovery_decision").fetch("action")).to eq("fresh_implementation")
    expect(answers.fetch("retry_failed_step_enqueuer").fetch("action")).to eq("resume_step")
    expect(answers.fetch("auto_retry_job").fetch("action")).to eq("retry_workflow")
  end

  it "keeps reviewer run-scope and provider refusal, auth, and usage answers reviewable" do
    reviewer = matrix.fetch("adversarial_review")

    expect(reviewer.fetch("worker_died").fetch("lifecycle_in_place_retry").fetch("scheduled")).to be(true)
    expect(reviewer.fetch("provider_content_refused").fetch("auto_retry_job").fetch("action"))
      .to eq("retry_failed_step_on_alternate_provider_fresh_session")
    expect(reviewer.fetch("provider_auth_expired").fetch("auto_retry_failure_classifier").fetch("retryable")).to be(false)
    expect(reviewer.fetch("provider_usage_limit").fetch("repair_planner").fetch("action"))
      .to eq("schedule_retry_after_rate_limit")
  end
end
