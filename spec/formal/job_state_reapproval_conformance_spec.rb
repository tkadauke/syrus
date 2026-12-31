require "rails_helper"

# Exercise detection and locked revalidation against the same persisted publication.
RSpec.describe "Job-state reapproval model conformance" do
  include_context "stable plugin enablement during replay"

  cases = FormalConformance.cases("job_state_reapproval")

  it "covers every combination of the eight modeled facts" do
    expect_input_coverage(cases, flags: %w[
      failedPair landingStartBlocker approvalRecorded readyPr currentHeadKnown
      publishedCurrentHead immutableReviewsSatisfied evidenceValidAtApply
    ])
  end

  cases.group_by { |row| row.values_at("failedPair", "readyPr", "publishedCurrentHead", "immutableReviewsSatisfied") }.each do |facts, rows|
    pair, ready, published, reviews = facts
    it "revalidates approvals with failed pair=#{pair}, ready PR=#{ready}, published=#{published}, reviews=#{reviews}" do
      job = Factories.job_with_run(
        state: pair ? "failed" : "implemented", branch_name: "feature",
        pr_number: ready ? 7 : nil, commits_behind_base: ready ? 0 : 1,
        github_mergeable_state: ready ? "clean" : "dirty",
        workflow_attrs: { state: "succeeded", finished_at: 2.minutes.ago },
        step_attrs: { state: "succeeded" }, run_attrs: { state: "succeeded", head_sha: "current-head" }
      )
      publication = job.workflows.sole
      publication.set_artifact!("publication_branch", published ? "feature" : "other")
      unless reviews
        publication.set_artifact!("review_gate_contributions", [
          { "step_kind" => "adversarial_review", "required" => true, "verdict_artifact" => "adversarial_review_iterations" }
        ])
      end

      rows.each do |row|
        replay_from_baseline do
          aggregate_failures(row.inspect) { check_reapproval(Job.find(job.id), row) }
        end
      end
    end
  end

  def check_reapproval(job, example)
    blocker = example.fetch("landingStartBlocker")
    approval = example.fetch("approvalRecorded")
    ready = example.fetch("readyPr")
    pair = example.fetch("failedPair")
    valid_at_apply = example.fetch("evidenceValidAtApply")
    job.update!(mergeability_head_sha: example.fetch("currentHeadKnown") ? "current-head" : nil,
      approved_at: approval ? 10.minutes.ago : nil, approved_via: approval ? "operator" : nil)
    code = blocker ? LandingFailureCode::LANDING_START_BLOCKED : LandingFailureCode::ATTRIBUTABLE_FAILURE
    latest = job.workflows.create!(trigger_kind: ready ? "auto_merge" : "retry",
      state: pair ? "failed" : "succeeded", failure_reason: code, finished_at: 1.minute.ago)
    job.update!(landing_failure_code: code, landing_failure_reason: code)
    job.reload

    expect(ReconcileJobStatesJob::Plan.successful_publication_for_branch?(job, latest))
      .to eq(example.fetch("successful_publication"))
    expect(ReconcileJobStatesJob::Plan.failed_landing_start_blocker_with_ready_pr?(job, latest))
      .to eq(example.fetch("landing_blocker_with_bound_approval"))

    plan = ReconcileJobStatesJob::Plan.for(job)
    expect(plan&.target_state == "approved").to eq(example.fetch("plans_approved"))
    job.update!(mergeability_head_sha: "changed-head") unless valid_at_apply
    plan&.apply!
    expect(job.reload.approved?).to eq(example.fetch("restores_approved"))
  end
end
