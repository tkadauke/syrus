require "rails_helper"

# Conformance for the pure detection facts in JobStateReapproval.lean. Each
# fixture row drives the real three Ruby methods. Rails associations and the
# immutable-review service are kept at their public boundaries so the fixture
# varies the model's facts without creating 256 workflow graphs.
RSpec.describe "Job-state reapproval model conformance" do
  cases = FormalConformance.cases("job_state_reapproval")

  def publication_scope(workflow)
    relation = double("succeeded workflows")
    allow(relation).to receive(:where).with(state: "succeeded").and_return(relation)
    allow(relation).to receive(:where).with("id < ?", 2).and_return(relation)
    allow(relation).to receive(:any?) { |&predicate| predicate.call(workflow) }
    relation
  end

  it "covers every combination of the eight modeled facts" do
    expect(cases.size).to eq(256)
    expect(cases.map { |row| row.slice("failedPair", "landingStartBlocker", "approvalRecorded", "readyPr", "currentHeadKnown", "publishedCurrentHead", "immutableReviewsSatisfied", "evidenceValidAtApply") }.uniq.size).to eq(256)
  end

  cases.each_with_index do |example, index|
    it "matches fixture case #{index}" do
      pair = example.fetch("failedPair")
      blocker = example.fetch("landingStartBlocker")
      approval = example.fetch("approvalRecorded")
      ready = example.fetch("readyPr")
      head_known = example.fetch("currentHeadKnown")
      published = example.fetch("publishedCurrentHead")
      reviews = example.fetch("immutableReviewsSatisfied")
      valid_at_apply = example.fetch("evidenceValidAtApply")

      publication = double("publication workflow", id: 1)
      allow(publication).to receive(:artifact).with("publication_branch").and_return(published ? "feature" : "other")
      job = double(
        "job",
        branch_name: "feature",
        mergeability_head_sha: head_known ? "current-head" : nil,
        pr_checks_sha: nil,
        workflows: nil
      )
      allow(job).to receive(:workflows).and_return(publication_scope(publication) { published })
      allow(Workflows::ImmutableReviewHeadBarrier).to receive(:reviewed_head_sha).with(publication).and_return("current-head")
      allow(Workflows::ImmutableReviewHeadBarrier).to receive(:required_reviews_satisfied?).with(publication).and_return(reviews)

      successful = ReconcileJobStatesJob::Plan.successful_publication_for_branch?(job, double(id: 2))
      expect(successful).to eq(example.fetch("successful_publication"))

      failure_kind = double("landing failure kind", landing_start_blocker?: blocker)
      latest = double("latest workflow", id: 2, state: pair ? "failed" : "succeeded", failed?: pair, landing_workflow?: ready, failure_reason: "blocked")
      blocker_job = double(
        "blocker job",
        landing_failure_kind: failure_kind,
        approved_at: approval ? Time.current : nil,
        pr_number: ready ? 7 : nil,
        branch_name: ready ? "feature" : nil,
        commits_behind_base: ready ? 0 : 1,
        github_mergeable_state: ready ? "clean" : "dirty"
      )
      allow(LandingQueueReentry).to receive(:landing_start_blocker?).and_return(blocker)
      allow(ReconcileJobStatesJob::Plan).to receive(:successful_publication_for_branch?).with(blocker_job, latest).and_return(successful)

      landing_result = ReconcileJobStatesJob::Plan.failed_landing_start_blocker_with_ready_pr?(blocker_job, latest)
      expect(landing_result).to eq(example.fetch("landing_blocker_with_bound_approval"))

      plan_job = double("plan job", latest_workflow: latest, runaway_protection: nil, state: pair ? "failed" : "implemented")
      allow(ReconcileJobStatesJob::Plan).to receive(:lifecycle_owned_child_workflow?).with(latest).and_return(false)
      allow(ReconcileJobStatesJob::Plan).to receive(:failed_landing_start_blocker_with_ready_pr?).with(plan_job, latest).and_return(landing_result)
      allow(ReconcileJobStatesJob::Plan).to receive(:recovered_branch_divergence_ready_pr?).with(plan_job, latest).and_return(false)

      plan = ReconcileJobStatesJob::Plan.for(plan_job)
      planned = plan&.target_state == "approved"
      expect(planned).to eq(example.fetch("plans_approved"))
      expect(planned && valid_at_apply).to eq(example.fetch("restores_approved"))
    end
  end
end
