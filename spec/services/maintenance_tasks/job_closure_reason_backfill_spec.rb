require "rails_helper"

RSpec.describe MaintenanceTasks::Definitions::JobClosureReasonBackfill do
  let(:definition) { described_class.new }
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:task) { OpenStruct.new(checkpoint: {}, current_step_key: nil, current_step_title: nil) }

  it "maps legacy reasons and duplicate references in primary-key order" do
    no_change = Factories.job_record(user:, repository:, state: "closed", closure_reason: "no_changes")
    merged = Factories.job_record(user:, repository:, state: "closed", closure_reason: "pr_approved", landed_sha: "abc")
    canonical = Factories.job_record(user:, repository:)
    duplicate = Factories.job_record(user:, repository:, state: "closed", closure_reason: "cancelled", canonical_job: canonical)

    result = definition.perform_batch(task)

    expect(result.failed).to eq(0)
    expect(no_change.reload.closure_reason).to eq("not_needed")
    expect(merged.reload.closure_reason).to eq("pr_merged")
    expect(duplicate.reload.closure_reason).to eq("duplicate")
    expect(task.checkpoint.fetch("after_id")).to be >= duplicate.id
    expect(StateTransition.for_subject(no_change).recent.first).to have_attributes(
      from_state: "closed", to_state: "closed", source: "system", event_name: "closure_reason_backfill"
    )
    expect(StateTransition.for_subject(no_change).recent.first.metadata).to include(
      "actor_type" => "system", "via" => "backfill", "closure_reason" => "not_needed"
    )
  end

  it "uses the recorded PR-state lookup when merge evidence is not stored on the Job" do
    job = Factories.job_record(user:, repository:, state: "closed", closure_reason: "pr_approved", pr_number: 42)
    resolver = instance_double(Steps::LinkedPullRequest, resolve: Steps::LinkedPullRequest::Result.new(state: :merged, number: 42))
    allow(Steps::LinkedPullRequest).to receive(:new).and_return(resolver)

    definition.perform_batch(task)

    expect(job.reload.closure_reason).to eq("pr_merged")
    expect(Steps::LinkedPullRequest).to have_received(:new).with(
      link: have_attributes(pr_number: 42), repository:, user:
    )
  end

  it "preserves closing-transition actor provenance while adding normalized closure evidence" do
    job = Factories.job_record(user:, repository:, state: "implemented")
    StateTransition.with_source("operator", user:, metadata: { "actor_type" => "human", "via" => "UI" }) do
      job.update!(closure_reason: "no_changes")
      job.close!
    end

    definition.perform_batch(task)

    transition = StateTransition.for_subject(job).where(to_state: "closed").recent.first
    expect(transition.metadata).to include(
      "actor_type" => "human", "actor_id" => user.id, "via" => "UI",
      "closure_reason" => "not_needed", "closure_references" => []
    )
  end

  it "recovers a registered cancellation reason from the closing transition" do
    job = Factories.job_record(user:, repository:, state: "implemented")
    StateTransition.with_source("operator", user:, reason: "obsolete") do
      job.update!(closure_reason: "cancelled")
      job.close!
    end

    definition.perform_batch(task)

    expect(job.reload.closure_reason).to eq("obsolete")
  end

  it "is idempotent after its checkpoint reaches the end" do
    job = Factories.job_record(user:, repository:, state: "closed", closure_reason: "no_changes")

    definition.perform_batch(task)
    second = definition.perform_batch(task)

    expect(second.processed).to eq(0)
    expect(job.reload.closure_reason).to eq("not_needed")
  end
end
