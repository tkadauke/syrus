require "rails_helper"

# The fixture exhausts the model's small production domain. Codes distinguish
# the three behavioral classes used by the Ruby implementation: a pausing
# deferral, a non-pausing deferral, and a non-deferring attributable failure.
RSpec.describe "Landing reclassification conformance" do
  cases = FormalConformance.cases("landing_reclassification")

  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, auto_merge_enabled: true) }

  before { allow(WorkEngine::Reconciler).to receive(:request) }

  def concrete_code(kind, defers:)
    return LandingFailureCode::INFRASTRUCTURE_BLOCKER if kind == "pausing"
    return LandingFailureCode::TRANSIENT_BLOCKER if kind == "deferring"

    LandingFailureCode::ATTRIBUTABLE_FAILURE
  end

  def problem_code(kind, defers:)
    return "disk_full" if kind == "pausing"
    return "provider_transient" if kind == "deferring"

    "branch_diverged"
  end

  def abstract_code(code)
    return nil unless code

    resolved = LandingFailureCode.resolve(code)
    return "pausing" if resolved.pause_landing?
    return "deferring" if resolved.defer_landing?

    "other"
  end

  def build_case(example, index)
    user.reload
    job = Factories.job_record(
      user: user, repository: repository, issue_number: 10_000 + index,
      pr_number: 20_000 + index, state: "implemented"
    )
    job.approve!(via: "github_review") if %w[approved landing].include?(example.fetch("job_state"))
    job.start_landing! if example.fetch("job_state") == "landing"
    job.save!
    stored = example["stored_code"] && concrete_code(example.fetch("stored_code"), defers: example.fetch("old_defers"))
    job.update_columns(landing_failure_code: stored, landing_failure_reason: stored && "landing blocked")
    user.update!(landing_paused: example.fetch("paused"))

    if example.fetch("other_pausing")
      other = Factories.job_record(
        user: user, repository: repository, issue_number: 30_000 + index,
        pr_number: 40_000 + index, state: "implemented"
      )
      other.update_columns(
        landing_failure_code: LandingFailureCode::INFRASTRUCTURE_BLOCKER,
        landing_failure_reason: "landing blocked"
      )
    end

    workflow = Workflows::AutoMerge.instantiate(job: job)
    run = workflow.steps.last.runs.create!(
      job: job, trigger_kind: "auto_merge", agent_provider: workflow.agent_provider,
      state: "failed", finished_at: Time.current
    )
    classification = run.create_run_failure_classification!(
      classification: "provider_usage_limit", confidence: 0.95, retryable: false,
      reason: "usage limit", classified_at: Time.current, provenance: "inferred"
    )
    [job, classification]
  end

  it "matches every oracle decision" do
    codes = %w[pausing deferring other]
    expect_input_coverage(cases, flags: %w[other_pausing paused], job_state: %w[approved implemented landing],
      new_code: codes, stored_code: [ nil, *codes ])
    user
    repository

    cases.each_with_index do |example, index|
      ActiveRecord::Base.transaction(requires_new: true) do
        job, classification = build_case(example, index)
        FailureReclassification.call(
          classification: classification,
          code: problem_code(example.fetch("new_code"), defers: example.fetch("new_defers")),
          reason: "formal conformance", user: user
        )
        job.reload

        expect(
          {
            "rewritten_code" => abstract_code(job.landing_failure_code),
            "next_paused" => user.reload.landing_paused?,
            "next_job_state" => job.state,
            "deferral_withdrawn" => example.fetch("job_state") == "approved" && job.implemented?
          }
        ).to eq(example.slice("rewritten_code", "next_paused", "next_job_state", "deferral_withdrawn")),
          "oracle case #{index}: #{example.inspect}"
        raise ActiveRecord::Rollback
      end
    end
  end
end
